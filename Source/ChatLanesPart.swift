import SwiftUI

// The Lanes part of the window: Code's chats without their transcripts.
//
// It keeps the New Thread room for the whole life of a thread. The composer
// stays in the middle, where the first prompt was written; above it stands
// what needs the user, one card at a time; below it a lane for each agent
// says what it has in hand. It is the same chat, draft, Team and task board
// as Code and Tasks show, so any of the three can be left for another
// mid-run, and everything the lanes leave out is one click away in Code.
// Side by side, the panes are Code's own: ChatWorkspaceContent draws both.

private typealias Semantic = HubTheme.Semantic

struct ChatLanesPart: View {
    @ObservedObject var model: ChatModel
    @StateObject private var workspace: ChatWorkspaceController
    @StateObject private var browser: ChatBrowserStore
    @AppStorage(HubSidebarMetrics.visibleKey) private var railPreferred = true
    @AppStorage(HubSidebarMetrics.widthKey) private var railWidth = Double(ChatPaneSizing.railDefault)
    @AppStorage(HubTheme.WindowStyle.defaultsKey) private var windowStyle = HubTheme.WindowStyle.Mode.glass
    @StateObject private var memories = ChatLanesMemories()
    @State private var search: UUID?
    @Environment(\.hubWindow) private var hubWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The window's panes, which Code draws too; its own when drawn alone.
    init(model: ChatModel, workspace: ChatWorkspaceController? = nil, browser: ChatBrowserStore? = nil) {
        self.model = model
        _workspace = StateObject(wrappedValue: workspace ?? ChatWorkspaceController())
        _browser = StateObject(wrappedValue: browser ?? ChatBrowserStore())
    }

    var body: some View {
        // The chat's own model, as its pane uses: streamed text reaches that
        // one alone.
        let chat = model.selectedID.map { model.paneModel(for: $0) } ?? model
        VStack(spacing: 0) {
            HubTitleRow {
                if let hubWindow { HubQuickControls(model: hubWindow.hub, attention: hubWindow.attention) }
            }
            ChatConnectionNotice(model: model)
            GeometryReader { proxy in
                let panes = ChatPaneSizing.layout(window: proxy.size.width, railPreferred: railPreferred, inspectorVisible: false,
                                                  rail: railWidth, inspector: 0)
                HStack(spacing: 0) {
                    if panes.rail > 0 {
                        HubSidebar(tabs: hubWindow?.tabs) { ChatWorkspaceRail(model: model, lanes: true) }
                            .hubGlassPane(.sidebar).frame(width: panes.rail)
                        ChatPaneDivider(label: "Sidebar width", width: panes.rail, direction: 1,
                            resize: { railWidth = Double(ChatPaneSizing.clamp($0, 150, 360)) },
                            reset: { railWidth = Double(ChatPaneSizing.railDefault) })
                    }
                    VStack(spacing: 0) {
                        if panes.rail == 0, let hubWindow { HubModeSwitchBand(tabs: hubWindow.tabs) }
                        ChatWorkspaceContent(model: model, workspace: workspace, browser: browser, railVisible: panes.rail > 0,
                                             railAvailable: panes.railAvailable, toggleRail: { railPreferred.toggle() }, lanes: true) {
                            ChatLanesHeader(model: chat, railVisible: panes.rail > 0, railAvailable: panes.railAvailable,
                                            toggleRail: { railPreferred.toggle() }, openInCode: { openInCode(nil) })
                            Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width)
                        } pane: { pane in
                            ChatLanesPane(model: pane, memory: memories[pane.stateChatID], openInCode: { openInCode(pane.stateChatID) })
                                .id(pane.stateChatID)
                        }
                        .environment(\.chatPaneTitled, workspace.layout.panes.count > 1 || workspace.focusedOnly)
                    }
                }
                .environment(\.chatPaneOpener, workspace.paneOpener(model: model))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: railPreferred)
            }
            // A launch or gateway notice from the title row shows here too.
            .overlay(alignment: .top) { if let hubWindow { HubNoticeOverlay(model: hubWindow.hub) } }
        }
        .frame(minWidth: 720, minHeight: 500)
        .environment(\.chatSearchRequest, search)
        .onAppear { if !model.chats.isEmpty { workspace.reconcile(model) } }
        .background {
            Button("Search all threads") { railPreferred = true; search = UUID() }
                .keyboardShortcut("f", modifiers: [.command, .shift]).frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            Button("Home") { model.goHome() }
                .keyboardShortcut("h", modifiers: [.command, .shift]).frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
        .environment(\.hubSurfaceStyle, windowStyle)
        .modifier(ChatReadingStyle())
        .chatHues()
        .chatSeasonal()
        .background {
            if windowStyle == .glass { VibrancyBackground().overlay(Semantic.glassScrim).ignoresSafeArea() }
            else { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
        }
        .ignoresSafeArea()
        .modifier(ChatFileDrop(model: chat))
    }

    /// Code has the same panes, so the chat asked about is in front there.
    private func openInCode(_ chat: String?) {
        if let pane = chat.flatMap(workspace.layout.pane(showing:)) { workspace.focus(pane, model: model) }
        hubWindow?.tabs.select(.code)
    }
}

