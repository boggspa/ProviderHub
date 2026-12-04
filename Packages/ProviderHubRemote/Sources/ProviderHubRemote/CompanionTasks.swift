import CryptoKit
import Foundation
import SwiftUI

// The Tasks board on the iOS companion: the board list (this file), a Team's
// page (CompanionTasksTeam.swift) and the sheets (CompanionTasksSheets.swift).
// The model and commands are ProviderHubRemoteCore's CompanionTasks.swift,
// shared with Provider Hub Remote. Shown only for a Mac at extension 7 or later.

extension CompanionModel {
    /// The Mac serves the Tasks board.
    public var tasksAvailable: Bool { isConnected && store.tasksAvailable }

    /// Sends a command built by `RemoteTasksCommand` and waits for its
    /// acknowledgement: the result, or the Mac's refusal text as the error.
    @MainActor
    public func performTasks(_ command: RemoteCommand) async throws -> RemoteValue {
        guard isConnected else { throw RemoteControlFailure.rejected("Reconnect to your Mac first") }
        let id = command.requestId
        return try await withCheckedThrowingContinuation { continuation in
            pendingControls[id] = continuation
            link?.send(command)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                self?.pendingControls.removeValue(forKey: id)?.resume(throwing: RemoteControlFailure.rejected("The Mac did not acknowledge this action. Reconnect and try again."))
            }
        }
    }

    /// Subscribes to the board, so the `tasks` panel arrives and follows every change.
    public func subscribeTasks() {
        guard tasksAvailable else { return }
        link?.send(RemoteTasksCommand.subscribe())
    }

    /// Stages one file for a task, as a message's attachments are staged, in the Tasks scope.
    @MainActor
    func uploadTaskFile(_ file: RemoteDraftAttachment) async throws -> String {
        let digest = SHA256.hash(data: file.data).map { String(format: "%02x", $0) }.joined()
        let begin = try await performTasks(RemoteTasksCommand.uploadBegin(upload: file.id, name: file.name, size: file.data.count, sha256: digest))
        var offset = begin["offset"].int
        guard offset >= 0, offset <= file.data.count else { throw RemoteControlFailure.rejected("Invalid upload offset") }
        while offset < file.data.count {
            try Task.checkCancellation()
            let end = min(file.data.count, offset + 18 * 1024)
            let reply = try await performTasks(RemoteTasksCommand.uploadChunk(upload: file.id, offset: offset,
                                                                             data: file.data.subdata(in: offset..<end).base64EncodedString()))
            guard reply["offset"].int == end else { throw RemoteControlFailure.rejected("The Mac rejected an attachment chunk") }
            offset = end
        }
        _ = try await performTasks(RemoteTasksCommand.uploadFinish(upload: file.id))
        return file.id
    }

    /// A new task: files staged first, then the task, which takes them in.
    /// A failure drops whatever was staged.
    @MainActor
    func createTask(title: String, detail: String, workspace: String?, files: [RemoteDraftAttachment], links: [RemoteTaskLink],
                    team: String?, owner: String) async throws -> String {
        var staged: [String] = []
        do {
            for file in files { staged.append(try await uploadTaskFile(file)) }
            let result = try await performTasks(RemoteTasksCommand.create(title: title, detail: detail, workspace: workspace, uploads: staged,
                                                                          links: links, team: team, owner: owner))
            return result["task"].text
        } catch {
            for token in staged { _ = try? await performTasks(RemoteTasksCommand.uploadDrop(upload: token)) }
            throw error
        }
    }

    /// Folders a task or a Team may name: the Mac's workspaces, then any the board shows.
    var taskFolders: [RemoteFolder] {
        var folders = remoteWorkspaces.compactMap { RemoteFolder($0) }
        for team in store.tasksBoard?.teams ?? [] { folders += team.folders }
        for task in store.tasksBoard?.inbox ?? [] { if let folder = task.workspace { folders.append(folder) } }
        var seen = Set<String>()
        return folders.filter { seen.insert($0.path).inserted }
    }

    /// A seat's provider mark: its own route, or its chosen model's.
    func brand(of seat: RemoteBoardSeat) -> CompanionPresentation {
        let route = seat.route.isEmpty ? String(seat.choice.split(separator: "|").first ?? "") : seat.route
        let label = models.first { $0["id"].text == seat.choice }?["label"].text ?? seat.name
        return CompanionBranding.presentation(route: route, label: label, models: models)
    }
}

extension RemoteBoardState {
    var color: Color {
        switch self {
        case .needsApproval: return CompanionTheme.manual
        case .failed: return CompanionTheme.yolo
        case .working: return CompanionTheme.brand
        case .queued, .idle: return CompanionTheme.secondary
        }
    }
}

