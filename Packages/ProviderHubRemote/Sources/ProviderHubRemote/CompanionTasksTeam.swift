import SwiftUI

/// One Team's page on the Tasks board: its members and what each holds, its
/// tasks (Unassigned, then each member's), Send now for held tasks, and Open
/// in Code. Drawn from the `tasks` panel, so it follows the board live.
struct CompanionTasksTeam: View {
    @ObservedObject var model: CompanionModel
    var chat: String
    var openInCode: () -> Void
    @State private var notice = ""
    @State private var confirmRemove = false
    @State private var newTask = false

    var body: some View {
        Group {
            if let team = model.store.tasksBoard?.team(chat) { content(team) }
            else {
                Text("This Team is no longer on the board.").font(.callout).foregroundStyle(CompanionTheme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(model.store.tasksBoard?.team(chat)?.title ?? "Team").companionInlineTitle()
        .sheet(isPresented: $newTask) { CompanionNewTaskSheet(model: model, team: chat) }
        .confirmationDialog("Take this Team off the board?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove from board", role: .destructive) { run(RemoteTasksCommand.boardRemove(team: chat)) }
        } message: { Text("The chat, its Team and its tasks stay as they are. Held tasks wait until it returns.") }
    }

    private func content(_ team: RemoteBoardTeam) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header(team)
                if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(CompanionTheme.yolo).textSelection(.enabled) }
                if let approval = team.approval { CompanionBoardApproval(model: model, team: team, approval: approval, notice: $notice) }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Members").font(.subheadline.weight(.semibold))
                    ForEach(team.members) { seat in member(seat, team: team) }
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Tasks").font(.subheadline.weight(.semibold))
                        Spacer()
                        Button { newTask = true } label: { Label("Add", systemImage: "plus").font(.footnote.weight(.medium)) }
                            .buttonStyle(.plain).companionHover().disabled(!model.tasksAvailable)
                    }
                    if team.tasks.isEmpty { Text("No tasks yet.").font(.footnote).foregroundStyle(CompanionTheme.secondary) }
                    group("Unassigned", team.unassigned, team: team)
                    ForEach(team.members) { seat in group(seat.name, team.tasks(of: seat.id), team: team) }
                    if team.truncated { Text("More tasks are on your Mac.").font(.caption).foregroundStyle(CompanionTheme.secondary) }
                }
            }.modifier(CompanionColumn()).padding(.vertical, 14)
        }
    }

    private func header(_ team: RemoteBoardTeam) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                CompanionTeamMarks(model: model, members: team.members, size: 24)
                Spacer()
                CompanionTaskChip(text: team.state.label, color: team.state.color)
            }
            if team.state == .queued, !team.waitReason.isEmpty { Text(team.waitReason).font(.caption).foregroundStyle(CompanionTheme.secondary) }
            if team.state == .failed, !team.failure.isEmpty { Text(team.failure).font(.caption).foregroundStyle(CompanionTheme.yolo) }
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Circle().fill(CompanionTheme.approvalColor(team.approvalMode)).frame(width: 6, height: 6)
                    Text(CompanionTheme.approvalLabel(team.approvalMode))
                }.foregroundStyle(CompanionTheme.approvalColor(team.approvalMode))
                if let primary = team.folders.first { Label(primary.name, systemImage: "folder").lineLimit(1) }
                if team.folders.count > 1 { Text("+\(team.folders.count - 1)") }
            }.font(.caption).foregroundStyle(CompanionTheme.secondary)
            HStack(spacing: 8) {
                if team.held > 0 {
                    Button { run(RemoteTasksCommand.sendNow(team: team.chat)) } label: {
                        Label(team.held == 1 ? "Send 1 now" : "Send \(team.held) now", systemImage: "paperplane")
                    }.buttonStyle(.borderedProminent).tint(CompanionTheme.ink)
                }
                Button { openInCode() } label: { Label("Open in Code", systemImage: "bubble.left.and.text.bubble.right") }
                    .buttonStyle(.bordered)
                Spacer()
                Menu {
                    Button("Remove from board", role: .destructive) { confirmRemove = true }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 36, height: 36) }.accessibilityLabel("More")
            }.font(.footnote.weight(.semibold)).disabled(!model.isConnected)
        }.padding(12).companionCard(cornerRadius: CompanionTheme.panelRadius)
    }

    private func member(_ seat: RemoteBoardSeat, team: RemoteBoardTeam) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            CompanionProviderMark(presentation: model.brand(of: seat), size: 14)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(seat.name).font(.footnote.weight(.semibold))
                    if seat.isWorking { ProgressView().controlSize(.mini) }
                    if seat.status == "error" { Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(CompanionTheme.yolo) }
                }
                Text(team.current(of: seat.id)?.title ?? (seat.isWorking ? "Working" : "Nothing in hand"))
                    .font(.caption).foregroundStyle(CompanionTheme.secondary).lineLimit(2)
                if !seat.failure.isEmpty { Text(seat.failure).font(.caption2).foregroundStyle(CompanionTheme.yolo).lineLimit(2) }
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 2).accessibilityElement(children: .combine)
    }

    @ViewBuilder private func group(_ title: String, _ tasks: [RemoteTaskItem], team: RemoteBoardTeam) -> some View {
        if !tasks.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(CompanionTheme.secondary)
                ForEach(tasks) { task in row(task, team: team) }
            }
        }
    }

    private func row(_ task: RemoteTaskItem, team: RemoteBoardTeam) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: task.status == "completed" ? "checkmark.circle.fill" : "circle")
                .font(.caption).foregroundStyle(CompanionTheme.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(task.title).font(.footnote).strikethrough(task.status == "completed").lineLimit(3)
                HStack(spacing: 6) {
                    CompanionTaskChip.status(task.status)
                    if task.isHeld { CompanionTaskChip(text: "Held", color: CompanionTheme.manual) }
                    if task.isSent { CompanionTaskChip(text: "Sent", color: CompanionTheme.secondary) }
                    if task.source == "member" { Text("by a member").font(.caption2).foregroundStyle(CompanionTheme.secondary) }
                }
            }
            Spacer(minLength: 0)
            Menu {
                if task.isOpen {
                    Menu("Assign to") {
                        Button { assign(task, to: "", team: team) } label: { owner("Unassigned", task.owner.isEmpty) }
                        ForEach(team.members) { seat in
                            Button { assign(task, to: seat.id, team: team) } label: { owner(seat.name, task.owner == seat.id) }
                        }
                    }
                }
                if task.isHeld {
                    if task.status == "pending" { Button("Take back to Inbox") { run(RemoteTasksCommand.takeBack(task: task.id, team: team.chat)) } }
                    Button("Delete", role: .destructive) { run(RemoteTasksCommand.delete(task: task.id, team: team.chat)) }
                }
            } label: { Image(systemName: "ellipsis").frame(width: 32, height: 28).contentShape(Rectangle()) }
                .companionHover().accessibilityLabel("Task actions").disabled(!model.isConnected || !task.isOpen && !task.isHeld)
        }.padding(8).companionCard(cornerRadius: CompanionTheme.rowRadius)
    }

    @ViewBuilder private func owner(_ name: String, _ chosen: Bool) -> some View {
        if chosen { Label(name, systemImage: "checkmark") } else { Text(name) }
    }

    private func assign(_ task: RemoteTaskItem, to owner: String, team: RemoteBoardTeam) {
        guard owner != task.owner else { return }
        run(RemoteTasksCommand.assign(team: team.chat, task: task.id, owner: owner, expectedOwner: task.owner))
    }

    private func run(_ command: RemoteCommand) {
        Task { @MainActor in
            do { _ = try await model.performTasks(command); notice = "" }
            catch { notice = error.localizedDescription }
        }
    }
}