// MARK: - Header

/// The thread's name and where it works, as Code's header, with the way to
/// its transcript at the end. One line for all of the panes: side by side,
/// each has its thread's name over it.
private struct ChatLanesHeader: View {
    @ObservedObject var model: ChatModel
    var railVisible: Bool
    var railAvailable: Bool
    var toggleRail: () -> Void
    var openInCode: () -> Void
    @State private var showingChats = false
    @Environment(\.chatSearchRequest) private var search
    @Environment(\.chatPaneTitled) private var paneTitled

    var body: some View {
        // Home covers this line with one of its own, and its keys with it.
        let keys = !model.rootModel.atHome
        HStack(spacing: HubTheme.Spacing.sm) {
            icon("sidebar.left", railVisible ? "Hide the sidebar" : "Show the sidebar", "Sidebar (⌃⌘S)") {
                if railAvailable { toggleRail() } else { showingChats.toggle() }
            }
            .keyboardShortcut(keys ? KeyboardShortcut("s", modifiers: [.command, .control]) : nil)
            .popover(isPresented: $showingChats, arrowEdge: .bottom) {
                ChatWorkspaceRail(model: model.rootModel, lanes: true).frame(width: 260, height: 420)
            }
            if !railVisible { icon("square.and.pencil", "New thread", "New thread (⌘N)") { model.newChat() }.disabled(!model.connected) }
            if !paneTitled, let chat = model.selected {
                let title = chat.title.trimmingCharacters(in: .whitespacesAndNewlines)
                Text(title.isEmpty ? "New thread" : title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Semantic.ink)
                    .lineLimit(1).truncationMode(.tail).help(title).accessibilityAddTraits(.isHeader)
                Text(place(chat)).font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk).lineLimit(1).fixedSize().help(chat.workspace)
            }
            Spacer(minLength: 4)
            if !model.connected, model.connectionError.isEmpty {
                ProgressView().controlSize(.mini)
                Text("Connecting").font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
            }
            ChatZoomControl()
            if model.selectedID != nil {
                Button(action: openInCode) {
                    HStack(spacing: 4) {
                        Text("Open in Code")
                        Image(systemName: "arrow.up.right").font(.system(size: 8.5, weight: .semibold))
                    }
                    .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).padding(.horizontal, 7).frame(height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).modifier(ChatHoverFill()).help("The whole transcript, in Code (⌘1)")
            }
        }
        .padding(.horizontal, HubTheme.Spacing.md).padding(.vertical, 7)
        .background {
            Button("New thread") { model.newChat() }.keyboardShortcut(keys ? KeyboardShortcut("n", modifiers: .command) : nil).disabled(!model.connected)
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
        .onChange(of: model.selectedID) { _, _ in showingChats = false }
        .onChange(of: model.rootModel.atHome) { _, _ in showingChats = false }
        .onChange(of: search) { _, request in if request != nil, !railAvailable, keys { showingChats = true } }
    }

