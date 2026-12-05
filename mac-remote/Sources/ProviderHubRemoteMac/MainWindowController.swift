import AppKit
import ProviderHubRemoteCore

/// The split between the panes. Its dividers are one hairline.
private final class PaneSplitView: NSSplitView {
    override var dividerThickness: CGFloat { 1 }
    override var dividerColor: NSColor { Theme.Pane.hairline }
    override var isOpaque: Bool { !Glass.isOn }
    override func drawDivider(in rect: NSRect) { rect.paint(Theme.Pane.hairline) }
}

/// The window's content, under a title bar it shares: the panes, or the
/// pairing view. The traffic lights sit over the rail, or over the header's
/// leading end while the rail is hidden.
private final class RootView: FillView {
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        for view in subviews { view.frame = bounds }
    }
}

/// The window's Tasks part: the Inbox rail where the chats rail sits, a
/// hairline, then the board.
final class TasksPane: FillView {
    let rail = TasksRail()
    let board = TasksBoardView()
    private let divider = FillView(Theme.Pane.hairline)
    var railWidth: CGFloat = 252 { didSet { if railWidth != oldValue { resizeSubviews(withOldSize: bounds.size) } } }
    var railHidden = false { didSet { if railHidden != oldValue { resizeSubviews(withOldSize: bounds.size) } } }

    init() {
        super.init(Theme.pane)
        [rail, divider, board].forEach(addSubview)
    }
    required init?(coder: NSCoder) { nil }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        let side = railHidden ? 0 : railWidth
        rail.isHidden = railHidden
        divider.isHidden = railHidden
        rail.frame = NSRect(x: 0, y: 0, width: side, height: bounds.height)
        divider.frame = NSRect(x: side, y: 0, width: railHidden ? 0 : 1, height: bounds.height)
        let left = railHidden ? 0 : side + 1
        board.frame = NSRect(x: left, y: 0, width: max(0, bounds.width - left), height: bounds.height)
    }
}

/// The one window: the Mac's chats, the selected chat and its inspector. It
/// owns no state of its own beyond where the panes sit; everything shown is
/// read from the model, at most once every 80 milliseconds.
final class MainWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate, NSMenuItemValidation {
    let model: RemoteModel
    private let preferences: UserDefaults
    private let root = RootView(Theme.pane)
    private let split = PaneSplitView()
    private let sidebar = SidebarView()
    private let center = CenterView()
    private let chatSplit = PaneSplitView()
    private final class AdditionalPane {
        let model: RemoteModel
        let center = CenterView()
        let roster: RosterPopover
        let schedule: SchedulePopover
        init(model: RemoteModel, preferences: UserDefaults) {
            self.model = model
            roster = RosterPopover(model: model, presets: preferences)
            schedule = SchedulePopover(model: model)
        }
    }
    private var additionalPane: AdditionalPane?
    private var focusedPane: AdditionalPane? {
        guard let pane = additionalPane, let view = window?.firstResponder as? NSView,
              view.isDescendant(of: pane.center) else { return nil }
        return pane
    }
    private var focusedChatModel: RemoteModel { focusedPane?.model ?? model }
    private let inspector = InspectorView()
    private let pairing = PairingView()
    /// Tasks (⌘2): the Inbox and the board, in place of the chats.
    let tasks = TasksPane()
    private(set) var tasksMode = false
    private(set) var taskSheet: TaskSheet?
    private(set) var teamSheet: TeamSheet?
    private(set) lazy var teamTask = TeamTaskPopover(model: model)
    private var connectionSheet: (window: NSWindow, view: PairingView)?
    private var newChatSheet: NewChatSheet?
    private lazy var refresher = Coalescer { [weak self] in self?.refresh() }
    /// The composer chip's roster picker and the clock's schedule panel.
    private(set) lazy var roster = RosterPopover(model: model, presets: preferences)
    private(set) lazy var schedule = SchedulePopover(model: model)
    /// A refusal from the Mac that came back after the panel asking had gone,
    /// and the chat it is about.
    private var localNotice = ""
    private var localNoticeChat: String?

    private var zoom: CGFloat
    private var sidebarWidth: CGFloat
    private var inspectorWidth: CGFloat
    private var sidebarHidden: Bool
    private var inspectorHidden: Bool
    /// The window is too narrow for three panes, so the inspector stands aside.
    private var squeezed = false
    private var arranging = false

    private static let sidebarRange: ClosedRange<CGFloat> = 220...320, inspectorRange: ClosedRange<CGFloat> = 300...380
    private static let centerMinimum: CGFloat = 300
    private static let zooms: [CGFloat] = [0.85, 1, 1.15, 1.3, 1.5, 1.75, 2]

