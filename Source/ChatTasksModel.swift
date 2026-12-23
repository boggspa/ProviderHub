import AppKit
import PDFKit
import SwiftUI

// The Tasks part's model: decodes the Host's `tasks_board` and `tasks_archive`
// into the board's plain values (ChatTasksBoard.swift) and sends the board's
// commands (PLAN.md section 15.3) through ChatModel's one worker. It keeps no
// board state of its own beyond what the Host last published: every change is
// a command, and the Host's next `tasks_board` is the answer.
//
// Each command carries a `request`. A sheet's commands are the sheet's: its
// refusal (`notice`) shows in that sheet, and its success closes it, as a
// Team edit's teamRequest / teamNotice do in Code. Everything else (menus,
// drags, the limit) is the board's, and a refusal shows under its header.

/// A finished task from the board's archive (15.5), newest first.
struct ChatArchivedTask: Identifiable, Equatable {
    var task: String
    var chat: String
    var team: String
    var title: String
    var detail = ""
    var owner = ""
    var ownerName = ""
    var source: String?
    var completedAt: Date?
    /// The project it was done in, as the Host says.
    var place: String?
    /// Completed rows keep their task ids; one task can finish more than once.
    var id: String { chat + "\n" + task + "\n" + (completedAt.map { String($0.timeIntervalSince1970) } ?? "") }
}

@MainActor
final class ChatTasksModel: ObservableObject {
    @Published private(set) var snapshot = ChatTasksSnapshot(teams: [], tasks: [], limit: nil, loaded: false)
    /// A `tasks_board` has arrived since this model was made.
    @Published private(set) var loaded = false
    @Published private(set) var archive: [ChatArchivedTask] = []
    @Published private(set) var archiveLoading = false
    /// The open sheet's command: on its way, refused (the Host's words), and
    /// a tick each time one went through, which closes the sheet.
    @Published private(set) var sheetPending = false
    @Published var sheetNotice = ""
    @Published private(set) var sheetDone = 0
    /// A refusal of something done on the board itself, shown under its header.
    @Published var notice = ""
    @Published var requestedChat: String?
    /// "Open in Code": the app switches to Code and selects the chat.
    var openInCode: ((String) -> Void)?

    private enum Origin {
        case sheet, worktree, board
        var isSheet: Bool { self != .board }
    }
    private let write: ([String: Any]) -> Bool
    private var requests: [String: Origin] = [:]
    /// What a request leads to once the Host accepts it: an edit, then the give.
    private var followUps: [String: [String: Any]] = [:]
    private var archiveRequest: String?

    /// The app's model: commands go through `chat`'s worker, and `chat`
    /// forwards every Tasks event here.
    init(chat: ChatModel) {
        write = { [weak chat] in chat?.tasksCommand($0) ?? false }
        reload = { [weak chat] in chat?.refresh() }
        chat.onTasksEvent = { [weak self] in self?.consume($0) }
    }
    /// A transport seam for tests.
    init(send: @escaping ([String: Any]) -> Bool) { write = send; reload = {} }

    private let reload: () -> Void
    /// The roster picker's refresh: the catalogue of models, as Code's.
    func refresh() { reload() }

    // MARK: Events

    func consume(_ event: [String: Any]) {
        // The board's menus (Assign to, Give to) and pickers live in views this
        // model's snapshot redraws; an update that lands while one is open waits
        // for it to close, in the order it arrived.
        ChatInvalidationGate.shared.run(.state) { [weak self] in self?.apply(event) }
    }

    private func apply(_ event: [String: Any]) {
        switch event["event"] as? String {
        case "tasks_board":
            snapshot = Self.board(event)
            loaded = true
            settle(request: event["request"] as? String, refusal: event["notice"] as? String ?? "", created: event["created"] as? String)
        case "tasks_archive":
            if let request = event["request"] as? String, request != archiveRequest { return }
            archive = (event["rows"] as? [[String: Any]] ?? []).compactMap(Self.archived)
            archiveLoading = false; archiveRequest = nil
        default: break
        }
    }