    private func icon(_ name: String, _ label: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 13)).foregroundStyle(Semantic.secondaryInk).frame(width: 24, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).help(help)
    }

    private func place(_ chat: ChatSummary) -> String {
        if let project = model.project(chat.projectID) { return project.name }
        return chat.workspace == "providerhub:no-folder" ? "No Folder" : ChatTasksTeam.folderName(chat.workspace)
    }
}

// MARK: - The room

/// The New Thread room's three places: what needs the user, the composer in
/// the middle of the pane, the lanes. ChatLanes.room decides the heights.
struct ChatLanesLayout: Layout {
    /// The composer is at the foot, and the lanes over everything.
    var docked = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 720, height: proposal.height ?? 640)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let row = ProposedViewSize(width: bounds.width, height: nil)
        let composer = subviews[1].sizeThatFits(row).height
        let place = ChatLanes.room(height: bounds.height, above: subviews[0].sizeThatFits(row).height, composer: composer, docked: docked)
        // Against the composer, so what cannot shrink to its room loses its top.
        subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.minY + place.composer), anchor: .bottom,
                          proposal: ProposedViewSize(width: bounds.width, height: place.above))
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.minY + place.composer), anchor: .top, proposal: row)
        subviews[2].place(at: CGPoint(x: bounds.midX, y: bounds.minY + place.lanes), anchor: .top,
                          proposal: ProposedViewSize(width: bounds.width, height: place.below))
    }
}