    /// `fixed` is a window that keeps no frame or pane sizes between runs: a snapshot's.
    init(model: RemoteModel, preferences: UserDefaults = .standard, size: NSSize = NSSize(width: 1120, height: 720), fixed: Bool = false) {
        self.model = model
        self.preferences = preferences
        let saved = fixed ? nil : preferences
        zoom = Self.zooms.contains(CGFloat(saved?.double(forKey: "remote-zoom") ?? 0)) ? CGFloat(saved?.double(forKey: "remote-zoom") ?? 1) : 1
        sidebarWidth = CGFloat(saved?.double(forKey: "remote-sidebar-width") ?? 0)
        inspectorWidth = CGFloat(saved?.double(forKey: "remote-inspector-width") ?? 0)
        if sidebarWidth == 0 { sidebarWidth = 252 }
        if inspectorWidth == 0 { inspectorWidth = 320 }
        sidebarHidden = saved?.bool(forKey: "remote-sidebar-hidden") ?? false
        inspectorHidden = saved?.bool(forKey: "remote-inspector-hidden") ?? false

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        super.init(window: window)
        window.title = "Provider Hub Remote"
        window.minSize = NSSize(width: 760, height: 520)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // The panes run under the title bar, as the Mac's do: the rail and
        // the header carry the traffic lights' row, glass or opaque alike.
        window.backgroundColor = Theme.surface
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.delegate = self
        window.setFrame(NSRect(origin: .zero, size: size), display: false)
        window.center()
        if !fixed { window.setFrameAutosaveName("ProviderHubRemoteMain") }

        window.contentView = root
        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        split.addSubview(sidebar)
        chatSplit.dividerStyle = .thin
        chatSplit.addArrangedSubview(center)
        split.addSubview(chatSplit)
        split.addSubview(inspector)
        root.addSubview(split)
        root.addSubview(tasks)
        tasks.isHidden = true
        root.addSubview(pairing)
        root.resizeSubviews(withOldSize: root.bounds.size)

        wire()
        center.zoom = zoom
        model.onChange = { [weak self] in self?.refresher.signal() }
        NotificationCenter.default.addObserver(self, selector: #selector(glassChanged(_:)), name: Glass.changed, object: nil)
        arrange()
        refresh()
    }
    required init?(coder: NSCoder) { nil }

    /// Glass turned on or off: every surface, here and in a popover or sheet, draws again.
    @objc private func glassChanged(_ note: Notification) {
        for window in NSApp.windows { if let frame = window.contentView?.superview ?? window.contentView { Glass.redraw(frame) } }
        if let frame = window?.contentView?.superview { Glass.redraw(frame) }
        refresher.signal()
    }

    // MARK: Wiring

    var computerName: String?
    weak var localComputerWindow: NSWindow?
    var onRemoteClose: (() -> Void)?
    func windowWillClose(_ notification: Notification) { onRemoteClose?() }
    @objc func chooseComputer(_ sender: Any?) { SavedComputerWindows.manage(localWindow: localComputerWindow) }

    private var scheduleToOpen: String?

    private func wire() {
        sidebar.onSelect = { [weak self] in self?.model.select($0) }
        sidebar.onSchedule = { [weak self] chat in
            guard let self else { return }
            if !self.model.scheduleAvailable || !self.model.isConnected { self.model.select(chat); return }
            self.scheduleToOpen = chat
            if self.model.selectedChatID != chat { self.model.select(chat) }
            self.refresher.signal()
        }
        sidebar.onConnection = { [weak self] in self?.showConnection(nil) }
        sidebar.onNewChat = { [weak self] in self?.openNewChat(in: $0) }

        let header = center.header
        header.onToggleSidebar = { [weak self] in self?.toggleSidebar(nil) }
        header.onNewChat = { [weak self] in self?.newChat(nil) }
        header.onToggleInspector = { [weak self] in self?.toggleInspector(nil) }
        center.workspaceFooter.onComputer = { [weak self] in self?.chooseComputer(nil) }
        center.workspaceFooter.onWorkspace = { [weak self] in self?.chooseHostWorkspace() }
        center.workspaceFooter.onShowChanges = { [weak self] in self?.show(.changes) }
        header.onActualSize = { [weak self] in self?.actualSize(nil) }

        pairing.onConnect = { [weak self] in self?.model.connect(text: $0) }
        pairing.onRetry = { [weak self] in self?.model.wake() }
        pairing.onForget = { [weak self] in self?.forgetMac(nil) }

        center.transcript.onThumbnail = { [weak self] file, chat, completion in
            self?.model.performControl("remote_attachment_thumbnail", ["attachment": .string(file.id)], chat: chat) { result in
                let data = (try? result.get()).flatMap { Data(base64Encoded: $0["data"].text) }
                completion(data.flatMap { $0.count <= 100_000 ? $0 : nil })
            }
        }
        center.transcript.onImage = { [weak self] file, chat in self?.model.openTranscriptImage(file, chat: chat) }
        center.transcript.onLoadOlder = { [weak self] in self?.model.loadOlder() }
        center.transcript.onEscape = { [weak self] in _ = self?.escape() }
        center.approval.onDecide = { [weak self] in self?.model.decide($0) }
        inspector.onStopTeam = { [weak self] in self?.model.stop() }
        center.notice.onClose = { [weak self] in
            self?.localNotice = ""
            self?.model.clearNotices()
        }
        center.activity.onJump = { [weak self] in self?.center.transcript.reveal(entry: $0) }
        center.scheduled.onOpen = { [weak self] in
            guard let self else { return }
            self.schedule.show(from: self.center.scheduled)
        }
        center.scheduled.onCancel = { [weak self] item in
            self?.model.scheduledAction("schedule_cancel", item) { refusal in if let refusal { self?.say(refusal) } }
        }
        schedule.onNotice = { [weak self] in self?.say($0) }
        center.onAnswer = { [weak self] question, answers, dismiss in
            guard let self, self.model.isConnected else { return }
            self.model.answer(question, answers: answers, dismiss: dismiss)
            self.center.drafts.clear(question.id)
        }
        center.onImage = { [weak self] name, data in self?.model.addAttachment(name: name, data: data) }
        center.onFiles = { [weak self] in self?.model.addAttachments($0) }

        let composer = center.composer
        composer.onDraft = { [weak self] in
            self?.model.setDraft($0)
            self?.refresher.signal()
        }
        composer.onSend = { [weak self] in
            self?.model.sendDraft()
            self?.center.transcript.scrollToEnd()
        }
        composer.onStop = { [weak self] in self?.model.stop() }
        composer.onAttach = { [weak self] in
            guard let self else { return }
            self.attachFiles(to: self.model)
        }
        composer.onFiles = { [weak self] in self?.model.addAttachments($0) }
        composer.onData = { [weak self] name, data in self?.model.addAttachment(name: name, data: data) }
        composer.onRemoveFile = { [weak self] in self?.model.removeAttachment($0) }
        composer.onEscape = { [weak self] in self?.escape() ?? false }
        composer.approvalMenu = { [weak self] in self?.approvalMenu() }
        composer.onRoster = { [weak self] in self?.roster.show(from: $0) }
        composer.onSchedule = { [weak self] in self?.schedule.show(from: $0) }

        inspector.onShow = { [weak self] in self?.ask(for: $0) }
        inspector.onControl = { [weak self] in self?.model.control($0, $1) }
        inspector.onEditTeam = { [weak self] in self?.roster.show(from: $0) }
        inspector.onAddTeamTask = { [weak self] in self?.teamTask.show(from: $0) }
        inspector.onMoveTeamTask = { [weak self] task, owner in
            self?.model.moveTeamTask(task, to: owner) { refusal in if let refusal { self?.say(refusal) } }
        }
        inspector.onTasksCommand = { [weak self] command in
            self?.model.tasks(command) { refusal in if let refusal { self?.say(refusal) } }
        }
        inspector.onTeamTaskStatus = { [weak self] task, status in
            self?.model.setTeamTaskStatus(task, status) { refusal in if let refusal { self?.say(refusal) } }
        }
        inspector.onPinTeamTask = { [weak self] task, pin in
            self?.model.pinToTeamTask(task, pin) { refusal in if let refusal { self?.say(refusal) } }
        }
        inspector.onEditHeldTask = { [weak self] task in
            guard let self, let chat = self.model.selectedChatID else { return }
            self.openTask(TaskSheet.draft(editingHeld: task, team: chat))
        }
        inspector.onBoardChange = { [weak self] on in self?.setOnBoard(on) }
        inspector.onViewInTasks = { [weak self] chat in
            guard let self, self.model.board?.contains(chat: chat) == true else { return }
            self.setTasksMode(true)
            self.tasks.board.expand(chat)
        }
        wireTasks()
    }

    /// The Tasks part: the switch, the Inbox, the board and its sheets.
    private func wireTasks() {
        sidebar.onMode = { [weak self] in self?.setTasksMode($0) }
        let rail = tasks.rail, board = tasks.board
        rail.onMode = { [weak self] in self?.setTasksMode($0) }
        rail.onNewTask = { [weak self] in self?.openTask(nil) }
        rail.onNewTeam = { [weak self] in self?.newTeam(nil) }
        rail.onArchive = { [weak self] in self?.openArchive() }
        rail.onOpen = { [weak self] in self?.openTask(TaskSheet.draft(editing: $0)) }
        rail.onDelete = { [weak self] task in self?.confirmDelete(task, team: nil) }
        rail.onConnection = { [weak self] in self?.showConnection(nil) }
        board.onToggleRail = { [weak self] in self?.toggleSidebar(nil) }
        board.onNewTask = { [weak self] team in
            var draft = TaskDraft()
            draft.team = team
            draft.workspace = team.flatMap { self?.model.board?.team($0)?.folders.first?.path }
            self?.openTask(draft)
        }
        board.onOpenInCode = { [weak self] chat in
            self?.model.select(chat)
            self?.setTasksMode(false)
        }
        board.onDecide = { [weak self] team, allow in
            self?.model.boardApprove(team, allow: allow) { refusal in if let refusal { self?.tell(refusal) } }
        }
        board.onLimit = { [weak self] in self?.boardAction(RemoteTasksCommand.boardLimit($0)) }
        board.onAssign = { [weak self] team, task, owner in
            guard owner != task.owner else { return }
            self?.boardAction(RemoteTasksCommand.assign(team: team.chat, task: task.id, owner: owner, expectedOwner: task.owner))
        }
        board.onTakeBack = { [weak self] team, task in self?.boardAction(RemoteTasksCommand.takeBack(task: task.id, team: team.chat)) }
        board.onDelete = { [weak self] team, task in self?.confirmDelete(task, team: team.chat) }
        board.onGive = { [weak self] task, team, owner in self?.boardAction(RemoteTasksCommand.give(task: task, team: team, owner: owner)) }
        board.onEdit = { [weak self] team, task in self?.openTask(TaskSheet.draft(editingHeld: task, team: team.chat)) }
        board.onSendNow = { [weak self] team in self?.boardAction(RemoteTasksCommand.sendNow(team: team.chat)) }
        board.onRemove = { [weak self] team in self?.boardAction(RemoteTasksCommand.boardRemove(team: team.chat)) }
    }

    /// The archive, read fresh from the Mac each time it opens.
    func openArchive() {
        guard model.isConnected, model.tasksAvailable else { return }
        let board = tasks.board
        board.showArchive([], loading: true)
        model.loadArchive { [weak self] result in
            switch result {
            case .success(let rows): if board.archive != nil { board.showArchive(rows) }
            case .failure(let error):
                board.showArchive(nil)
                self?.tell(error.message)
            }
        }
    }

    /// Show on Tasks Board, or Remove from Board, for the chat on screen.
    private func setOnBoard(_ on: Bool) {
        guard let chat = model.selectedChatID else { return }
        model.setOnBoard(on, chat: chat) { [weak self] refusal in if let refusal { self?.say(refusal) } }
    }

    /// Chat ▸ Show on Tasks Board / Remove from Tasks Board.
    @objc func toggleBoard(_ sender: Any?) {
        guard let on = model.selectedOnBoard else { return }
        setOnBoard(!on)
    }

    private func boardAction(_ command: RemoteCommand) {
        model.tasks(command) { [weak self] refusal in if let refusal { self?.tell(refusal) } }
    }

    /// A refusal from the board, said over the board as the Mac's alert says it.
    private func tell(_ refusal: String) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Provider Hub couldn’t do that"
        alert.informativeText = refusal
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    /// Deleting a task cannot be undone, so it is asked first.
    private func confirmDelete(_ task: RemoteTaskItem, team: String?) {
        guard let window, window.attachedSheet == nil, model.isConnected else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(task.title)”?"
        alert.informativeText = "The task and the files that came with it are deleted from your Mac. This can’t be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.boardAction(RemoteTasksCommand.delete(task: task.id, team: team))
        }
    }