    private func settle(request: String?, refusal: String, created: String?) {
        guard let request, let origin = requests.removeValue(forKey: request) else { return }
        let next = followUps.removeValue(forKey: request)
        if !refusal.isEmpty {
            switch origin {
            case .sheet, .worktree: sheetPending = false; sheetNotice = refusal
            case .board: notice = refusal
            }
            return
        }
        if let next {
            // team_task_user answers with `team_tasks`, never `tasks_board`,
            // so a member change after an edit is the chain's last step.
            if next["command"] as? String == "team_task_user" {
                _ = write(next)
            } else {
                dispatch(next, origin)
                return
            }
        }
        if origin == .worktree { requestedChat = created }
        if origin.isSheet { sheetPending = false; sheetNotice = ""; sheetDone += 1 }
    }

    /// Send one command with a fresh request; `then` follows once it is accepted.
    @discardableResult private func dispatch(_ command: [String: Any], _ origin: Origin, then: [String: Any]? = nil) -> Bool {
        var command = command
        let request = UUID().uuidString
        command["request"] = request
        requests[request] = origin
        if let then { followUps[request] = then }
        if origin.isSheet { sheetPending = true; sheetNotice = "" } else { notice = "" }
        guard write(command) else {
            requests[request] = nil; followUps[request] = nil
            if origin.isSheet { sheetPending = false; sheetNotice = "Chat is disconnected." } else { notice = "Chat is disconnected." }
            return false
        }
        return true
    }

    /// A sheet closed without waiting: whatever it sent still answers, on the board.
    func closeSheet() {
        for (request, origin) in requests where origin.isSheet { requests[request] = .board }
        sheetPending = false; sheetNotice = ""
    }

    // MARK: Tasks

    /// The task sheet's Save: a new task (Inbox, or straight to a Team), an
    /// edit of an Inbox task (and a give, when a Team was chosen), or an edit
    /// of a held Team task (and a member change).
    func save(_ task: ChatTaskItem, original: ChatTaskItem?) {
        let title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let references: [[String: Any]]
        do { references = try Self.wire(task.references) } catch { sheetNotice = Self.message(error); return }
        guard let original else {
            var command: [String: Any] = ["command": "task_create", "title": title, "detail": task.detail, "references": references]
            if let workspace = task.workspace { command["workspace"] = workspace }
            if let project = task.project { command["project"] = project }
            if let team = task.team { command["team"] = team; command["owner"] = task.owner }
            dispatch(command, .sheet)
            return
        }
        let edited = title != original.title || task.detail != original.detail || task.references != original.references
            || (original.team == nil && task.workspace != original.workspace)
        if let team = original.team {
            // A Team's held task: its words here, its member on the Team's board.
            var then: [String: Any]?
            if task.owner != original.owner {
                then = ["command": "team_task_user", "chat": team, "id": team, "task": original.id,
                        "owner": task.owner, "expectedOwner": original.owner]
            }
            if edited {
                dispatch(["command": "task_update", "task": original.id, "team": team, "expectedUpdated": original.stamp,
                          "title": title, "detail": task.detail, "references": references], .sheet, then: then)
            } else if let then {
                _ = write(then); sheetDone += 1
            } else { sheetDone += 1 }
            return
        }
        var give: [String: Any]?
        if let team = task.team { give = ["command": "task_give", "task": original.id, "team": team, "owner": task.owner] }
        if edited {
            var command: [String: Any] = ["command": "task_update", "task": original.id, "expectedUpdated": original.stamp,
                                          "title": title, "detail": task.detail, "references": references]
            command["workspace"] = task.workspace ?? NSNull()
            dispatch(command, .sheet, then: give)
        } else if let give {
            dispatch(give, .sheet)
        } else { sheetDone += 1 }
    }

    /// An Inbox task dropped on a Team card, or given from its menu.
    func give(_ task: String, to team: String, owner: String = "") {
        dispatch(["command": "task_give", "task": task, "team": team, "owner": owner], .board)
    }

    /// A to-do dropped on another project, or moved there from its menu: a
    /// folder, one of the user's named projects, or neither.
    func move(_ task: ChatTaskItem, folder: String?, project: String?) {
        dispatch(["command": "task_update", "task": task.id, "expectedUpdated": task.stamp,
                  "workspace": folder.map { $0 as Any } ?? NSNull(), "project": project.map { $0 as Any } ?? NSNull()], .board)
    }