struct ChatLanesPane: View {
    @ObservedObject var model: ChatModel
    @ObservedObject var memory: ChatLanesMemory
    var openInCode: () -> Void
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.chatPaneTitled) private var paneTitled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let lanes = ChatLanes.build(model.laneSource)
            let column = textStyle.scaled(760), width = min(proxy.size.width - 2 * ChatLanes.margin, column)
            let fresh = model.arrived && model.isNewThread, short = proxy.size.height < ChatLanes.short
            let docked = short && model.selectedID != nil && !fresh
            ChatLanesLayout(docked: docked) {
                above(lanes, width: width, docked: docked)
                ChatLanesComposer(model: model, addTask: model.team?.enabled == true ? addTask : nil,
                                  footer: proxy.size.height >= ChatLanes.shortest, inspect: review)
                    .frame(maxWidth: column).padding(.horizontal, ChatLanes.margin).frame(maxWidth: .infinity)
                    // As Code pads its own, so a new thread's composer is in
                    // the same place in both.
                    .padding(.bottom, 12)
                // They fade from one side of the composer to the other, not through it.
                below(lanes, pane: proxy.size.width, column: column, docked: docked).id(docked).transition(.opacity)
            }
            // The first prompt settles a short pane's composer at its foot, as
            // it does in Code. A change of size only lays it out again: a pane
            // has had more than one by the time it is first seen.
            .animation(short && !fresh && !reduceMotion ? .spring(response: 0.5, dampingFraction: 0.86) : nil, value: fresh)
        }
        .background {
            ChatSkyBackdrop().opacity(model.isNewThread ? 1 : 0.55)
            ChatSeasonalBackdrop()
        }
        .overlay(alignment: .topTrailing) { ChatSeasonalHidePill(visible: !paneTitled || model.hasPaneFocus) }
        .hubGlassPane(.transcript)
        .modifier(ChatAnimationVisibility())
    }

    // MARK: Above: what needs the user

    @ViewBuilder private func above(_ lanes: [ChatLane], width: CGFloat, docked: Bool) -> some View {
        if model.selectedID == nil, model.startingChat {
            ChatStartingNote()
        } else if model.selectedID == nil {
            ChatWelcome(model: model, open: { model.select($0) }, newChat: { model.newChat() })
        } else if !model.connectionError.isEmpty {
            // The roster went with the worker, so nothing about it is known.
            headline("Chat is disconnected.", "The lanes come back with the connection.")
        } else if !model.connected || !model.arrived {
            // Moments, as the window or the chat opens: the composer says so.
            Color.clear.frame(height: 0)
        } else if model.isNewThread {
            ChatNewThreadWelcome(model: model, roster: model.team?.enabled != true)
        } else {
            let needs = ChatLanes.needs(lanes: lanes, questions: model.pendingQuestions(), approval: model.approval, tasks: model.teamTasks,
                                        entries: model.entries, busy: model.busy, stopped: model.runStopped, dismissed: memory.dismissed)
            if needs.isEmpty {
                // Its room is the lanes', which say as much, once there is little of it.
                if docked { Color.clear.frame(height: 0) } else { headline("Nothing needs you.", ChatLanes.summary(lanes)) }
            } else {
                ChatLanesNeeds(model: model, needs: needs, lanes: lanes, width: width, memory: memory, actions: ChatLaneNeedActions(
                    answer: { model.answerQuestion($0.record, answers: $1, dismiss: $2) },
                    decide: { model.decideApproval(allow: $1, target: $0) },
                    reply: mention, resume: canResume ? resume : nil, give: give, openInCode: openInCode, review: review))
            }
        }
    }

    private func headline(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.system(size: 20, weight: .medium)).foregroundStyle(Semantic.ink)
            Text(detail).font(.system(size: 12)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
        }
        .padding(.bottom, 20).accessibilityElement(children: .combine)
    }

    /// Whether the Host would start a stopped lane again now: beside the
    /// others while they run, or the whole Team where it left off.
    private var canResume: Bool {
        guard model.connected else { return false }
        if model.team?.enabled == true { return model.busy ? model.canControlTeamMember : model.canConfigureTeam && model.team?.canResume == true }
        return !model.busy && !model.branchBusy
    }
    private func resume(_ lane: ChatLane) {
        guard let member = lane.memberID else { model.retry(); return }
        if model.busy { model.controlTeamMember(member, start: true) } else { model.resumeTeam(member: member) }
    }

    // MARK: Below: the lanes

    @ViewBuilder private func below(_ lanes: [ChatLane], pane: CGFloat, column: CGFloat, docked: Bool) -> some View {
        if model.selectedID == nil || !model.connected || !model.arrived { Color.clear } else { GeometryReader { slot in
            let grid = ChatLanes.grid(lanes, pane: pane, column: column, zoom: textStyle.scaled(1))
            let open = model.teamTasks.filter { $0.status != "completed" }
            let collapsed = ChatLanes.collapsed(lanes, folded: memory.folded, docked: docked), folding = lanes.filter { ChatLanes.folds($0, in: grid) }
            let allCollapsed = folding.allSatisfy { collapsed.contains($0.id) }
            // In a short pane a card may leave them a line, or not even that.
            let line = slot.size.height >= textStyle.scaled(30), rows = slot.size.height >= textStyle.scaled(78)
            VStack(spacing: 0) {
                if line, !model.isNewThread || !model.teamTasks.isEmpty {
                    ChatLanesRunHeader(model: model, prompt: model.entries.last { $0.kind == "user" }, progress: ChatTaskProgress(team: model.teamTasks),
                                       // A failure has its own Resume, above.
                                       start: canStart && !open.isEmpty && !lanes.contains { $0.state == .failed } ? start : nil,
                                       collapsed: allCollapsed, fold: folding.count > 1 ? { fold(lanes, !allCollapsed) } : nil)
                        .frame(width: grid.width).padding(.top, docked ? 8 : 2).padding(.bottom, 8)
                }
                if rows {
                    ChatLanesList(model: model, lanes: lanes, grid: grid, collapsed: collapsed, actions: ChatLaneActions(
                        mention: mention, stop: stop, open: open(_:), show: show, give: give,
                        fold: { lane, down in fold(lane.map { [$0] } ?? lanes, down) })).padding(.top, 2)
                }
                if rows, !model.teamTasksNotice.isEmpty {
                    Text(model.teamTasksNotice).font(.system(size: 11)).foregroundStyle(Semantic.accentOnSurface).lineLimit(2).textSelection(.enabled)
                        .frame(width: grid.width, alignment: .leading).padding(.vertical, 4)
                }
                // A window with room for one lane shows the lane.
                if slot.size.height > 180 {
                    ChatLanesShelf(model: model, tasks: open.filter(\.owner.isEmpty), lanes: lanes, give: assign) { update($0, status: "completed") }
                        .frame(width: grid.width).padding(.bottom, 6)
                }
            }
            .frame(width: slot.size.width, height: slot.size.height, alignment: .top)
        } }
    }

    // MARK: What the lanes and cards do

    /// Every lane is put away by name, at rest or not, so one that starts
    /// later starts as the row it was.
    private func fold(_ lanes: [ChatLane], _ down: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            for lane in lanes where lane.parent == nil { memory.folded[lane.id] = down }
        }
    }

    /// "@Name " at the head of the draft, and the keyboard with it.
    private func mention(_ lane: ChatLane) {
        let tag = "@" + lane.name
        if lane.memberID != nil, !model.draft.contains(tag) { model.draft = tag + " " + model.draft }
        DispatchQueue.main.async { ComposerTextView.focusShown(chat: model.stateChatID) }
    }
    private func stop(_ lane: ChatLane) {
        if let member = lane.memberID { model.controlTeamMember(member, start: false) } else { model.stop() }
    }
    private func open(_ lane: ChatLane) {
        if lane.parent != nil {
            model.inspectedAgentID = String(lane.id.dropFirst("helper:".count)); model.showInspector(.agents)
        } else if let row = lane.fold.last ?? lane.message { model.jump(to: row.id) }
        openInCode()
    }
    private func review() { model.showInspector(.changes); openInCode() }
    private func show(_ lane: ChatLane) {
        let needs = ChatLanes.needs(lanes: [lane], questions: model.pendingQuestions().filter { $0.memberID == lane.memberID },
                                    approval: model.approval?.memberID == lane.memberID ? model.approval : nil, tasks: [], entries: model.entries,
                                    busy: true, dismissed: [])
        if let need = needs.first { memory.dismissed.remove(need.id); memory.opened = need.id }
    }

    private func give(_ task: String, _ lane: ChatLane) {
        guard let row = model.teamTasks.first(where: { $0.id == task }), let member = lane.memberID else { return }
        assign(row, member)
    }
    private func assign(_ task: ChatTeamTask, _ owner: String) {
        guard task.owner != owner else { return }
        model.inspectorCommand(["command": "team_task_user", "task": task.id, "owner": owner, "expectedOwner": task.owner])
    }
    private func update(_ task: ChatTeamTask, status: String) {
        model.inspectorCommand(["command": "team_task_user", "task": task.id, "owner": task.owner, "expectedOwner": task.owner, "status": status])
    }
    private func addTask() {
        guard let task = ChatLaneDraft(model.draft, members: model.mentionTargets) else { return }
        model.addTeamTask(title: task.title, detail: task.detail, owner: task.owner)
    }

    /// An idle Team with open tasks needs a word to begin. One on the Tasks
    /// board does not: the board posts its tasks for the user.
    private var canStart: Bool {
        model.team?.enabled == true && !model.busy && model.connected && !model.isOnBoard(model.stateChatID)
            && model.draft.isEmpty && model.attachments.isEmpty
    }
    private func start() {
        model.draft = "Work through the open tasks on the Team’s task list."
        model.send()
    }
}