    /// Code (false) or Tasks (true), from the switch or ⌘1 and ⌘2.
    func setTasksMode(_ on: Bool) {
        let next = on && model.tasksAvailable
        sidebar.modes.tasks = false
        tasks.rail.modes.tasks = true
        guard next != tasksMode else { return }
        tasksMode = next
        roster.close()
        schedule.close()
        teamTask.close()
        if next { model.refreshTasks() }
        refresh()
        if !next, !split.isHidden { center.composer.focus() }
    }

    /// The task sheet: a new task (perhaps for one Team), or an Inbox task to edit.
    func openTask(_ draft: TaskDraft?) {
        guard let window, window.attachedSheet == nil, model.isConnected, model.tasksAvailable else { return }
        let sheet = TaskSheet(model: model, draft: draft ?? TaskDraft())
        taskSheet = sheet
        window.beginSheet(sheet.window) { [weak self] _ in self?.taskSheet = nil }
    }

    /// Shows the Mac's refusal of something asked from a panel that has gone.
    private func say(_ refusal: String) {
        localNotice = refusal
        localNoticeChat = model.selectedChatID
        refresher.signal()
    }

    // MARK: Refresh

    /// Reads the model into every pane. Each pane compares what it is given
    /// with what it shows, so a refresh that changes nothing draws nothing.
    private func refresh() {
        guard let window else { return }
        if let pane = additionalPane, !model.ownsPane(pane.model) { closeChatPane(nil) }
        let state = PairingState(model)
        // The pairing view stays up until this pairing has reached its Mac
        // once. After that a wait is a reconnect and the chats stay on screen,
        // unless the Mac wants the code compared again.
        let pairs = !model.isPaired || model.awaitingApproval || !model.isConnected && !model.hasConnected
        if tasksMode, !model.tasksAvailable { tasksMode = false }
        let showsTasks = !pairs && tasksMode
        if pairing.isHidden == pairs || split.isHidden != (pairs || showsTasks) || tasks.isHidden == showsTasks {
            pairing.isHidden = !pairs
            split.isHidden = pairs || showsTasks
            tasks.isHidden = !showsTasks
            if !pairs, !showsTasks { center.composer.focus() }
        }
        if pairs { pairing.update(state) }
        if let sheet = connectionSheet {
            if model.isPaired { sheet.view.update(state) } else { window.endSheet(sheet.window) }
        }

        let chat = pairs ? nil : model.selectedChat
        // Hidden in the title bar, but the Window menu and Mission Control name it.
        window.title = showsTasks ? "Tasks" : chat?.title ?? "Provider Hub Remote"
        guard !pairs else {
            roster.close()
            schedule.close()
            teamTask.close()
            return
        }
        if localNoticeChat != model.selectedChatID { localNotice = "" }

        var connection = ConnectionSummary(tone: .offline, title: "Offline", detail: state.host)
        if model.isConnected { connection.tone = .connected; connection.title = "Connected" }
        else if model.connectionPhase == "Connecting" { connection.tone = .connecting; connection.title = "Connecting…" }
        sidebar.showModes(model.tasksAvailable)
        sidebar.update(chats: model.store.chats, selected: model.selectedChatID, models: model.models, connection: connection)
        if showsTasks {
            let board = model.board
            tasks.rail.update(inbox: board?.inbox ?? [], connected: model.isConnected, connection: connection)
            tasks.board.update(BoardState(board: board, models: model.models, connected: model.isConnected, available: model.tasksAvailable,
                                          railVisible: !sidebarHidden))
        }
        taskSheet?.update()
        teamSheet?.update()
        teamTask.update()
        center.update(centerState(chat, model: model), header: headerState(chat))
        if let pane = additionalPane { refresh(pane) }
        let host = model.store.controls["options"]?["host"]["name"].text ?? ""
        let name = computerName ?? (host.isEmpty ? model.address ?? "Paired Mac" : host)
        center.workspaceFooter.showHost(name, canPick: model.configurable && model.store.controls["options"]?["workspaceSelection"].flag == true)
        if let computerName { window.title = computerName + " · " + (chat?.title ?? "Remote computer") }
        followGit()
        inspector.update(model)
        roster.update()
        schedule.update()
        if let chat = scheduleToOpen {
            if chat != model.selectedChatID || !model.isConnected { scheduleToOpen = nil }
            else if model.selectionBound, model.store.controls["scheduled"] != nil {
                scheduleToOpen = nil
                schedule.show(from: center.composer.scheduleAnchor)
            }
        }
        newChatSheet?.update()
    }