    func runInWorktree(_ task: ChatTaskItem, workspace: String, baseBranch: String, approvalMode: String,
                       seats: [ChatRosterSeat], run: ChatRosterRun) {
        var command = teamSettings(approvalMode: approvalMode, seats: seats, run: run)
        command["command"] = "task_run_worktree"
        command["task"] = task.id
        command["expectedUpdated"] = task.stamp
        command["workspace"] = workspace
        command["baseBranch"] = baseBranch
        dispatch(command, .worktree)
    }
    /// A Team task dragged between lanes: the inspector's own command.
    func assign(_ task: ChatTaskItem, to owner: String) {
        guard let team = task.team, owner != task.owner else { return }
        if !write(["command": "team_task_user", "chat": team, "id": team, "task": task.id, "owner": owner, "expectedOwner": task.owner]) {
            notice = "Chat is disconnected."
        }
    }
    /// Start or stop one member, as the inspector's member card does; the
    /// answer is the chat's own `team` event, not the board's.
    func controlMember(team: String, member: String, start: Bool) {
        if !write(["command": start ? "team_member_start" : "team_member_stop", "id": team, "chat": team,
                   "member": member, "request": UUID().uuidString]) { notice = "Chat is disconnected." }
    }
    /// Post every held task of a Team now, as an update if it is running.
    func sendNow(team: String) { dispatch(["command": "task_send_now", "team": team], .board) }
    func takeBack(_ task: ChatTaskItem) {
        guard let team = task.team else { return }
        dispatch(["command": "task_take_back", "team": team, "task": task.id], .board)
    }
    func delete(_ task: ChatTaskItem, fromSheet: Bool = false) {
        var command: [String: Any] = ["command": "task_delete", "task": task.id]
        if let team = task.team { command["team"] = team }
        dispatch(command, fromSheet ? .sheet : .board)
    }

    // MARK: Teams and the board