/// A small capsule for a Team's or a task's state.
struct CompanionTaskChip: View {
    var text: String
    var color: Color
    var body: some View {
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(color).lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }
    static func status(_ status: String) -> CompanionTaskChip {
        switch status {
        case "in_progress": return .init(text: "In progress", color: CompanionTheme.brand)
        case "blocked": return .init(text: "Blocked", color: CompanionTheme.yolo)
        case "paused": return .init(text: "Paused", color: CompanionTheme.secondary)
        case "completed": return .init(text: "Done", color: CompanionTheme.secondary)
        default: return .init(text: "To do", color: CompanionTheme.secondary)
        }
    }
}

/// A Team's seats as one row of provider marks, working seats ringed.
struct CompanionTeamMarks: View {
    @ObservedObject var model: CompanionModel
    var members: [RemoteBoardSeat]
    var size: CGFloat = 22
    var body: some View {
        ChatSharedRosterStack(count: members.count, size: size, limit: 5, fill: CompanionTheme.composerFill, rim: CompanionTheme.composerRim,
                              secondary: CompanionTheme.secondary,
                              working: { members[$0].isWorking ? model.brand(of: members[$0]).accent : nil }) { index in
            CompanionProviderMark(presentation: model.brand(of: members[index]), size: size * 0.64)
        }
    }
}

/// A Team's pending approval, answered from the board.
struct CompanionBoardApproval: View {
    @ObservedObject var model: CompanionModel
    var team: RemoteBoardTeam
    var approval: RemoteBoardApproval
    @Binding var notice: String
    @State private var sending = false
    var body: some View {
        let well = RoundedRectangle(cornerRadius: CompanionTheme.blockRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(CompanionTheme.manual)
                Text(approval.member.isEmpty ? "Approval needed" : approval.member + " asks").font(.footnote.weight(.semibold))
            }
            Text(approval.summary).font(.system(.caption, design: .monospaced)).lineLimit(6).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(8).background(CompanionTheme.cardFill, in: well)
            if !approval.detail.isEmpty {
                DisclosureGroup("Action details") {
                    Text(approval.detail).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption).tint(CompanionTheme.secondary)
            }
            HStack(spacing: 8) {
                Button { answer(false) } label: {
                    Text("Deny").frame(maxWidth: .infinity, minHeight: 36).background(CompanionTheme.selection, in: well)
                }
                Button { answer(true) } label: {
                    Text("Allow once").foregroundStyle(CompanionTheme.surface).frame(maxWidth: .infinity, minHeight: 36).background(CompanionTheme.ink, in: well)
                }
            }.buttonStyle(.plain).font(.footnote.weight(.semibold)).disabled(sending || !model.isConnected)
        }.padding(10).modifier(CompanionElevation(cornerRadius: CompanionTheme.blockRadius, rim: CompanionTheme.manual.opacity(0.4)))
    }
    private func answer(_ allow: Bool) {
        (allow ? CompanionHaptic.success : CompanionHaptic.warning).play()
        sending = true
        Task { @MainActor in
            do { _ = try await model.performTasks(RemoteTasksCommand.approve(team: team.chat, approval: approval.id, allow: allow)); notice = "" }
            catch { notice = error.localizedDescription }
            sending = false
        }
    }
}

/// The Tasks board: the Inbox, then the Teams (needing approval first, then
/// failed, working, queued and idle), with the board's limit in its header.
public struct CompanionTasksView: View {
    @ObservedObject var model: CompanionModel
    /// Open a Team's chat in Code: the caller selects it and shows the chat.
    var openInCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var notice = ""
    @State private var newTask = false
    @State private var newTeam = false
    @State private var archive = false
    @State private var editing: RemoteTaskItem?
    @State private var path: [String] = []

    public init(model: CompanionModel, initialChat: String? = nil, openInCode: @escaping (String) -> Void) {
        self.model = model; self.openInCode = openInCode
        _path = State(initialValue: initialChat.map { [$0] } ?? [])
    }

