import AppKit
import ProviderHubRemoteCore

// The Tasks board as Provider Hub sends it to a companion (PLAN.md §15.7,
// §15.9): Core's model (ProviderHubRemoteCore/CompanionTasks.swift) reads the
// global `tasks` panel and the chat-bound `teamTasks` panel and builds every
// command; the iOS companion reads the same. What is here is the remote's
// own: what its views ask of those values, and the one place it reads them
// from the model.

extension RemoteTaskItem {
    /// Completed: drawn quietly, counted as done.
    var done: Bool { !isOpen }
    var images: Int { references.filter { $0.kind == "image" }.count }
}

extension RemoteBoardTeam {
    /// Tasks completed, for "k of n done".
    var done: Int { tasks.filter(\.done).count }
    /// Every task done and nothing left: the card says Done.
    var finished: Bool { !tasks.isEmpty && tasks.allSatisfy(\.done) }
}

extension RemoteTasksBoard {
    /// Every folder a Team works in, once each, in board order: the filter's.
    var folders: [RemoteFolder] {
        var seen = Set<String>()
        return (teams.flatMap(\.folders) + activity.flatMap(\.folders)).filter { seen.insert($0.path).inserted }
    }

    /// The board's order, narrowed to the Teams that work in one folder.
    func ordered(in folder: String? = nil) -> [RemoteBoardTeam] {
        orderedTeams.filter { team in folder == nil || team.folders.contains { $0.path == folder } }
    }

    func count(_ state: RemoteBoardState) -> Int { teams.filter { $0.state == state }.count }
}

/// The task board's words, glyphs and tones, as the Mac's inspector and
/// board draw them (ChatTaskStatus).
enum TaskStatus {
    static let order = ["pending", "in_progress", "blocked", "paused", "completed"]

    static func label(_ status: String) -> String {
        status == "in_progress" ? "In progress" : status.prefix(1).uppercased() + status.dropFirst()
    }
    static func tone(_ status: String) -> NSColor? {
        switch status {
        case "blocked", "paused": return Theme.removed
        case "completed": return Theme.added
        default: return nil
        }
    }
    static func symbol(_ status: String) -> String {
        switch status {
        case "in_progress": return "circle.dashed"
        case "blocked": return "exclamationmark.circle"
        case "paused": return "pause.circle"
        case "completed": return "checkmark.circle.fill"
        default: return "circle"
        }
    }
    /// The state glyph in the member's accent while that member works on it.
    static func color(_ status: String, accent: NSColor? = nil) -> NSColor {
        tone(status) ?? (status == "in_progress" ? accent : nil) ?? Theme.secondaryInk
    }
}

/// Context the inspector can pin to a Team task (`team_task_user` `pin`):
/// a Blackboard post or file by its id, or a to-do as `lane:item`.
struct TaskPin: Equatable {
    var kind: String
    var ref: String
    var label: String

    var heading: String {
        switch kind {
        case "post": return "Blackboard posts"
        case "file": return "Blackboard files"
        default: return "To-dos"
        }
    }

    var value: RemoteValue { .object(["kind": .string(kind), "ref": .string(ref)]) }

    /// What a chat's panels offer to pin: its Blackboard's posts and files,
    /// then every to-do on every list. Labels are cut to fit a menu.
    static func choices(blackboard: RemoteValue, todos: RemoteValue) -> [TaskPin] {
        func cut(_ text: String) -> String { text.count > 60 ? String(text.prefix(59)) + "…" : text }
        var out: [TaskPin] = []
        for post in blackboard["posts"].rows where !post["id"].text.isEmpty {
            out.append(TaskPin(kind: "post", ref: post["id"].text, label: cut(post["key"].text.isEmpty ? post["body"].text : post["key"].text + " — " + post["body"].text)))
        }
        for file in blackboard["attachments"].rows where !file["id"].text.isEmpty {
            out.append(TaskPin(kind: "file", ref: file["id"].text, label: cut(file["name"].text.isEmpty ? "File" : file["name"].text)))
        }
        let lanes = todos["lanes"].rows + (todos["shared"] == .null ? [] : [todos["shared"]])
        for lane in lanes where !lane["id"].text.isEmpty {
            for item in lane["items"].rows where !item["id"].text.isEmpty {
                out.append(TaskPin(kind: "todo", ref: lane["id"].text + ":" + item["id"].text, label: cut(item["content"].text)))
            }
        }
        return out
    }
}