    /// New Team: the Code chat, its folders, approval mode and roster, on the board.
    func createTeam(name: String, folders: [String], approvalMode: String, seats: [ChatRosterSeat], run: ChatRosterRun) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 120 else { sheetNotice = "Name the Team (at most 120 characters)."; return }
        guard !folders.isEmpty else { sheetNotice = "Choose folders that exist."; return }
        var command = teamSettings(approvalMode: approvalMode, seats: seats, run: run)
        command["command"] = "team_create"
        command["name"] = clean
        command["folders"] = folders
        dispatch(command, .sheet)
    }

    private func teamSettings(approvalMode: String, seats: [ChatRosterSeat], run: ChatRosterRun) -> [String: Any] {
        // The members exactly as Code's roster picker sends them (configure_team).
        let members: [[String: Any]] = seats.map { seat in
            ["name": seat.name, "choice": seat.choice, "effort": seat.effort, "speed": seat.speed, "responsibility": seat.responsibility,
             "rank": seat.rank]
        }
        let execution = ChatTeamExecution(mode: run.mode, contextTokens: run.contextTokens, processes: run.processes,
                                          minutes: run.minuteLimit, tokens: run.tokenLimit, structure: run.structure,
                                          resumeAtReset: run.resumeAtReset)
        return ["approvalMode": approvalMode, "members": members, "execution": execution.wire]
    }
    /// A board Team's own folders beyond its primary (idle only).
    func setFolders(team: String, folders: [String]) {
        dispatch(["command": "team_folders", "chat": team, "folders": folders], .board)
    }
    func removeFromBoard(_ team: String) { dispatch(["command": "board_remove", "chat": team], .board) }
    /// The header's limit: nil is no limit, the default.
    func setLimit(_ limit: Int?) {
        dispatch(["command": "board_limit", "limit": limit.map { $0 as Any } ?? NSNull()], .board)
    }
    /// Deny or Allow once, from a card: the same command Code sends, for any
    /// chat. The Host checks the id against that chat's pending approval.
    func answer(_ approval: ChatApproval, team: String, allow: Bool) {
        guard write(["command": "approve", "chat": team, "id": approval.id, "allow": allow]) else {
            notice = "Chat is disconnected."; return
        }
        // The card stops offering the answer until the next board says otherwise.
        if let index = snapshot.teams.firstIndex(where: { $0.id == team && $0.approval?.id == approval.id }) {
            snapshot.teams[index].approval = nil
            snapshot.teams[index].state = .working
        }
    }
    func open(_ team: String) { openInCode?(team) }

    // MARK: Archive

    func loadArchive() {
        let request = UUID().uuidString
        archiveRequest = request; archiveLoading = true
        if !write(["command": "tasks_archive", "request": request]) { archiveLoading = false; archiveRequest = nil }
    }
    func clearArchive() {
        archive = []
        dispatch(["command": "archive_clear"], .board)
    }

    // MARK: References

    private struct Refusal: Error { var text: String }
    private static func message(_ error: Error) -> String { (error as? Refusal)?.text ?? error.localizedDescription }

    /// A task's whole reference list as the Host takes it: kept ones by id,
    /// new files by path (a PDF with its text, as message attachments carry
    /// it), links by address and name.
    static func wire(_ references: [ChatTaskReference]) throws -> [[String: Any]] {
        try references.map { reference in
            guard reference.local else { return ["id": reference.id] }
            if reference.kind == .link { return ["url": reference.location, "name": reference.name] }
            var item: [String: Any] = ["path": reference.location]
            if URL(fileURLWithPath: reference.location).pathExtension.lowercased() == "pdf" {
                guard let document = PDFDocument(url: URL(fileURLWithPath: reference.location)), let text = document.string,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw Refusal(text: "\(reference.name) has no extractable text. Add images of its pages instead.")
                }
                guard text.count <= 200_000 else { throw Refusal(text: "Choose a PDF with less than 200,000 characters of text.") }
                item["extractedText"] = text
            }
            return item
        }
    }

    /// Files from a panel, a drop or a paste, as new references: images by
    /// their extension, anything else a file. The Host checks sizes and counts.
    static func references(files urls: [URL]) -> [ChatTaskReference] {
        urls.filter(\.isFileURL).compactMap { url in
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue else { return nil }
            let image = ["png", "jpg", "jpeg", "gif", "webp"].contains(url.pathExtension.lowercased())
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            return ChatTaskReference(id: "new-" + UUID().uuidString, kind: image ? .image : .file, name: url.lastPathComponent,
                                     location: url.path, size: size, local: true)
        }
    }
    /// A typed or pasted link, if it is one the Host accepts.
    static func reference(link text: String) -> ChatTaskReference? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host,
              value.count <= 2000 else { return nil }
        return ChatTaskReference(id: "new-" + UUID().uuidString, kind: .link, name: host, location: value, local: true)
    }
    /// A pasted screenshot: written to a temporary PNG the Host copies in.
    static func reference(image: NSImage) -> ChatTaskReference? {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: .png, properties: [:]) else { return nil }
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("provider-hub-task-paste", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: ".")
        let url = folder.appendingPathComponent("Screenshot \(stamp).png")
        guard (try? data.write(to: url)) != nil else { return nil }
        return references(files: [url]).first
    }

    // MARK: Decoding

    private struct WireReference: Decodable { var id: String; var kind: String; var name: String; var path: String?; var size: Int?; var url: String? }
    private struct WireDelivery: Decodable { var state: String }
    private struct WireTask: Decodable {
        var id: String; var title: String; var detail: String?; var references: [WireReference]?; var workspace: String?; var project: String?; var place: String?
        var owner: String?; var ownerName: String?; var status: String?; var source: String?; var delivery: WireDelivery?
        var created: String?; var updated: String?; var completedAt: String?
    }
    private struct WireSeat: Decodable {
        var id: String; var name: String; var choice: String?; var effort: String?; var status: String?; var nextStep: String?
        var failure: String?; var responsibility: String?; var usage: Int?; var context: Int?
    }
    private struct WireApproval: Decodable { var id: String; var summary: String; var detail: String?; var member: String? }
    private struct WireTeam: Decodable {
        var chat: String; var title: String; var updated: String?; var workspace: String?; var folders: [String]?
        var approvalMode: String?; var mode: String?; var enabled: Bool?; var state: String?; var waitReason: String?
        var failure: String?; var busy: Bool?; var active: Bool?; var members: [WireSeat]?; var approval: WireApproval?
        var held: Int?
        var taskWorktree: ChatTasksTeam.Worktree?
        var place: String?
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ raw: Any?) -> T? {
        guard let raw, JSONSerialization.isValidJSONObject(raw), let data = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// ISO 8601 as the Host writes it (Python's isoformat, with or without
    /// fractions of a second).
    static func date(_ stamp: String?) -> Date? {
        guard let stamp, !stamp.isEmpty else { return nil }
        let whole = stamp.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: whole)
    }

    private static func reference(_ wire: WireReference) -> ChatTaskReference {
        let kind: ChatTaskReference.Kind = wire.kind == "image" ? .image : wire.kind == "link" ? .link : .file
        return ChatTaskReference(id: wire.id, kind: kind, name: wire.name, location: wire.url ?? wire.path ?? "", size: wire.size)
    }

    private static func task(_ wire: WireTask, team: String?) -> ChatTaskItem {
        ChatTaskItem(id: wire.id, title: wire.title, detail: wire.detail ?? "", references: (wire.references ?? []).map(reference),
                     team: team, owner: wire.owner ?? "", status: wire.status ?? "pending", workspace: wire.workspace, project: wire.project, place: wire.place,
                     updated: date(wire.updated) ?? date(wire.created) ?? Date(), ownerName: wire.ownerName ?? "",
                     source: wire.source, delivery: wire.delivery?.state, stamp: wire.updated ?? "", created: date(wire.created),
                     completedAt: date(wire.completedAt))
    }

    /// `tasks_board` as the board draws it. Rows that do not decode are left
    /// out one by one, so one damaged Team never hides the rest.
    static func board(_ event: [String: Any]) -> ChatTasksSnapshot {
        let inbox = (event["inbox"] as? [Any] ?? []).compactMap { decode(WireTask.self, $0) }.map { task($0, team: nil) }
        var teams: [ChatTasksTeam] = [], tasks = inbox
        for raw in event["teams"] as? [Any] ?? [] {
            guard let wire = decode(WireTeam.self, raw) else { continue }
            let seats = (wire.members ?? []).map { seat in
                ChatTasksTeam.Seat(id: seat.id, name: seat.name, choice: seat.choice ?? "", effort: seat.effort ?? "",
                                   responsibility: seat.responsibility ?? "", status: seat.status ?? "ready",
                                   nextStep: seat.nextStep ?? "", failure: seat.failure ?? "", usage: seat.usage, context: seat.context)
            }
            let state: ChatTasksTeam.State
            switch wire.state {
            case "needsApproval": state = .needsApproval
            case "failed": state = .failed
            case "working": state = .working
            case "queued": state = .waiting
            default: state = .idle
            }
            let workspace = wire.workspace ?? ""
            var folders = wire.folders ?? []
            if folders.isEmpty, !workspace.isEmpty { folders = [workspace] }
            let approval = wire.approval.map {
                ChatApproval(id: $0.id, summary: $0.summary, workspace: workspace, detail: $0.detail, chat: wire.chat)
            }
            let asker = wire.approval?.member.flatMap { name in name.isEmpty ? nil : seats.first { $0.name == name }?.id }
            teams.append(ChatTasksTeam(id: wire.chat, name: wire.title.isEmpty ? "Untitled Team" : wire.title, seats: seats,
                                       workspaces: folders, approvalMode: wire.approvalMode ?? "manual", state: state,
                                       approval: approval, approvalSeat: asker, mode: wire.mode ?? "task",
                                       updated: date(wire.updated) ?? Date(), waitReason: wire.waitReason ?? "",
                                       failure: wire.failure ?? "", held: wire.held ?? 0, busy: wire.busy ?? false,
                                       enabled: wire.enabled ?? true, taskWorktree: wire.taskWorktree, place: wire.place))
            let rows = ((raw as? [String: Any])?["tasks"] as? [Any] ?? []).compactMap { decode(WireTask.self, $0) }
            tasks += rows.map { task($0, team: wire.chat) }
        }
        let activity = (event["activity"] as? [Any] ?? []).compactMap { decode(ChatTaskThread.self, $0) }
        return ChatTasksSnapshot(teams: teams, tasks: tasks, limit: event["limit"] as? Int,
                                 hostCeiling: event["ceiling"] as? Int ?? ChatTasksSnapshot.ceiling,
                                 hostRunning: event["running"] as? Int, archived: event["archived"] as? Int ?? 0,
                                 activity: activity, loaded: true)
    }

    static func archived(_ row: [String: Any]) -> ChatArchivedTask? {
        guard let task = row["id"] as? String, let chat = row["chat"] as? String, let title = row["title"] as? String else { return nil }
        return ChatArchivedTask(task: task, chat: chat, team: row["team"] as? String ?? "", title: title,
                                detail: row["detail"] as? String ?? "", owner: row["owner"] as? String ?? "",
                                ownerName: row["ownerName"] as? String ?? "", source: row["source"] as? String,
                                completedAt: date(row["completedAt"] as? String), place: row["place"] as? String)
    }
}