    public var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let board = model.store.tasksBoard { content(board) }
                else if model.tasksAvailable {
                    VStack(spacing: 10) { ProgressView(); Text("Loading the board…").font(.caption).foregroundStyle(CompanionTheme.secondary) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text(model.isConnected ? "Update Provider Hub on your Mac to use the Tasks board." : "Reconnect to your Mac to see the Tasks board.")
                        .font(.callout).foregroundStyle(CompanionTheme.secondary).multilineTextAlignment(.center).padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Tasks").companionInlineTitle()
            .navigationDestination(for: String.self) { chat in
                if let thread = model.store.tasksBoard?.thread(chat) {
                    ScrollView {
                        activityCard(thread, expanded: true).modifier(CompanionColumn()).padding(.vertical, 14)
                    }.navigationTitle(thread.title).companionInlineTitle()
                } else if model.store.tasksBoard?.team(chat) != nil {
                    CompanionTasksTeam(model: model, chat: chat) { openInCode(chat); dismiss() }
                } else {
                    Text("This chat is no longer on the board.").font(.callout).foregroundStyle(CompanionTheme.secondary)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { newTask = true } label: { Label("New task", systemImage: "square.and.pencil") }
                        Button { newTeam = true } label: { Label("New Team", systemImage: "person.3") }
                        Divider()
                        Button { archive = true } label: { Label("Archive", systemImage: "archivebox") }
                    } label: { Image(systemName: "plus") }
                        .disabled(!model.tasksAvailable).accessibilityLabel("New task, New Team or Archive")
                }
            }
        }
        .background(CompanionTheme.surface.ignoresSafeArea()).foregroundStyle(CompanionTheme.ink)
        .task(id: model.tasksAvailable) { model.subscribeTasks() }
        .sheet(isPresented: $newTask) { CompanionNewTaskSheet(model: model) }
        .sheet(isPresented: $newTeam) { CompanionNewTeamSheet(model: model) }
        .sheet(isPresented: $archive) { CompanionTasksArchive(model: model) }
        .sheet(item: $editing) { task in CompanionInboxTaskSheet(model: model, task: task) }
    }

    private func content(_ board: RemoteTasksBoard) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                summary(board)
                if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(CompanionTheme.yolo).textSelection(.enabled) }
                inbox(board)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Teams and chats").font(.subheadline.weight(.semibold))
                    if board.orderedCards.isEmpty {
                        Text("No Teams on the board yet. Make one from +, or put a chat on the board on your Mac.")
                            .font(.footnote).foregroundStyle(CompanionTheme.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 12)], alignment: .leading, spacing: 12) {
                        ForEach(board.orderedCards) { card in
                            switch card {
                            case .team(let team): teamCard(team)
                            case .chat(let thread): activityCard(thread, expanded: false)
                            }
                        }
                    }
                }
                if board.truncated {
                    Text("Some of the board did not fit on the phone. Your Mac shows all of it.").font(.caption).foregroundStyle(CompanionTheme.secondary)
                }
            }.modifier(CompanionColumn()).padding(.vertical, 14)
        }
        .refreshable { model.subscribeTasks() }
    }

    private func activityCard(_ thread: RemoteChatActivity, expanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if !expanded {
                    Button { path.append(thread.chat) } label: {
                        HStack { Text(thread.title).lineLimit(2); Image(systemName: "chevron.right").font(.caption2) }
                    }.font(.subheadline.weight(.semibold)).buttonStyle(.plain)
                }
                Spacer()
                CompanionTaskChip(text: thread.stateLabel, color: thread.active ? CompanionTheme.brand : thread.needsAttention ? CompanionTheme.yolo : CompanionTheme.secondary)
            }
            ForEach(expanded ? thread.lanes : Array(thread.lanes.prefix(1))) { lane in
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(lane.name) · \(lane.progress)").font(.caption).foregroundStyle(CompanionTheme.secondary)
                    HStack(alignment: .top) {
                        CompanionTaskChip.status(lane.status)
                        Text(lane.title).font(.footnote).lineLimit(expanded ? nil : 2)
                    }
                }
            }
            HStack {
                if let folder = thread.folders.first { Label(folder.name, systemImage: "folder").lineLimit(1) }
                if let updated = thread.updated { Text(Date(timeIntervalSince1970: updated), style: .relative) }
            }.font(.caption).foregroundStyle(CompanionTheme.secondary)
            Button { openInCode(thread.chat); dismiss() } label: { Label("Open in Code", systemImage: "bubble.left.and.text.bubble.right") }
                .font(.footnote).disabled(!model.isConnected)
            if expanded && thread.truncated { Text("More activity is on your Mac.").font(.caption) }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading).companionCard(cornerRadius: CompanionTheme.rowRadius)
    }

    /// "2 held · 1 queued · 3 running", and the limit's menu.
    private func summary(_ board: RemoteTasksBoard) -> some View {
        HStack(spacing: 8) {
            Text(["\(board.held) held", "\(board.queued) queued", "\(board.running + board.activity.filter(\.active).count) running"].joined(separator: " · "))
                .font(.footnote).foregroundStyle(CompanionTheme.secondary).monospacedDigit()
            Spacer()
            Menu {
                ForEach(board.limitChoices, id: \.self) { limit in
                    Button { setLimit(limit) } label: {
                        let title = limit.map { "\($0) at once" } ?? "No limit"
                        if limit == board.limit { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "speedometer")
                    Text(board.limit.map { "Up to \($0)" } ?? "No limit")
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }.font(.footnote.weight(.medium)).padding(.horizontal, 8).frame(height: 30).contentShape(Rectangle())
            }.companionHover().accessibilityLabel("Teams running at once")
        }
    }

    private func setLimit(_ limit: Int?) {
        Task { @MainActor in
            do { _ = try await model.performTasks(RemoteTasksCommand.boardLimit(limit)); notice = "" }
            catch { notice = error.localizedDescription }
        }
    }

    private func inbox(_ board: RemoteTasksBoard) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Inbox").font(.subheadline.weight(.semibold))
                if !board.inbox.isEmpty { Text("\(board.inbox.count)").font(.footnote).foregroundStyle(CompanionTheme.secondary) }
                Spacer()
                Button { newTask = true } label: { Label("Add", systemImage: "plus").font(.footnote.weight(.medium)) }
                    .buttonStyle(.plain).companionHover()
            }
            if board.inbox.isEmpty {
                Text("Tasks you write here wait until you give them to a Team.").font(.footnote).foregroundStyle(CompanionTheme.secondary)
            }
            ForEach(board.inbox) { task in
                Button { editing = task } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(task.title).font(.subheadline).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 8) {
                            if let folder = task.workspace { Label(folder.name, systemImage: "folder") }
                            if !task.references.isEmpty { Label("\(task.references.count)", systemImage: "paperclip") }
                        }.font(.caption).foregroundStyle(CompanionTheme.secondary).labelStyle(.titleAndIcon)
                    }.padding(10).companionCard(cornerRadius: CompanionTheme.rowRadius).contentShape(Rectangle())
                }.buttonStyle(.plain).companionHover()
                .contextMenu {
                    Menu("Give to") { giveMenu(task, board: board) }
                    Button("Delete", role: .destructive) { run(RemoteTasksCommand.delete(task: task.id)) }
                }
            }
        }
    }

    @ViewBuilder private func giveMenu(_ task: RemoteTaskItem, board: RemoteTasksBoard) -> some View {
        ForEach(board.teams) { team in
            Menu(team.title) {
                Button("Anyone on the Team") { run(RemoteTasksCommand.give(task: task.id, team: team.chat)) }
                ForEach(team.members) { seat in Button(seat.name) { run(RemoteTasksCommand.give(task: task.id, team: team.chat, owner: seat.id)) } }
            }
        }
    }

    private func run(_ command: RemoteCommand) {
        Task { @MainActor in
            do { _ = try await model.performTasks(command); notice = "" }
            catch { notice = error.localizedDescription }
        }
    }

    private func teamCard(_ team: RemoteBoardTeam) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { path.append(team.chat) } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        CompanionTeamMarks(model: model, members: team.members, size: 20)
                        Text(team.title.isEmpty ? "Team" : team.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer(minLength: 4)
                        CompanionTaskChip(text: team.state.label, color: team.state.color)
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(CompanionTheme.secondary)
                    }
                    if team.state == .queued, !team.waitReason.isEmpty {
                        Text(team.waitReason).font(.caption).foregroundStyle(CompanionTheme.secondary)
                    }
                    if team.state == .failed, !team.failure.isEmpty {
                        Text(team.failure).font(.caption).foregroundStyle(CompanionTheme.yolo).lineLimit(3)
                    }
                    ForEach(team.members) { seat in
                        HStack(spacing: 6) {
                            CompanionProviderMark(presentation: model.brand(of: seat), size: 12)
                            Text(seat.name).font(.caption.weight(.medium)).lineLimit(1)
                            Text(team.current(of: seat.id)?.title ?? (seat.isWorking ? "Working" : "Free"))
                                .font(.caption).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
                        }
                    }
                    let open = (team.counts["pending"] ?? 0) + (team.counts["in_progress"] ?? 0) + (team.counts["blocked"] ?? 0) + (team.counts["paused"] ?? 0)
                    HStack(spacing: 10) {
                        Text("\(open) open")
                        if (team.counts["unassigned"] ?? 0) > 0 { Text("\(team.counts["unassigned"] ?? 0) unassigned") }
                        if team.held > 0 { Text("\(team.held) held") }
                    }.font(.caption2).foregroundStyle(CompanionTheme.secondary).monospacedDigit()
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if let approval = team.approval {
                CompanionBoardApproval(model: model, team: team, approval: approval, notice: $notice)
            }
        }.padding(12).companionCard(cornerRadius: CompanionTheme.panelRadius, accent: team.state == .needsApproval ? CompanionTheme.manual : nil)
            .accessibilityElement(children: .contain)
    }
}

/// Under a message the Tasks board posted, as the Mac's transcript labels it.
struct CompanionFromTasksMeta: View {
    var entry: RemoteEntry
    var size: CGFloat
    var body: some View {
        if entry.fromTasks {
            HStack(spacing: 4) {
                Image(systemName: "checklist").font(.system(size: size * 0.72, weight: .medium))
                Text("From Tasks").font(.system(size: size * 0.8))
            }.foregroundStyle(CompanionTheme.secondary).padding(.trailing, 4).accessibilityElement(children: .combine)
        }
    }
}
