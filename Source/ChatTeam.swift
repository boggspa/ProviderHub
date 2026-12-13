import SwiftUI
import UniformTypeIdentifiers

private typealias Semantic = HubTheme.Semantic

extension UTType {
    /// A Team task chip in a drag: "<chat id>\n<task id>", visible only to
    /// this process. A private type keeps the window's file-and-folder drop,
    /// which accepts URLs, from claiming it; a "chat:task" string parses as a
    /// URL. Mirrors the sidebar's chat drag (ChatWorkspaces.swift).
    static let chatTeamTask = UTType(exportedAs: "com.mistralbridge.providerhub.team-task")
}

/// The Team's progress in the inspector: member cards, tasks, Stop and
/// Resume. Members speak in the main transcript and share its composer, and
/// who is on the Team is chosen from the composer's roster chip
/// (ChatRoster.swift). There is no separate orchestration view.
struct ChatTeamControls: View {
    @ObservedObject var model: ChatModel
    @State private var expanded = true
    @State private var newTaskFor: String?
    @State private var taskTitle = ""
    @State private var expandedTasks: Set<String> = []
    /// The member card (or "" for Unassigned) a task chip is over mid-drag.
    @State private var dropTarget: String?
    @State private var showingGuide = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The header keeps its height whether or not a button sits in it.
            HStack(spacing: 10) {
                Button { expanded.toggle() } label: {
                    Label("Team", systemImage: expanded ? "chevron.down" : "chevron.right")
                }.buttonStyle(.plain).labelStyle(ChatInspectorSectionLabel()).accessibilityValue(expanded ? "Expanded" : "Collapsed")
                Spacer()
                if model.team?.enabled == true, model.busy {
                    Button("Stop Team") { model.stop() }.buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Semantic.approvalYolo)
                        .help("Stop every member’s current run")
                }
            }.frame(minHeight: 20)
            if expanded {
            if let team = model.team {
                let lookups = Self.lookups(models: model.models, tasks: model.teamTasks)
                guideLine(team.taskMode ? "One task, worked independently." : "One contribution each.")
                if !team.enabled {
                    // The roster picker offers a roster of two or more back.
                    Text(team.members.count > 1 ? "Team is off. The model chip in the composer restores it." : "Team is off.")
                        .font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk)
                }
                let unassignedRows = lookups.tasksByOwner[""] ?? []
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Unassigned · \(unassignedRows.reduce(0) { $0 + ($1.status != "completed" ? 1 : 0) })")
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(Semantic.ink)
                        Spacer()
                        Button { taskTitle = ""; newTaskFor = "" } label: {
                            Label("Task", systemImage: "plus")
                        }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                            .disabled(!model.connected || !team.enabled)
                            .popover(isPresented: Binding(get: { newTaskFor == "" }, set: { if !$0 { newTaskFor = nil } })) {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("New unassigned task").font(.headline)
                                    TextField("Task", text: $taskTitle).onSubmit { addTask("") }
                                    Button("Add task") { addTask("") }
                                        .disabled(taskTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }.padding(14).frame(width: 280)
                            }
                    }
                    taskList(owner: "", rows: unassignedRows, members: team.members)
                }.padding(10)
                    .chatSharedCard(fill: Semantic.cardFill, rim: Semantic.hairline)
                    .overlay { dropRing("") }
                    .onDrop(of: [.chatTeamTask], isTargeted: targeting("")) { receive($0, owner: "") }
                    .accessibilityHint("Drop a task here to unassign it.")
                ForEach(team.members) { member in
                    memberCard(member, team: team, lookups: lookups)
                }
                if !model.teamTasksNotice.isEmpty {
                    Text(model.teamTasksNotice).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).textSelection(.enabled)
                }
                if team.needsInput {
                    Text("Answer in the main composer to continue.").font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk)
                }
                if let advice = team.limitAdvice {
                    Text(advice)
                        .font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk).textSelection(.enabled)
                }
                if let run = team.runUsage, let tokens = run.tokens, (run.requests ?? 0) > 0 {
                    TimelineView(.periodic(from: .now, by: 60)) { tick in
                        Text(runReadout(team, tokens: tokens, now: tick.date))
                            .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
                            .help("Cumulative input, output and cache tokens across all members; not a billing estimate." +
                                  (run.usageComplete == false ? " Some requests did not report usage." : ""))
                    }
                }
                if team.canResume {
                    Button("Resume unfinished work") { model.resumeTeam() }.controlSize(.small)
                        .disabled(!model.canConfigureTeam)
                }
            } else {
                guideLine("Add a member from the model chip in the composer.")
            }
            if !model.teamNotice.isEmpty {
                Text(model.teamNotice).font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk).textSelection(.enabled)
            }
            if model.teamRequest != nil {
                HStack(spacing: 6) {
                    ChatSharedSpinner(accent: Semantic.secondaryInk, size: 10)
                    Text("Updating the Team…").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                }
            }
            } else if let team = model.team {
                let routesByID = Dictionary(model.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(team.members) { member in
                            HStack(spacing: 4) {
                                ChatProviderIcon(presentation: routesByID[member.choice]?.presentation, size: 12)
                                Text(member.name).font(.system(size: 11, weight: .medium))
                            }.help("\(member.name) · \(member.status)")
                        }
                    }.padding(10)
                }.chatSharedCard(fill: Semantic.cardFill, rim: Semantic.hairline)
            }
        }.padding(14)
    }

    private struct Lookups {
        var routesByID: [String: ChatRoute]
        var sharedProviders: Set<String>
        var tasksByOwner: [String: [ChatTeamTask]]
    }

    /// Build route, multi-account provider and task maps in one pass per render
    /// instead of scanning the catalogue and task list separately for every member.
    private static func lookups(models: [ChatRoute], tasks: [ChatTeamTask]) -> Lookups {
        var routesByID: [String: ChatRoute] = [:]
        routesByID.reserveCapacity(models.count)
        var firstAccount: [String: String] = [:]
        var sharedProviders = Set<String>()
        for route in models {
            if routesByID[route.id] == nil { routesByID[route.id] = route }
            if let prior = firstAccount[route.provider] {
                if prior != route.account { sharedProviders.insert(route.provider) }
            } else {
                firstAccount[route.provider] = route.account
            }
        }
        let tasksByOwner = Dictionary(grouping: tasks, by: \.owner)
        return Lookups(routesByID: routesByID, sharedProviders: sharedProviders, tasksByOwner: tasksByOwner)
    }

    /// One short line stays in the panel; how a Team shares the chat is one
    /// click away rather than two paragraphs on every visit.
    private func guideLine(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(text).font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk)
            Button { showingGuide = true } label: { Image(systemName: "info.circle").font(.system(size: 11)) }
                .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk)
                .help("How a Team works").accessibilityLabel("How a Team works")
                .popover(isPresented: $showingGuide, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("How a Team works").font(.headline)
                        Text(model.team?.taskMode == false
                             ? "One contribution each. Members can continue when more work is needed."
                             : "Up to \(ChatTeamSnapshot.maxMembers) members working independently on the same task.")
                        Text("Members think and read together. Workspace changes and approvals queue one at a time, using this chat’s approval mode. Tag @Name in a message to address only those members.")
                    }.font(.system(size: 12)).fixedSize(horizontal: false, vertical: true).padding(14).frame(width: 300, alignment: .leading)
                }
        }
    }

    /// A member's card and the tasks it holds; a task chip dropped on it is
    /// assigned to that member.
    private func memberCard(_ member: ChatTeamMember, team: ChatTeamSnapshot, lookups: Lookups) -> some View {
        let route = lookups.routesByID[member.choice]
        let accent = route?.accent ?? model.accent(for: member.route)
        // Which account only matters when its provider has several.
        let shared = route.map { lookups.sharedProviders.contains($0.provider) } ?? false
        let identity = [member.label, shared ? route?.accountLabel ?? member.account : "",
                        member.effort.isEmpty ? "" : ChatSharedEffort.title(member.effort)].filter { !$0.isEmpty }.joined(separator: " · ")
        let removing = member.pendingChange?.remove == true
        let working = member.status == "working" && member.pendingChange == nil && member.memberStoppedByUser != true
        let rows = lookups.tasksByOwner[member.id] ?? []
        return VStack(alignment: .leading, spacing: 8) {
            ChatSharedMemberRow(name: member.name, model: identity,
                status: member.status, responsibility: member.responsibility, nextStep: member.nextStep,
                failure: member.failureReason ?? "", waitReason: member.waitReason ?? "",
                pendingLabel: removing ? nil : member.pendingChange?.label,
                pending: member.pendingChange != nil, removing: removing, used: member.usage, limit: member.context,
                canControl: model.canControlTeamMember, stoppedByUser: member.memberStoppedByUser == true,
                needsInput: team.needsInput, accent: accent, fill: Semantic.cardFill,
                ink: Semantic.ink, secondary: Semantic.secondaryInk, warn: Semantic.contextWarn, critical: Semantic.contextCritical,
                framed: false, control: { model.controlTeamMember(member.id, start: $0) }) {
                    ChatProviderIcon(presentation: route?.presentation, size: 16)
                }
            taskList(owner: member.id, rows: rows, members: team.members)
        }.padding(10)
        .chatSharedCard(fill: Semantic.cardFill, rim: Semantic.hairline, working: working ? accent : nil)
        .overlay { dropRing(member.id) }
        .onDrop(of: [.chatTeamTask], isTargeted: targeting(member.id)) { receive($0, owner: member.id) }
        .accessibilityHint("Drop a task chip here to assign it to \(member.name).")
    }
    @ViewBuilder private func taskList(owner: String, rows: [ChatTeamTask], members: [ChatTeamMember]) -> some View {
        let open = expandedTasks.contains(owner)
        let buckets = TaskBuckets(rows)
        let active = buckets.active
        let attention = buckets.attention
        let pending = buckets.pending
        let completed = buckets.completed
        let primary = active.first ?? attention.first ?? completed.first
        VStack(alignment: .leading, spacing: 5) {
            if open {
                taskGroup("In progress", rows: active, members: members)
                taskGroup("Needs attention", rows: attention, members: members)
                taskGroup(owner.isEmpty ? "Available" : "Queued", rows: pending, members: members)
                taskGroup("Completed", rows: completed, members: members)
                if !completed.isEmpty {
                    Text("Only the latest 4 completed tasks per owner are kept. Linked context remains.")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if owner.isEmpty {
                if let first = pending.first ?? attention.first ?? active.first {
                    ChatTeamTaskChip(task: first, model: model, members: members)
                } else { Text("No unassigned tasks").font(.system(size: 10.5)).foregroundStyle(.secondary) }
            } else if let primary {
                ChatTeamTaskChip(task: primary, model: model, members: members)
            } else {
                Text("No active task").font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            if !rows.isEmpty {
                Button {
                    if open { expandedTasks.remove(owner) } else { expandedTasks.insert(owner) }
                } label: {
                    let counts = [("active", active.count), ("need attention", attention.count), ("queued", pending.count), ("completed", completed.count)]
                        .filter { $0.1 > 0 }.map { "\($0.1) \($0.0)" }.joined(separator: " · ")
                    HStack { Text(counts); Spacer(); Text(open ? "Hide tasks" : "View tasks"); Image(systemName: open ? "chevron.up" : "chevron.down") }
                }.buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .accessibilityValue(open ? "Expanded" : "Collapsed")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct TaskBuckets {
        var active: [ChatTeamTask] = []
        var attention: [ChatTeamTask] = []
        var pending: [ChatTeamTask] = []
        var completed: [ChatTeamTask] = []

        init(_ rows: [ChatTeamTask]) {
            for row in rows {
                switch row.status {
                case "in_progress": active.append(row)
                case "blocked", "paused": attention.append(row)
                case "pending": pending.append(row)
                case "completed": completed.append(row)
                default: break
                }
            }
            if completed.count > 1 {
                completed.sort { ($0.completedAt ?? $0.updated ?? "") > ($1.completedAt ?? $1.updated ?? "") }
            }
        }
    }

    @ViewBuilder private func taskGroup(_ title: String, rows: [ChatTeamTask], members: [ChatTeamMember]) -> some View {
        if !rows.isEmpty {
            Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(rows) { task in
                ChatTeamTaskChip(task: task, model: model, members: members, expanded: true)
            }
        }
    }
    private func addTask(_ owner: String) {
        let title = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        model.inspectorCommand(["command": "team_task_user", "owner": owner, "title": title])
        newTaskFor = nil; taskTitle = ""
    }
    private func assign(_ task: ChatTeamTask, to owner: String) {
        model.inspectorCommand(["command": "team_task_user", "task": task.id, "owner": owner, "expectedOwner": task.owner])
    }
    private func targeting(_ owner: String) -> Binding<Bool> {
        Binding(get: { dropTarget == owner }, set: { over in
            if over { dropTarget = owner } else if dropTarget == owner { dropTarget = nil }
        })
    }
    /// Without this a refused drop and a missing feature look the same.
    @ViewBuilder private func dropRing(_ owner: String) -> some View {
        if dropTarget == owner {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(model.activeAccent.opacity(0.08))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(model.activeAccent.opacity(0.8), lineWidth: 1.5))
                .allowsHitTesting(false)
        }
    }
    private func receive(_ providers: [NSItemProvider], owner: String) -> Bool {
        let type = UTType.chatTeamTask.identifier
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(type) }) else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
            guard let data, data.count <= 512, let text = String(data: data, encoding: .utf8) else { return }
            let parts = text.components(separatedBy: "\n")
            guard parts.count == 2 else { return }
            Task { @MainActor in
                // The chat may have changed while the drag was in flight.
                guard parts[0] == model.stateChatID, let task = model.teamTasks.first(where: { $0.id == parts[1] }),
                      task.owner != owner else { return }
                assign(task, to: owner)
            }
        }
        return true
    }
    private func runReadout(_ team: ChatTeamSnapshot, tokens: Int, now: Date) -> String {
        var parts = ["Run"]
        if let limit = team.execution?.minutes, let start = team.runUsage?.started {
            let end = team.runUsage?.ended ?? now.timeIntervalSince1970
            parts.append("\(max(0, Int((end - start) / 60))) of \(limit) min")
        }
        parts.append(tokens.formatted() + (team.execution?.tokens.map { " of \($0.formatted())" } ?? "") + " reported tokens" +
                     (team.runUsage?.usageComplete == false ? " (partial)" : ""))
        return parts.joined(separator: " · ")
    }
}

/// A task as a rounded rectangle: state glyph, title, the status as plain
/// words, and a pin count. Members set status; the chip's rim and wash carry
/// it (red blocked or paused, green completed, neutral otherwise), so the
/// route accent stays on the member card. Opening it shows the task's pinned
/// context and hand-over trail rather than status buttons; the user's status
/// override is in the context menu, for tasks a stopped seat never closed.
private struct ChatTeamTaskChip: View {
    static let radius: CGFloat = 6
    static let statuses = ["pending", "in_progress", "blocked", "paused", "completed"]
    var task: ChatTeamTask
    @ObservedObject var model: ChatModel
    var members: [ChatTeamMember]
    var expanded = false
    @State private var showing = false

    static func label(_ status: String) -> String { status == "in_progress" ? "In progress" : status.capitalized }
    static func tone(_ status: String) -> Color? {
        switch status {
        case "blocked", "paused": return ChatSharedPatchText.removed
        case "completed": return ChatSharedPatchText.added
        default: return nil
        }
    }
    private var label: String { Self.label(task.status) }
    private var tone: Color? { Self.tone(task.status) }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Self.radius, style: .continuous) }

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 6) {
                ChatTeamTaskGlyph(status: task.status).foregroundStyle(tone ?? Semantic.secondaryInk)
                // The title gives way first, so the status never leaves the
                // chip, and takes the room left over: every chip spans its
                // card, so the statuses line up down the panel.
                Text(task.title).lineLimit(expanded ? nil : 1).truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: expanded)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(task.status == "completed" ? Semantic.secondaryInk : Semantic.ink)
                Rectangle().fill(Semantic.secondaryInk.opacity(0.3)).frame(width: 0.5, height: 11)
                Text(label).foregroundStyle(Semantic.secondaryInk).fixedSize().layoutPriority(1)
                if !task.pinList.isEmpty {
                    HStack(spacing: 2) {
                        Image(systemName: "pin").font(.system(size: 8.5))
                        Text("\(task.pinList.count)").monospacedDigit()
                    }.foregroundStyle(Semantic.secondaryInk.opacity(0.7)).fixedSize().layoutPriority(1)
                }
            }
            .font(.system(size: 10.5)).padding(.horizontal, 6).padding(.vertical, expanded ? 4 : 0)
            .frame(minHeight: 22, alignment: .leading)
            .background {
                shape.fill(Semantic.raisedSurface)
                if let tone { shape.fill(tone.opacity(0.10)) }
            }
            .overlay(shape.strokeBorder(tone?.opacity(0.55) ?? Semantic.secondaryInk.opacity(0.2), lineWidth: 0.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help("\(label)" + (task.setBy.map { " · set by \($0.name)" } ?? "") + " · drag to reassign")
        .accessibilityLabel("\(task.title), \(label)")
        .accessibilityHint("Shows pinned context. Drag onto another member to reassign.")
        .onDrag {
            let provider = NSItemProvider()
            guard let chat = model.stateChatID else { return provider }
            let payload = Data((chat + "\n" + task.id).utf8)
            provider.registerDataRepresentation(forTypeIdentifier: UTType.chatTeamTask.identifier, visibility: .ownProcess) { completion in
                completion(payload, nil)
                return nil
            }
            return provider
        }
        .contextMenu {
            Menu("Assign to") { assignItems }
            Menu("Override status") {
                ForEach(Self.statuses, id: \.self) { status in
                    Button(Self.label(status)) { send(["status": status]) }.disabled(status == task.status)
                }
            }
        }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ChatTeamTaskDetail(task: task, model: model, members: members, send: send, close: { showing = false })
        }
    }

    @ViewBuilder private var assignItems: some View {
        ForEach(members) { member in
            Button(member.name) { send(["owner": member.id]) }.disabled(member.id == task.owner)
        }
        Divider()
        Button("Unassigned") { send(["owner": ""]) }.disabled(task.owner.isEmpty)
    }

    /// One change, checked against the owner this chip was drawn with.
    private func send(_ change: [String: Any]) {
        var command: [String: Any] = ["command": "team_task_user", "task": task.id, "owner": task.owner, "expectedOwner": task.owner]
        command.merge(change) { $1 }
        model.inspectorCommand(command)
    }
}