extension CompanionModel {
    /// Sends a control for the selected chat, once the Mac has it selected too.
    func sendSelected(_ build: (String) -> RemoteCommand) {
        guard isConnected, let chat = selectedChatID, store.selectedID == chat else { return }
        link?.send(build(chat))
    }
}

/// The selected chat's Team task board in the inspector (the `teamTasks`
/// panel): Unassigned, then each member's tasks; add, assign and finish.
/// Nothing added here is posted to the Team: only the Tasks board posts.
struct CompanionTeamTaskBoard: View {
    @ObservedObject var model: CompanionModel
    var board: RemoteTeamTasks
    @State private var title = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(spacing: 6) {
                Text("Team tasks").font(.system(size: 12, weight: .semibold))
                let open = board.tasks.filter(\.isOpen).count
                Text("\(open) open").font(.system(size: 10.5)).foregroundStyle(CompanionTheme.secondary)
                Spacer()
                if board.onBoard { CompanionTaskChip(text: "On the Tasks board", color: CompanionTheme.secondary) }
            }
            if board.tasks.isEmpty {
                Text("No tasks yet.").font(.system(size: 11.5)).foregroundStyle(CompanionTheme.secondary)
            }
            group("Unassigned", board.unassigned)
            ForEach(board.members) { seat in group(seat.name, board.tasks(of: seat.id)) }
            if board.truncated { Text("More tasks are on your Mac.").font(.system(size: 10.5)).foregroundStyle(CompanionTheme.secondary) }
            if board.enabled {
                HStack(spacing: 6) {
                    TextField("Add a task", text: $title).textFieldStyle(.plain).font(.system(size: 12))
                        .padding(.horizontal, 8).frame(height: 30).background(CompanionTheme.cardFill, in: RoundedRectangle(cornerRadius: CompanionTheme.rowRadius))
                        .onSubmit(add)
                    Button(action: add) { Image(systemName: "plus").frame(width: 30, height: 30) }
                        .buttonStyle(.plain).companionHover().disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityLabel("Add task")
                }
            }
        }
    }

    private func add() {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.sendSelected { RemoteTasksCommand.addTeamTask(chat: $0, title: text) }
        title = ""
    }

    @ViewBuilder private func group(_ name: String, _ tasks: [RemoteTaskItem]) -> some View {
        if !tasks.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(CompanionTheme.secondary)
                ForEach(tasks) { task in row(task) }
            }
        }
    }

    private func row(_ task: RemoteTaskItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: task.status == "completed" ? "checkmark.circle.fill" : "circle").font(.system(size: 10)).foregroundStyle(CompanionTheme.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title).font(.system(size: 11.5)).strikethrough(task.status == "completed").lineLimit(3)
                HStack(spacing: 4) {
                    if task.status != "pending" && task.status != "completed" { CompanionTaskChip.status(task.status) }
                    if task.isHeld { CompanionTaskChip(text: "Held", color: CompanionTheme.manual) }
                    if task.pins > 0 { Label("\(task.pins)", systemImage: "pin").font(.system(size: 9.5)).foregroundStyle(CompanionTheme.secondary) }
                }
            }
            Spacer(minLength: 0)
            Menu {
                Menu("Assign to") {
                    Button("Unassigned") { change(task, owner: "") }
                    ForEach(board.members) { seat in Button(seat.name) { change(task, owner: seat.id) } }
                }
                if task.isOpen { Button("Mark done") { change(task, status: "completed") } }
                else { Button("Reopen") { change(task, status: "pending") } }
            } label: { Image(systemName: "ellipsis").font(.system(size: 11)).frame(width: 26, height: 22).contentShape(Rectangle()) }
                .companionHover().accessibilityLabel("Task actions").disabled(!board.enabled)
        }.padding(6).background(CompanionTheme.cardFill, in: RoundedRectangle(cornerRadius: CompanionTheme.rowRadius, style: .continuous))
    }

    private func change(_ task: RemoteTaskItem, owner: String? = nil, status: String? = nil) {
        if let owner, owner == task.owner, status == nil { return }
        model.sendSelected { RemoteTasksCommand.changeTeamTask(chat: $0, task: task, owner: owner, status: status) }
    }
}