    private func centerState(_ chat: RemoteChat?, model: RemoteModel) -> CenterState {
        var state = CenterState()
        state.connected = model.isConnected
        guard let chat else {
            if model.isConnected {
                state.emptyTitle = model.store.chats.isEmpty ? "No chats yet" : "No chat selected"
                state.emptyDetail = model.store.chats.isEmpty ? "Start a chat in Provider Hub on your Mac and it appears here." : "Choose a chat from the list."
            } else {
                state.emptyTitle = model.connectionPhase == "Connecting" ? "Connecting to your Mac…" : "Your Mac is offline"
                state.emptyDetail = model.status
            }
            return state
        }
        state.transcript = model.transcript
        state.composer = composerState(chat, model: model)
        state.accent = chat.providerAccent
        state.questions = model.pendingQuestions
        if let approval = model.store.approval {
            state.approval = approval
            if approval.chat != chat.id { state.approvalElsewhere = model.store.chats.first { $0.id == approval.chat }?.title ?? "Another chat" }
        }
        // The live line: who is working on what, then a file on its way.
        if model.selectionBound {
            state.activity = model.liveActivities
            for member in model.members { state.activityBrands[member["route"].text] = model.brand(member: member) }
            for row in state.activity where state.activityBrands[row.route] == nil {
                state.activityBrands[row.route] = Branding.presentation(route: row.route, label: row.name, models: model.models)
            }
        }
        state.activityNote = model.uploadProgress
        state.scheduled = state.composer.schedules ? model.scheduled : []
        // A plain reconnect is already said by the sidebar and the composer's
        // placeholder; anything with a reason (an error, a pairing step) is said here.
        let notice = model === self.model ? localNotice : ""
        if !model.composeNotice.isEmpty || !notice.isEmpty {
            state.notice = model.composeNotice.isEmpty ? notice : model.composeNotice
            state.noticeIsFailure = true; state.noticeClosable = true
        } else if model.store.needsSnapshot {
            state.notice = "Refreshing after a missed update…"
        } else if model.connectionPhase != nil, !["Connecting…", "Disconnected. Reconnecting…", "Disconnected"].contains(model.status) {
            state.notice = model.status
        } else if model.isConnected, let notice = model.store.notices.last {
            state.notice = notice; state.noticeClosable = true
        }
        return state
    }

