import AppKit
import ProviderHubRemoteCore

/// The split between the panes. Its dividers are one opaque hairline.
private final class PaneSplitView: NSSplitView {
    override var dividerThickness: CGFloat { 1 }
    override var dividerColor: NSColor { Theme.hairline }
    override var isOpaque: Bool { true }
    override func drawDivider(in rect: NSRect) {
        Theme.hairline.setFill()
        rect.fill()
    }
}

/// The window's content: a hairline under the toolbar, then the panes or the
/// pairing view.
private final class RootView: FillView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        Theme.hairline.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        for view in subviews { view.frame = NSRect(x: 0, y: 1, width: bounds.width, height: max(0, bounds.height - 1)) }
    }
}

private extension NSToolbarItem.Identifier {
    static let sidebar = NSToolbarItem.Identifier("sidebar")
    static let newChat = NSToolbarItem.Identifier("newChat")
    static let inspector = NSToolbarItem.Identifier("inspector")
}

/// The one window: the Mac's chats, the selected chat and its inspector. It
/// owns no state of its own beyond where the panes sit; everything shown is
/// read from the model, at most once every 80 milliseconds.
final class MainWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate, NSToolbarDelegate,
                                  NSMenuItemValidation, NSToolbarItemValidation {
    let model: RemoteModel
    private let preferences: UserDefaults
    private let root = RootView(Theme.surface)
    private let split = PaneSplitView()
    private let sidebar = SidebarView()
    private let center = CenterView()
    private let inspector = InspectorView()
    private let pairing = PairingView()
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

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: true)
        super.init(window: window)
        window.title = "Provider Hub Remote"
        window.minSize = NSSize(width: 760, height: 520)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // The title bar shows the window's own opaque colour: no material, no blur.
        window.isOpaque = true
        window.backgroundColor = Theme.surface
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unified
        window.delegate = self

        let toolbar = NSToolbar(identifier: "ProviderHubRemoteMain")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.setFrame(NSRect(origin: .zero, size: size), display: false)
        window.center()
        if !fixed { window.setFrameAutosaveName("ProviderHubRemoteMain") }

        window.contentView = root
        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        split.addSubview(sidebar)
        split.addSubview(center)
        split.addSubview(inspector)
        root.addSubview(split)
        root.addSubview(pairing)
        root.resizeSubviews(withOldSize: root.bounds.size)

        wire()
        center.zoom = zoom
        model.onChange = { [weak self] in self?.refresher.signal() }
        arrange()
        refresh()
    }
    required init?(coder: NSCoder) { nil }

    // MARK: Wiring

    private func wire() {
        sidebar.onSelect = { [weak self] in self?.model.select($0) }
        sidebar.onConnection = { [weak self] in self?.showConnection(nil) }

        pairing.onConnect = { [weak self] in self?.model.connect(text: $0) }
        pairing.onRetry = { [weak self] in self?.model.wake() }
        pairing.onForget = { [weak self] in self?.forgetMac(nil) }

        center.transcript.onLoadOlder = { [weak self] in self?.model.loadOlder() }
        center.transcript.onEscape = { [weak self] in _ = self?.escape() }
        center.approval.onDecide = { [weak self] in self?.model.decide($0) }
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
        composer.onAttach = { [weak self] in self?.attachFiles(nil) }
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
        let state = PairingState(model)
        // The pairing view stays up until this pairing has reached its Mac
        // once. After that a wait is a reconnect and the chats stay on screen,
        // unless the Mac wants the code compared again.
        let pairs = !model.isPaired || model.awaitingApproval || !model.isConnected && !model.hasConnected
        if pairing.isHidden == pairs || split.isHidden != pairs {
            pairing.isHidden = !pairs
            split.isHidden = pairs
            if !pairs { center.composer.focus() }
        }
        if pairs { pairing.update(state) }
        if let sheet = connectionSheet {
            if model.isPaired { sheet.view.update(state) } else { window.endSheet(sheet.window) }
        }

        let chat = pairs ? nil : model.selectedChat
        window.title = chat?.title ?? "Provider Hub Remote"
        let folder = model.selectionBound ? (model.configuration["workspace"].text as NSString).lastPathComponent : ""
        window.subtitle = chat.map { [$0.displayModel, folder].filter { !$0.isEmpty }.joined(separator: " · ") } ?? ""
        window.toolbar?.validateVisibleItems()
        guard !pairs else {
            roster.close()
            schedule.close()
            return
        }
        if localNoticeChat != model.selectedChatID { localNotice = "" }

        var connection = ConnectionSummary(tone: .offline, title: "Offline", detail: state.host)
        if model.isConnected { connection.tone = .connected; connection.title = "Connected" }
        else if model.connectionPhase == "Connecting" { connection.tone = .connecting; connection.title = "Connecting…" }
        sidebar.update(chats: model.store.chats, selected: model.selectedChatID, models: model.models, connection: connection)
        center.update(centerState(chat))
        inspector.update(model)
        roster.update()
        schedule.update()
        newChatSheet?.update()
    }

    private func centerState(_ chat: RemoteChat?) -> CenterState {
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
        state.composer = composerState(chat)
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
        if !model.composeNotice.isEmpty || !localNotice.isEmpty {
            state.notice = model.composeNotice.isEmpty ? localNotice : model.composeNotice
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

    private func composerState(_ chat: RemoteChat) -> ComposerState {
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
        state.configurable = model.configurable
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
        if let use = model.contextUse { state.contextUsed = use.used; state.contextLimit = use.limit }
        return state
    }

    // MARK: Panes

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
        squeezed = !inspectorHidden && total - floor - sideDivider - Self.inspectorRange.lowerBound - divider < Self.centerMinimum
        let showsInspector = !inspectorHidden && !squeezed
        var info = showsInspector ? min(max(inspectorWidth, Self.inspectorRange.lowerBound), Self.inspectorRange.upperBound) : 0
        let infoDivider = showsInspector ? divider : 0
        // Short of room, the side panes give back what they hold above their minimums.
        var short = Self.centerMinimum - (total - side - sideDivider - info - infoDivider)
        if short > 0, showsInspector {
            let give = min(short, info - Self.inspectorRange.lowerBound)
            info -= give; short -= give
        }
        if short > 0, side > 0 { side -= min(short, side - Self.sidebarRange.lowerBound) }

        sidebar.isHidden = sidebarHidden
        inspector.isHidden = !showsInspector
        sidebar.frame = NSRect(x: 0, y: 0, width: side, height: height)
        center.frame = NSRect(x: side + sideDivider, y: 0, width: max(0, total - side - sideDivider - info - infoDivider), height: height)
        inspector.frame = NSRect(x: total - info, y: 0, width: info, height: height)
        split.needsDisplay = true
    }

    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) { arrange() }
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }
    func splitView(_ splitView: NSSplitView, shouldHideDividerAt dividerIndex: Int) -> Bool { true }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if dividerIndex == 0 { return Self.sidebarRange.lowerBound }
        return max(center.frame.minX + Self.centerMinimum, splitView.bounds.width - Self.inspectorRange.upperBound - splitView.dividerThickness)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if dividerIndex == 0 { return min(Self.sidebarRange.upperBound, center.frame.maxX - Self.centerMinimum - splitView.dividerThickness) }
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

    /// Asks the Mac for what a pane shows; it answers with control events.
    private func ask(for pane: InspectorPane) {
        guard !inspector.isHidden, model.isConnected, model.selectionBound else { return }
        switch pane {
        case .changes: model.control("inspect_git")
        case .processes: model.control("processes")
        case .blackboard: if model.extendedControlsAvailable { model.control("blackboard") }
        case .team, .todos: model.control("remote_inspect")
        case .side, .browser: break
        }
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.sidebar, .newChat, .flexibleSpace, .inspector] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.sidebar, .newChat, .flexibleSpace, .inspector] }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.target = self
        item.isBordered = true
        switch itemIdentifier {
        case .sidebar:
            item.label = "Sidebar"; item.toolTip = "Show or hide the chat list"
            item.image = Symbols.image("sidebar.left", size: 15)
            item.action = #selector(toggleSidebar(_:))
            item.isNavigational = true
        case .newChat:
            item.label = "New Chat"; item.toolTip = "Start a chat on your Mac"
            item.image = Symbols.image("square.and.pencil", size: 15)
            item.action = #selector(newChat(_:))
        case .inspector:
            item.label = "Inspector"; item.toolTip = "Show or hide the inspector"
            item.image = Symbols.image("sidebar.right", size: 15)
            item.action = #selector(toggleInspector(_:))
        default: return nil
        }
        return item
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool { item.action.map(allows) ?? true }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleSidebar(_:)): menuItem.title = sidebar.isHidden ? "Show Sidebar" : "Hide Sidebar"
        case #selector(toggleInspector(_:)): menuItem.title = inspector.isHidden ? "Show Inspector" : "Hide Inspector"
        default: break
        }
        return menuItem.action.map(allows) ?? true
    }

    private func allows(_ action: Selector) -> Bool {
        let showsChats = !split.isHidden
        switch action {
        case #selector(toggleSidebar(_:)), #selector(toggleInspector(_:)): return showsChats
        case #selector(zoomIn(_:)): return showsChats && zoom < Self.zooms[Self.zooms.count - 1]
        case #selector(zoomOut(_:)): return showsChats && zoom > Self.zooms[0]
        case #selector(actualSize(_:)): return showsChats && zoom != 1
        case #selector(stopChat(_:)): return showsChats && model.isConnected && model.selectedChat != nil && model.runIsOpen
        case #selector(nextChat(_:)), #selector(previousChat(_:)): return showsChats && model.store.chats.count > 1
        case #selector(newChat(_:)): return showsChats && model.isConnected && model.extendedControlsAvailable
        case #selector(attachFiles(_:)): return showsChats && model.isConnected && model.extendedControlsAvailable && model.selectedChat != nil
        case #selector(findInTranscript(_:)): return showsChats && model.selectedChat != nil
        case #selector(showConnection(_:)), #selector(forgetMac(_:)): return model.isPaired
        default: return true
        }
    }

    // MARK: Actions

    @objc func toggleSidebar(_ sender: Any?) {
        sidebarHidden.toggle()
        preferences.set(sidebarHidden, forKey: "remote-sidebar-hidden")
        arrange()
    }

    @objc func toggleInspector(_ sender: Any?) {
        // Squeezed out by a narrow window, the inspector is asked for by widening it.
        if squeezed, !inspectorHidden, let window {
            var frame = window.frame
            let needed = Self.sidebarRange.lowerBound + Self.inspectorRange.lowerBound + Self.centerMinimum + 2 + (frame.width - split.bounds.width)
            frame.size.width = max(frame.width, needed)
            window.setFrame(frame, display: true)
            return
        }
        inspectorHidden.toggle()
        preferences.set(inspectorHidden, forKey: "remote-inspector-hidden")
        arrange()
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

    @objc func stopChat(_ sender: Any?) { model.stop() }
    @objc func nextChat(_ sender: Any?) { model.selectNeighbour(1) }
    @objc func previousChat(_ sender: Any?) { model.selectNeighbour(-1) }
    @objc func findInTranscript(_ sender: Any?) { center.transcript.performFind(sender) }

    @objc func newChat(_ sender: Any?) {
        guard let window, window.attachedSheet == nil else { return }
        roster.close()
        schedule.close()
        let sheet = NewChatSheet(model: model)
        newChatSheet = sheet
        window.beginSheet(sheet.window) { [weak self] _ in self?.newChatSheet = nil }
    }

    @objc func attachFiles(_ sender: Any?) {
        guard let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        panel.message = "Attach up to eight files, 8 MiB each and 20 MiB in all."
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK { self?.model.addAttachments(panel.urls) }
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
        guard let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 53,
              !split.isHidden, model.isConnected, model.store.approval != nil else { return false }
        model.decide(false)
        return true
    }

    // MARK: The approval mode

    private func approvalMenu() -> NSMenu? {
        guard model.configurable else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for mode in ["manual", "accept_edits", "yolo"] {
            let item = NSMenuItem(title: Theme.approvalLabel(mode), action: #selector(chooseApproval(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode
            item.state = mode == model.approvalMode ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func chooseApproval(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String, mode != model.approvalMode else { return }
        guard mode == "yolo", let window else { model.configure(["approvalMode": .string(mode)]); return }
        let owner = model.selectedChatID
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Run tools without approval prompts?"
        alert.informativeText = "YOLO lets tools edit files and run commands on your Mac without asking first. This also applies to the Team."
        alert.addButton(withTitle: "Use YOLO")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self, self.model.selectedChatID == owner else { return }
            self.model.configure(["approvalMode": .string("yolo")])
        }
    }

    // MARK: Window

    func windowDidResize(_ notification: Notification) { arrange() }
}