/// A file picked for a task before it goes up: its name and bytes.
struct TaskFile: Equatable {
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var name: String
    var data: Data
    var isImage: Bool { ["png", "jpg", "jpeg", "gif", "webp"].contains((name as NSString).pathExtension.lowercased()) }
}

/// What a new or edited task says, and where it goes.
struct TaskDraft: Equatable {
    /// The task being edited, or nil for a new one.
    var task: String?
    /// The Team holding the task being edited: a held board task, whose words
    /// change and which stays with that Team. Nil for an Inbox task.
    var heldTeam: String?
    /// The description as the panel sent it. The panel clips long ones
    /// (1,000 characters in the Inbox, 600 on the board), so an unchanged
    /// description is never sent back, and a clipped one is not editable here.
    var sentDetail: String?
    var detailClipped = false
    /// Its `updated` as the panel sent it, which the Mac checks the edit against.
    var expectedUpdated: Int?
    var title = "", detail = ""
    var workspace: String?
    var files: [TaskFile] = []
    var links: [RemoteTaskLink] = []
    /// What an edited task already carries; a companion does not edit them.
    var kept: [RemoteTaskReference] = []
    /// The Team to give it to; nil keeps it in the Inbox.
    var team: String?
    var owner = ""

    var ready: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

extension RemoteModel {
    /// Provider Hub with the Tasks board (extension 7).
    var tasksAvailable: Bool { store.tasksAvailable }
    /// The board as the Mac last sent it. Core's store keeps the panel
    /// through a change of chat once `tasks` is in its kept controls; until
    /// then the copy the model keeps stands in.
    var board: RemoteTasksBoard? { tasksAvailable ? store.tasksBoard ?? RemoteTasksBoard(tasksPanel) : nil }
    /// The selected chat's Team task board, for the inspector.
    var teamTaskBoard: RemoteTeamTasks? { selectionBound ? store.teamTasks : nil }

    /// Asks the Mac for the board; it answers with the `tasks` panel.
    func refreshTasks() {
        guard isConnected, tasksAvailable else { return }
        perform(RemoteTasksCommand.subscribe()) { _ in }
    }

    /// A board command Core built. `done` runs once, with the Mac's refusal or nil.
    func tasks(_ command: RemoteCommand, done: @escaping (String?) -> Void = { _ in }) {
        guard tasksAvailable else { done("Update Provider Hub on your Mac to use Tasks."); return }
        perform(command) { result in
            if case .failure(let error) = result { done(error.message) } else { done(nil) }
        }
    }

    /// Even the first seat of a new board Team has a name and run settings.
    var newTeamRoster: ChatRosterState {
        let current = ChatRosterSeat(name: "", choice: configuration["choice"].text)
        let seat = ChatRoster.newSeat(after: current, taken: [], choices: pickerChoices)
        return ChatRosterState(seats: seat.map { [$0] } ?? [], teamOn: false, board: true, panelAvailable: panelHost)
    }

    func createTeam(name: String, folders: [String], approvalMode: String, seats: [ChatRosterSeat], run: ChatRosterRun,
                    done: @escaping (String?) -> Void) {
        tasks(RemoteTasksCommand.createTeam(name: name, folders: folders, approvalMode: approvalMode,
                                            members: CompanionRoster.members(seats, panel: panelHost),
                                            execution: CompanionRoster.execution(run, panel: panelHost)), done: done)
    }

    /// The archive, newest first; `done` gets its rows, or the Mac's refusal.
    func loadArchive(done: @escaping (Result<[RemoteArchivedTask], RemoteFailure>) -> Void) {
        guard tasksAvailable else { done(.failure(RemoteFailure("Update Provider Hub on your Mac to use Tasks."))); return }
        perform(RemoteTasksCommand.archive()) { result in done(result.map(RemoteArchivedTask.rows)) }
    }

    /// Whether any chat is a Team on the board, for the rail's menu.
    func isOnBoard(_ chat: String) -> Bool { board?.team(chat) != nil }

    /// Whether the chat on screen is a Team on the board; nil until the board is known.
    var selectedOnBoard: Bool? {
        guard let board, let chat = selectedChatID else { return nil }
        return board.team(chat) != nil
    }