    /// Only folders advertised by this host can be selected over the paired channel.
    private func chooseHostWorkspace() {
        guard model.configurable, model.store.controls["options"]?["workspaceSelection"].flag == true,
              let owner = model.selectedChatID else { return }
        let alert = NSAlert()
        alert.messageText = "Choose a workspace"
        let browser = HostFolderChooser(rows: model.workspaces, selected: model.configuration["workspace"].text)
        alert.accessoryView = browser
        alert.addButton(withTitle: "Choose"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = browser.search
        let expected = model.configuration["workspace"].text
        guard alert.runModal() == .alertFirstButtonReturn, let path = browser.selectedPath,
              path != expected, model.selectedChatID == owner else { return }
        model.performControl("remote_workspace", ["workspace": .string(path), "expectedWorkspace": .string(expected)], chat: owner) { [weak self] result in
            guard let self, self.model.selectedChatID == owner else { return }
            switch result {
            case .success(let value): if !value["chat"].text.isEmpty { self.model.select(value["chat"].text) }
            case .failure(let error): self.localNotice = error.message; self.localNoticeChat = owner; self.refresher.signal()
            }
        }
    }

    private func headerState(_ chat: RemoteChat?) -> HeaderState {
        var state = HeaderState()
        state.zoom = zoom
        state.sidebarVisible = !sidebarHidden
        state.inspectorVisible = !inspectorHidden && !squeezed
        state.connected = model.isConnected
        guard let chat else { return state }
        state.hasChat = true
        state.title = chat.title
        return state
    }

    /// The workspace footer's Git line: asked for when a chat opens and when a run
    /// ends, as the Mac's is, and on a refresh at least thirty seconds after
    /// the last ask while the app is in front.
    private var gitAsked: (chat: String, at: Date)?
    private var gitRunOpen = false
    private func followGit() {
        guard model.gitAvailable, model.selectionBound, let chat = model.selectedChatID else { return }
        let ended = gitRunOpen && !model.runIsOpen
        gitRunOpen = model.runIsOpen
        let stale = gitAsked.map { $0.chat != chat || Date().timeIntervalSince($0.at) > 30 } ?? true
        guard ended || stale, NSApp.isActive || gitAsked?.chat != chat else { return }
        gitAsked = (chat, Date())
        model.refreshGit()
    }

    private func composerState(_ chat: RemoteChat, model: RemoteModel) -> ComposerState {
        var state = ComposerState()
        let team = model.selectionBound && model.team["enabled"].flag
        state.chatID = chat.id
        state.draft = model.draft
        state.connected = model.isConnected
        state.enabled = model.isConnected && !model.store.needsSnapshot
        state.zoom = zoom
        if let phase = model.connectionPhase { state.placeholder = phase == "Connecting" ? "Connecting…" : "Offline" }
        else if team { state.placeholder = model.mentionTargets.isEmpty ? "Message the Team…" : "Message the Team, or @ a member…" }
        else { state.placeholder = "Message " + chat.displayModel + "…" }
        state.approvalMode = model.approvalMode
        state.configurable = model.canChooseSettings
        state.chip = model.rosterChip(chat)
        if team { for member in model.members { state.brands[member["id"].text] = model.brand(member: member) } }
        state.mentions = model.mentionTargets

        state.running = model.runIsOpen
        state.steering = model.steeringAvailable
        state.hasDraft = model.hasDraft
        state.canSend = model.canSend
        state.canSteer = model.canSteer
        state.turnStartedAt = model.turnStartedAt
        state.files = (model.attachmentDrafts[chat.id] ?? []).map { ComposerState.File(id: $0.id, name: $0.name, size: $0.data.count) }
        state.sendingFiles = model.attachmentSending
        state.canAttach = model.extendedControlsAvailable
        state.schedules = model.scheduleAvailable && model.selectionBound
        state.scheduled = state.schedules ? model.scheduled.count : 0
        state.accentHex = chat.accent ?? ""
        if model.selectionBound {
            state.context = model.composerContext(chat)
            state.folder = model.configuration["workspace"].text
            state.git = CompanionGitSummary(model.git)
        }
        return state
    }

    // MARK: Panes

    @objc func splitChatRight(_ sender: Any?) { showChatPanePicker(sideBySide: true) }
    @objc func splitChatBelow(_ sender: Any?) { showChatPanePicker(sideBySide: false) }

    private func showChatPanePicker(sideBySide: Bool) {
        guard model.canSplitChats, !split.isHidden else { return }
        let menu = NSMenu()
        for chat in model.store.chats where chat.id != model.selectedChatID {
            let item = NSMenuItem(title: chat.title, action: #selector(chooseChatPane(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = chat.id
            item.tag = sideBySide ? 1 : 0
            item.state = chat.id == additionalPane?.model.selectedChatID ? .on : .off
            menu.addItem(item)
        }
        let header = additionalPane?.center.header ?? center.header
        menu.popUp(positioning: nil, at: NSPoint(x: 10, y: header.bounds.maxY - HeaderView.rowHeight), in: header)
    }

    @objc private func chooseChatPane(_ sender: NSMenuItem) {
        guard let chat = sender.representedObject as? String else { return }
        showChatPane(chat, sideBySide: sender.tag == 1)
    }

    func showChatPane(_ chat: String, sideBySide: Bool) {
        guard model.canSplitChats, chat != model.selectedChatID, model.store.chatForCode(chat) != nil else { return }
        chatSplit.isVertical = sideBySide
        if let pane = additionalPane {
            pane.model.select(chat)
        } else if let model = model.openPane(chat: chat) {
            let pane = AdditionalPane(model: model, preferences: preferences)
            additionalPane = pane
            wire(pane)
            chatSplit.addArrangedSubview(pane.center)
            model.onChange = { [weak self] in self?.refresher.signal() }
        } else { return }
        arrange()
        chatSplit.adjustSubviews()
        let length = chatSplit.isVertical ? chatSplit.bounds.width : chatSplit.bounds.height
        chatSplit.setPosition((length - chatSplit.dividerThickness) / 2, ofDividerAt: 0)
        refresh()
    }

    @objc func closeChatPane(_ sender: Any?) {
        guard let pane = additionalPane else { return }
        additionalPane = nil
        pane.model.onChange = nil
        pane.roster.close()
        pane.schedule.close()
        model.closePane(pane.model)
        chatSplit.removeArrangedSubview(pane.center)
        pane.center.removeFromSuperview()
        arrange()
        chatSplit.adjustSubviews()
    }

    private func refresh(_ pane: AdditionalPane) {
        let chat = pane.model.selectedChat
        var header = headerState(chat)
        header.isAdditionalPane = true
        header.connected = pane.model.isConnected
        pane.center.zoom = zoom
        pane.center.update(centerState(chat, model: pane.model), header: header)
        pane.roster.update()
        pane.schedule.update()
    }

    private func wire(_ pane: AdditionalPane) {
        let view = pane.center
        let model = pane.model
        view.header.onToggleSidebar = { [weak self] in self?.showChatPanePicker(sideBySide: self?.chatSplit.isVertical == true) }
        view.header.onToggleInspector = { [weak self] in self?.closeChatPane(nil) }
        view.header.onActualSize = { [weak self] in self?.actualSize(nil) }
        view.transcript.onThumbnail = { [weak model] file, chat, completion in
            model?.performControl("remote_attachment_thumbnail", ["attachment": .string(file.id)], chat: chat) { result in
                let data = (try? result.get()).flatMap { Data(base64Encoded: $0["data"].text) }
                completion(data.flatMap { $0.count <= 100_000 ? $0 : nil })
            }
        }
        view.transcript.onImage = { [weak model] in model?.openTranscriptImage($0, chat: $1) }
        view.transcript.onLoadOlder = { [weak model] in model?.loadOlder() }
        view.approval.onDecide = { [weak model] in model?.decide($0) }
        view.notice.onClose = { [weak model] in model?.clearNotices() }
        view.activity.onJump = { [weak view] in view?.transcript.reveal(entry: $0) }
        view.scheduled.onOpen = { [weak pane] in
            guard let pane else { return }
            pane.schedule.show(from: pane.center.scheduled)
        }
        view.scheduled.onCancel = { [weak model] item in model?.scheduledAction("schedule_cancel", item) { _ in } }
        view.onAnswer = { [weak model, weak view] question, answers, dismiss in
            model?.answer(question, answers: answers, dismiss: dismiss)
            view?.drafts.clear(question.id)
        }
        view.onImage = { [weak model] in model?.addAttachment(name: $0, data: $1) }
        view.onFiles = { [weak model] in model?.addAttachments($0) }
        let composer = view.composer
        composer.onDraft = { [weak model] in model?.setDraft($0) }
        composer.onSend = { [weak model, weak view] in
            model?.sendDraft()
            view?.transcript.scrollToEnd()
        }
        composer.onStop = { [weak model] in model?.stop() }
        composer.onAttach = { [weak self, weak model] in if let model { self?.attachFiles(to: model) } }
        composer.onFiles = view.onFiles
        composer.onData = view.onImage
        composer.onRemoveFile = { [weak model] in model?.removeAttachment($0) }
        composer.approvalMenu = { [weak self, weak model] in model.flatMap { self?.approvalMenu(for: $0) } }
        composer.onRoster = { [weak pane] in pane?.roster.show(from: $0) }
        composer.onSchedule = { [weak pane] in pane?.schedule.show(from: $0) }
    }

    /// The side panes keep their widths and the middle takes what is left.
    /// When the window is too narrow for all three, the inspector stands
    /// aside until there is room again.
    private func arrange() {
        guard !arranging else { return }
        arranging = true
        defer { arranging = false }
        let total = split.bounds.width, height = split.bounds.height, divider = split.dividerThickness
        var side = sidebarHidden ? 0 : min(max(sidebarWidth, Self.sidebarRange.lowerBound), Self.sidebarRange.upperBound)
        let sideDivider = sidebarHidden ? 0 : divider
        let floor = side == 0 ? 0 : Self.sidebarRange.lowerBound
        squeezed = !inspectorHidden && total - floor - sideDivider - Self.inspectorRange.lowerBound - divider < centerMinimum
        let showsInspector = !inspectorHidden && !squeezed
        var info = showsInspector ? min(max(inspectorWidth, Self.inspectorRange.lowerBound), Self.inspectorRange.upperBound) : 0
        let infoDivider = showsInspector ? divider : 0
        // Short of room, the side panes give back what they hold above their minimums.
        var short = centerMinimum - (total - side - sideDivider - info - infoDivider)
        if short > 0, showsInspector {
            let give = min(short, info - Self.inspectorRange.lowerBound)
            info -= give; short -= give
        }
        if short > 0, side > 0 { side -= min(short, side - Self.sidebarRange.lowerBound) }

        sidebar.isHidden = sidebarHidden
        tasks.railHidden = sidebarHidden
        tasks.railWidth = sidebarHidden ? tasks.railWidth : min(max(sidebarWidth, Self.sidebarRange.lowerBound), Self.sidebarRange.upperBound)
        inspector.isHidden = !showsInspector
        sidebar.frame = NSRect(x: 0, y: 0, width: side, height: height)
        chatSplit.frame = NSRect(x: side + sideDivider, y: 0, width: max(0, total - side - sideDivider - info - infoDivider), height: height)
        inspector.frame = NSRect(x: total - info, y: 0, width: info, height: height)
        split.needsDisplay = true
    }

    private var centerMinimum: CGFloat {
        additionalPane != nil && chatSplit.isVertical ? 2 * Self.centerMinimum + chatSplit.dividerThickness : Self.centerMinimum
    }

    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) { arrange() }
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }
    func splitView(_ splitView: NSSplitView, shouldHideDividerAt dividerIndex: Int) -> Bool { true }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if dividerIndex == 0 { return Self.sidebarRange.lowerBound }
        return max(chatSplit.frame.minX + centerMinimum, splitView.bounds.width - Self.inspectorRange.upperBound - splitView.dividerThickness)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if dividerIndex == 0 {
            return max(Self.sidebarRange.lowerBound, min(Self.sidebarRange.upperBound, chatSplit.frame.maxX - centerMinimum - splitView.dividerThickness))
        }
        return splitView.bounds.width - Self.inspectorRange.lowerBound - splitView.dividerThickness
    }

    /// A divider was dragged: remember where the user put it.
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !arranging else { return }
        if !sidebar.isHidden { sidebarWidth = sidebar.frame.width; preferences.set(Double(sidebarWidth), forKey: "remote-sidebar-width") }
        if !inspector.isHidden { inspectorWidth = inspector.frame.width; preferences.set(Double(inspectorWidth), forKey: "remote-inspector-width") }
    }

    /// Opens the inspector on a pane, wherever it was.
    func show(_ pane: InspectorPane) {
        if inspectorHidden {
            inspectorHidden = false
            preferences.set(false, forKey: "remote-inspector-hidden")
            arrange()
        }
        inspector.show(pane)
    }

    /// Opens the Team pane with one of its sections unfolded.
    func reveal(_ section: InspectorSection) {
        show(.team)
        inspector.reveal(section)
    }

    /// Asks the Mac for what a pane shows; it answers with control events.
    private func ask(for pane: InspectorPane) {
        guard !inspector.isHidden, model.isConnected, model.selectionBound else { return }
        switch pane {
        case .changes: model.control("inspect_git")
        case .processes: model.control("processes")
        case .team:
            // The Team, its to-dos and its Blackboard share the pane, as on the Mac.
            model.control("remote_inspect")
            if model.extendedControlsAvailable { model.control("blackboard") }
        case .side, .browser: break
        }
    }

    // MARK: Menus

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleSidebar(_:)): menuItem.title = sidebar.isHidden ? "Show Sidebar" : "Hide Sidebar"
        case #selector(toggleInspector(_:)): menuItem.title = inspector.isHidden ? "Show Inspector" : "Hide Inspector"
        case #selector(showCode(_:)): menuItem.state = tasksMode ? .off : .on
        case #selector(showTasks(_:)): menuItem.state = tasksMode ? .on : .off
        case #selector(newChat(_:)): menuItem.title = tasksMode ? "New Task…" : "New Chat…"
        case #selector(toggleBoard(_:)): menuItem.title = model.selectedOnBoard == true ? "Remove from Tasks Board" : "Show on Tasks Board"
        case #selector(toggleGlass(_:)):
            menuItem.state = Glass.isOn ? .on : .off
            // Reduce Transparency turns glass off for as long as it is on.
            return !Glass.reducedTransparency
        default: break
        }
        return menuItem.action.map(allows) ?? true
    }

    private func allows(_ action: Selector) -> Bool {
        let showsChats = !split.isHidden, showsTasks = !tasks.isHidden
        switch action {
        case #selector(splitChatRight(_:)), #selector(splitChatBelow(_:)):
            return showsChats && model.canSplitChats && model.store.chats.contains { $0.id != model.selectedChatID }
        case #selector(closeChatPane(_:)): return showsChats && additionalPane != nil
        case #selector(toggleSidebar(_:)): return showsChats || showsTasks
        case #selector(toggleInspector(_:)): return showsChats
        case #selector(showCode(_:)), #selector(showTasks(_:)): return (showsChats || showsTasks) && model.tasksAvailable
        case #selector(newTeam(_:)): return (showsChats || showsTasks) && model.isConnected && model.tasksAvailable
        case #selector(toggleBoard(_:)): return showsChats && model.isConnected && model.selectedOnBoard != nil
        case #selector(zoomIn(_:)): return showsChats && zoom < Self.zooms[Self.zooms.count - 1]
        case #selector(zoomOut(_:)): return showsChats && zoom > Self.zooms[0]
        case #selector(actualSize(_:)): return showsChats && zoom != 1
        case #selector(stopChat(_:)): return showsChats && focusedChatModel.isConnected && focusedChatModel.selectedChat != nil && focusedChatModel.runIsOpen
        case #selector(allowOnce(_:)), #selector(deny(_:)): return approvalOnScreen
        case #selector(nextChat(_:)), #selector(previousChat(_:)): return showsChats && model.store.chats.count > 1
        case #selector(newChat(_:)):
            return showsTasks ? model.isConnected : showsChats && model.isConnected && model.extendedControlsAvailable
        case #selector(searchChats(_:)): return showsChats
        case #selector(attachFiles(_:)): return showsChats && focusedChatModel.isConnected && focusedChatModel.extendedControlsAvailable && focusedChatModel.selectedChat != nil
        case #selector(findInTranscript(_:)): return showsChats && focusedChatModel.selectedChat != nil
        case #selector(showConnection(_:)), #selector(forgetMac(_:)): return model.isPaired
        default: return true
        }
    }

    // MARK: Actions

    @objc func toggleSidebar(_ sender: Any?) {
        sidebarHidden.toggle()
        preferences.set(sidebarHidden, forKey: "remote-sidebar-hidden")
        arrange()
        refresh()
    }

    @objc func toggleInspector(_ sender: Any?) {
        // Squeezed out by a narrow window, the inspector is asked for by widening it.
        if squeezed, !inspectorHidden, let window {
            var frame = window.frame
            let needed = Self.sidebarRange.lowerBound + Self.inspectorRange.lowerBound + centerMinimum + 2 + (frame.width - split.bounds.width)
            frame.size.width = max(frame.width, needed)
            window.setFrame(frame, display: true)
            return
        }
        inspectorHidden.toggle()
        preferences.set(inspectorHidden, forKey: "remote-inspector-hidden")
        arrange()
        refresh()
        if !inspector.isHidden { ask(for: inspector.pane) }
    }

    @objc func zoomIn(_ sender: Any?) { setZoom(Self.zooms.first { $0 > zoom } ?? zoom) }
    @objc func zoomOut(_ sender: Any?) { setZoom(Self.zooms.last { $0 < zoom } ?? zoom) }
    @objc func actualSize(_ sender: Any?) { setZoom(1) }

    private func setZoom(_ next: CGFloat) {
        guard next != zoom else { return }
        zoom = next
        preferences.set(Double(next), forKey: "remote-zoom")
        center.zoom = next
        refresh()
    }

    @objc func stopChat(_ sender: Any?) { focusedChatModel.stop() }
    /// ⌘Y and ⌘D, as on the Mac: answer the approval on screen.
    @objc func allowOnce(_ sender: Any?) { if approvalOnScreen { focusedChatModel.decide(true) } }
    @objc func deny(_ sender: Any?) { if approvalOnScreen { focusedChatModel.decide(false) } }
    /// An approval for the chat on screen, which its card shows.
    private var approvalOnScreen: Bool {
        let model = focusedChatModel
        guard !split.isHidden, model.isConnected, let approval = model.store.approval else { return false }
        return approval.chat == nil || approval.chat == model.selectedChatID
    }
    @objc func nextChat(_ sender: Any?) { model.selectNeighbour(1) }
    @objc func previousChat(_ sender: Any?) { model.selectNeighbour(-1) }
    @objc func findInTranscript(_ sender: Any?) { (focusedPane?.center ?? center).transcript.performFind(sender) }

    /// ⌘N: a new chat in Code, a new task in Tasks.
    @objc func newChat(_ sender: Any?) { if tasksMode { openTask(nil) } else { openNewChat(in: nil) } }

    @objc func showCode(_ sender: Any?) { setTasksMode(false) }
    @objc func showTasks(_ sender: Any?) { setTasksMode(true) }

    /// ⇧⌘N: the New Team sheet, from Code or Tasks.
    @objc func newTeam(_ sender: Any?) {
        guard let window, window.attachedSheet == nil, model.isConnected, model.tasksAvailable else { return }
        roster.close()
        schedule.close()
        let sheet = TeamSheet(model: model, presets: preferences)
        teamSheet = sheet
        window.beginSheet(sheet.window) { [weak self] _ in self?.teamSheet = nil }
    }

    /// The New Chat sheet, in a folder from the rail or the one on screen.
    private func openNewChat(in folder: String?) {
        guard let window, window.attachedSheet == nil, model.isConnected, model.extendedControlsAvailable else { return }
        roster.close()
        schedule.close()
        let sheet = NewChatSheet(model: model, workspace: folder)
        newChatSheet = sheet
        window.beginSheet(sheet.window) { [weak self] _ in self?.newChatSheet = nil }
    }

    /// Search all chats: the rail opens if it was hidden, its search field takes the keyboard.
    @objc func searchChats(_ sender: Any?) {
        if sidebarHidden { toggleSidebar(nil) }
        sidebar.beginSearch()
    }

    /// View ▸ Glass Effects.
    @objc func toggleGlass(_ sender: Any?) { Glass.preferred = !Glass.preferred }

    @objc func attachFiles(_ sender: Any?) {
        attachFiles(to: focusedChatModel)
    }

    private func attachFiles(to model: RemoteModel) {
        guard let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        panel.message = "Attach up to eight files, 8 MiB each and 20 MiB in all."
        panel.beginSheetModal(for: window) { [weak model] response in
            if response == .OK { model?.addAttachments(panel.urls) }
        }
    }

    /// The connection sheet: how the link to the Mac stands, and the way to
    /// drop this pairing.
    @objc func showConnection(_ sender: Any?) {
        guard let window, window.attachedSheet == nil, model.isPaired else { return }
        let view = PairingView(sheet: true)
        view.onRetry = { [weak self] in self?.model.wake() }
        view.onDisconnect = { [weak self] in self?.model.disconnect() }
        view.onForget = { [weak self] in self?.forgetMac(nil) }
        view.update(PairingState(model))
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 380), styleMask: [.titled], backing: .buffered, defer: true)
        sheet.backgroundColor = Theme.surface
        sheet.contentView = view
        sheet.setContentSize(view.fittingSize)
        connectionSheet = (sheet, view)
        window.beginSheet(sheet) { [weak self] _ in self?.connectionSheet = nil }
    }

    @objc func forgetMac(_ sender: Any?) {
        guard let window, model.isPaired else { return }
        let alert = NSAlert()
        alert.messageText = "Forget this Mac?"
        alert.informativeText = "The chats stay on that Mac. To see them here again you will need to pair once more from Provider Hub’s Devices settings."
        alert.addButton(withTitle: "Forget")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: window.attachedSheet ?? window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.model.forget() }
        }
    }

    /// Escape denies the approval on screen. Command-period also reaches
    /// here when Stop has nothing to stop, and must not deny anything.
    override func cancelOperation(_ sender: Any?) { _ = escape() }

    @discardableResult
    private func escape() -> Bool {
        let model = focusedChatModel
        guard let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 53,
              !split.isHidden, model.isConnected, model.store.approval != nil else { return false }
        model.decide(false)
        return true
    }

    // MARK: The approval mode

    private func approvalMenu() -> NSMenu? {
        approvalMenu(for: model)
    }

    private func approvalMenu(for model: RemoteModel) -> NSMenu? {
        guard model.canChooseSettings else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for mode in ["manual", "accept_edits", "yolo"] {
            let item = NSMenuItem(title: Theme.approvalLabel(mode), action: #selector(chooseApproval(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (mode, model)
            item.state = mode == model.approvalMode ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func chooseApproval(_ sender: NSMenuItem) {
        guard let (mode, model) = sender.representedObject as? (String, RemoteModel), model.canChooseSettings else { return }
        guard mode == "yolo" else { model.configure(["approvalMode": .string(mode)]); return }
        guard let window else { return }
        let owner = model.selectedChatID
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Run tools without approval prompts?"
        alert.informativeText = "YOLO lets tools edit files and run commands on your Mac without asking first. This also applies to the Team."
        alert.addButton(withTitle: "Use YOLO")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak model] response in
            guard response == .alertFirstButtonReturn, let model, model.selectedChatID == owner else { return }
            model.configure(["approvalMode": .string("yolo")])
        }
    }

    // MARK: Window

    func windowDidResize(_ notification: Notification) { arrange() }
}