/// The state glyph. In progress turns slowly unless Reduce Motion is on.
private struct ChatTeamTaskGlyph: View {
    var status: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatAnimationsActive) private var animationsActive
    @State private var turning = false
    var body: some View {
        Image(systemName: Self.symbol(status)).font(.system(size: 10))
            .rotationEffect(.degrees(turning ? 360 : 0))
            .animation(turning ? .linear(duration: 2.4).repeatForever(autoreverses: false) : nil, value: turning)
            .onChange(of: status == "in_progress" && !reduceMotion && animationsActive, initial: true) { _, animate in
                turning = animate
            }
            .accessibilityHidden(true)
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
}

/// The chip's popover: who set the status and when, the context pinned to
/// the task, and the seats it has passed through.
private struct ChatTeamTaskDetail: View {
    var task: ChatTeamTask
    @ObservedObject var model: ChatModel
    var members: [ChatTeamMember]
    var send: ([String: Any]) -> Void
    var close: () -> Void

    private var board: ChatBlackboardSnapshot? { model.blackboard.state(model.stateChatID).snapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(task.title).font(.headline).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(ChatTeamTaskChip.tone(task.status) ?? Semantic.secondaryInk).frame(width: 6, height: 6)
                    Text(meta)
                }.font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
            }
            // What the user wrote on the Tasks board: the description, then
            // the screenshots, files and links that went with it.
            if let detail = task.detail, !detail.isEmpty {
                ScrollView {
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(Semantic.ink).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 160)
            }
            if !task.referenceList.isEmpty {
                heading("References")
                ForEach(task.referenceList) { reference in referenceRow(reference) }
            }
            HStack {
                heading("Pinned context")
                Spacer()
                pinMenu
            }
            if task.pinList.isEmpty {
                Text("Nothing pinned. Members pin to-dos, Blackboard posts, files and transcript entries here as they work.")
                    .font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(task.pinList) { pin in pinRow(pin) }
            if !task.handovers.isEmpty {
                heading("Handed over")
                ForEach(Array(task.handovers.enumerated().reversed()), id: \.offset) { _, step in handoverRow(step) }
            }
            Divider()
            HStack {
                Text("Drag the chip to reassign").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
                Spacer()
                Menu("Assign to") {
                    ForEach(members) { member in
                        Button(member.name) { send(["owner": member.id]); close() }.disabled(member.id == task.owner)
                    }
                    Divider()
                    Button("Unassigned") { send(["owner": ""]); close() }.disabled(task.owner.isEmpty)
                }.controlSize(.small).fixedSize()
            }
        }.padding(14).frame(width: 300, alignment: .leading)
    }

    /// A reference opens where it lives: a link in the browser, a file or
    /// screenshot in its app.
    private func referenceRow(_ reference: ChatTeamTask.Reference) -> some View {
        let link = reference.url.flatMap(URL.init(string:)).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
        let file = reference.path.map { URL(fileURLWithPath: $0) }
        let target = link ?? file
        return Button { if let target { NSWorkspace.shared.open(target) } } label: {
            HStack(spacing: 8) {
                Image(systemName: reference.kind == "link" ? "link" : reference.kind == "image" ? "photo" : "doc")
                    .font(.system(size: 11)).frame(width: 14).foregroundStyle(Semantic.secondaryInk)
                Text(reference.name).font(.system(size: 11.5)).foregroundStyle(Semantic.ink).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if target != nil { Text("↗").font(.system(size: 10)).foregroundStyle(Semantic.secondaryInk) }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(target == nil)
        .help(reference.url ?? reference.path ?? reference.name)
        .accessibilityLabel((reference.kind == "link" ? "Link: " : "File: ") + reference.name)
    }

    private var meta: String {
        var parts = [ChatTeamTaskChip.label(task.status)]
        // A task the Tasks board gave the Team says so, and whether it is posted yet.
        if let delivery = task.delivery { parts.append(delivery.state == "held" ? "from Tasks, waiting" : "from Tasks") }
        if let by = task.setBy { parts.append("set by " + by.name) }
        if let ago = Self.ago(task.updated) { parts.append(ago) }
        return parts.joined(separator: " · ")
    }

    static func ago(_ stamp: String?) -> String? {
        guard let stamp, let date = ChatBlackboardSnapshot.date(stamp) else { return nil }
        let formatter = RelativeDateTimeFormatter(); formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func heading(_ text: String) -> some View {
        Text(text.uppercased()).font(.system(size: 9.5, weight: .semibold)).kerning(0.5).foregroundStyle(Semantic.secondaryInk)
    }

    private static func icon(_ kind: String) -> String {
        switch kind {
        case "todo": return "checklist"
        case "post": return "pin"
        case "file": return "paperclip"
        default: return "text.bubble"
        }
    }
    private static func source(_ kind: String) -> String {
        switch kind {
        case "todo": return "To-do"
        case "post": return "Blackboard post"
        case "file": return "Blackboard file"
        default: return "Transcript"
        }
    }

    /// Where a pin leads: its transcript entry, a post's quoted entry, or a
    /// file. A to-do, or a target that has since gone, only shows its label.
    private func destination(_ pin: ChatTeamTask.Pin) -> (() -> Void)? {
        switch pin.kind {
        case "entry": return { model.jump(to: pin.ref); close() }
        case "post":
            guard let entry = board?.posts.first(where: { $0.id == pin.ref })?.quote?.entryID else { return nil }
            return { model.jump(to: entry); close() }
        case "file":
            guard let file = board?.attachments.first(where: { $0.id == pin.ref }) else { return nil }
            if let link = file.url, let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                return { NSWorkspace.shared.open(url) }
            }
            guard let path = file.path else { return nil }
            return { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        default: return nil
        }
    }

    private func pinRow(_ pin: ChatTeamTask.Pin) -> some View {
        let open = destination(pin)
        return HStack(alignment: .top, spacing: 8) {
            Button { open?() } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: Self.icon(pin.kind)).font(.system(size: 11)).frame(width: 14).foregroundStyle(Semantic.secondaryInk)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(pin.label).font(.system(size: 11.5)).foregroundStyle(Semantic.ink).lineLimit(3)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        Text(pin.by.name + " · " + Self.source(pin.kind) + (open == nil ? "" : " ↗"))
                            .font(.system(size: 10)).foregroundStyle(Semantic.secondaryInk)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(open == nil)
            Button { send(["unpin": pin.id]) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
            }.buttonStyle(.plain).help("Unpin").accessibilityLabel("Unpin \(pin.label)")
        }
    }

    private func handoverRow(_ step: ChatTeamTask.Handover) -> some View {
        Button { if let entry = step.entry { model.jump(to: entry); close() } } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 11)).frame(width: 14).foregroundStyle(Semantic.secondaryInk)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Held by \(step.name)").font(.system(size: 11.5)).foregroundStyle(Semantic.ink)
                    Text([step.entry == nil ? nil : "Open their last entry ↗", "moved by \(step.by.name)", Self.ago(step.at)]
                            .compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 10)).foregroundStyle(Semantic.secondaryInk)
                }
                Spacer(minLength: 0)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(step.entry == nil)
    }

    /// Context the user can pin: Blackboard posts and added files, and every
    /// lane's to-dos. Members also pin transcript entries by ID.
    private var pinMenu: some View {
        let pinned = Set(task.pinList.map { $0.kind + "\u{0}" + $0.ref })
        let posts = (board?.posts ?? []).filter { !pinned.contains("post\u{0}" + $0.id) }
        let files = (board?.attachments ?? []).filter { $0.removable && !pinned.contains("file\u{0}" + $0.id) }
        let lanes = (model.todos?.all ?? []).map { lane in
            (lane, lane.items.filter { !pinned.contains("todo\u{0}" + lane.id + ":" + $0.id) })
        }.filter { !$0.1.isEmpty }
        return Menu {
            if !posts.isEmpty {
                Section("Blackboard posts") {
                    ForEach(posts) { post in Button(post.key) { send(["pin": ["kind": "post", "ref": post.id]]) } }
                }
            }
            if !files.isEmpty {
                Section("Blackboard files") {
                    ForEach(files) { file in Button(file.name) { send(["pin": ["kind": "file", "ref": file.id]]) } }
                }
            }
            ForEach(lanes, id: \.0.id) { lane, items in
                Section("To-dos · " + (lane.name.isEmpty ? "Shared" : lane.name)) {
                    ForEach(items, id: \.id) { item in
                        Button(item.content) { send(["pin": ["kind": "todo", "ref": lane.id + ":" + item.id]]) }
                    }
                }
            }
        } label: {
            Label("Pin", systemImage: "plus").font(.system(size: 10.5))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(posts.isEmpty && files.isEmpty && lanes.isEmpty)
        .help("Pin a Blackboard post, file or to-do to this task")
    }
}