    /// Show on Tasks Board, or Remove from Board, for a chat.
    func setOnBoard(_ on: Bool, chat: String, done: @escaping (String?) -> Void = { _ in }) {
        tasks(on ? RemoteTasksCommand.boardAdd(team: chat) : RemoteTasksCommand.boardRemove(team: chat), done: done)
    }

    /// Sets a Team task's status, or pins context to it: the selected chat's own control.
    func setTeamTaskStatus(_ task: RemoteTaskItem, _ status: String, done: @escaping (String?) -> Void = { _ in }) {
        guard selectionBound, let chat = selectedChatID else { done("Open the chat first."); return }
        tasks(RemoteTasksCommand.changeTeamTask(chat: chat, task: task, status: status), done: done)
    }
    func pinToTeamTask(_ task: RemoteTaskItem, _ pin: TaskPin, done: @escaping (String?) -> Void = { _ in }) {
        guard selectionBound, let chat = selectedChatID else { done("Open the chat first."); return }
        tasks(RemoteTasksCommand.teamTaskUser(chat: chat, ["task": .string(task.id), "expectedOwner": .string(task.owner), "pin": pin.value]), done: done)
    }

    /// Answers a board Team's approval, checked against the board's own.
    func boardApprove(_ team: RemoteBoardTeam, allow: Bool, done: @escaping (String?) -> Void = { _ in }) {
        guard let approval = team.approval else { return }
        tasks(RemoteTasksCommand.approve(team: team.chat, approval: approval.id, allow: allow), done: done)
    }

    /// The selected chat's Team task board: add a task, or move one.
    func addTeamTask(_ title: String, done: @escaping (String?) -> Void = { _ in }) {
        guard selectionBound, let chat = selectedChatID else { done("Open the chat first."); return }
        tasks(RemoteTasksCommand.addTeamTask(chat: chat, title: title), done: done)
    }
    func moveTeamTask(_ task: RemoteTaskItem, to owner: String, done: @escaping (String?) -> Void = { _ in }) {
        guard selectionBound, let chat = selectedChatID else { done("Open the chat first."); return }
        tasks(RemoteTasksCommand.changeTeamTask(chat: chat, task: task, owner: owner), done: done)
    }

    /// Writes a task: uploads its files one at a time, then creates it in the
    /// Inbox or gives it straight to a Team; an edit changes its words only,
    /// then gives it if a Team was chosen.
    func saveTask(_ draft: TaskDraft, done: @escaping (String?) -> Void) {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 200 else { done("Give the task a title of at most 200 characters."); return }
        guard draft.detail.count <= 8_000 else { done("Keep the description to 8,000 characters."); return }
        if let task = draft.task {
            let detail = draft.detailClipped || draft.detail == draft.sentDetail ? nil : draft.detail
            let update = RemoteTasksCommand.update(task: task, team: draft.heldTeam, expectedUpdated: draft.expectedUpdated ?? 0, title: title,
                                                   detail: detail, workspace: draft.heldTeam == nil ? draft.workspace : nil)
            tasks(update) { [weak self] refusal in
                guard refusal == nil, draft.heldTeam == nil, let team = draft.team else { done(refusal); return }
                self?.tasks(RemoteTasksCommand.give(task: task, team: team, owner: draft.owner), done: done)
            }
            return
        }
        guard draft.files.count <= 8, draft.links.count <= 8 else { done("A task holds at most 8 files and 8 links."); return }
        guard draft.files.allSatisfy({ $0.data.count <= 8 * 1024 * 1024 }), draft.files.reduce(0, { $0 + $1.data.count }) <= 20 * 1024 * 1024 else {
            done("Files may be up to 8 MiB each and 20 MiB in all."); return
        }
        var uploaded: [String] = []
        func next(_ index: Int) {
            guard index < draft.files.count else {
                tasks(RemoteTasksCommand.create(title: title, detail: draft.detail, workspace: draft.workspace, uploads: uploaded,
                                                links: draft.links, team: draft.team, owner: draft.owner), done: done)
                return
            }
            let file = draft.files[index]
            // The Tasks scope's staging: RemoteTasksCommand.upload*'s actions and arguments.
            upload(DraftAttachment(name: file.name, data: file.data), chat: nil, prefix: "task_upload") { result in
                switch result {
                case .failure(let error): done(error.message)
                case .success(let handle): uploaded.append(handle); next(index + 1)
                }
            }
        }
        next(0)
    }
}
