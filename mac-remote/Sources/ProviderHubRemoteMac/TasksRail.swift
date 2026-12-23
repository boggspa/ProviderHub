import AppKit
import ProviderHubRemoteCore

/// The window's switch between Code and Tasks, at the head of the rail as
/// the Mac's is (⌘1 and ⌘2). It shows only when the Mac has Tasks.
final class ModeSwitch: NSSegmentedControl {
    var onChange: ((Bool) -> Void)?

    init() {
        super.init(frame: .zero)
        segmentCount = 2
        setLabel("Code", forSegment: 0)
        setLabel("Tasks", forSegment: 1)
        setToolTip("Code (⌘1)", forSegment: 0)
        setToolTip("Tasks (⌘2)", forSegment: 1)
        trackingMode = .selectOne
        segmentDistribution = .fillEqually
        selectedSegment = 0
        font = Theme.font(12, .semibold)
        target = self
        action = #selector(changed(_:))
        setAccessibilityLabel("Code or Tasks")
    }
    required init?(coder: NSCoder) { nil }

    var tasks: Bool {
        get { selectedSegment == 1 }
        set { selectedSegment = newValue ? 1 : 0 }
    }

    @objc private func changed(_ sender: Any?) { onChange?(tasks) }
}

/// Tasks in Code's rail: New task and New Team as Code's New chat and Search
/// rows, then the projects with work on the board; a click shows one alone.
/// A Mac that sends no projects gets the Inbox here instead: a click opens a
/// task, a right click deletes it.
final class TasksRail: FillView {
    var onMode: ((Bool) -> Void)?
    var onNewTask: (() -> Void)?
    var onNewTeam: (() -> Void)?
    var onArchive: (() -> Void)?
    var onOpen: ((RemoteTaskItem) -> Void)?
    var onDelete: ((RemoteTaskItem) -> Void)?
    var onConnection: (() -> Void)?
    /// A project chosen; nil for all of them.
    var onProject: ((String?) -> Void)?

    let modes = ModeSwitch()
    private let backdrop = GlassBackdrop(.pane)
    private let newTask = RailAction(symbol: "square.and.pencil", title: "New task", hint: "⌘N")
    private let newTeam = RailAction(symbol: "person.2", title: "New Team", hint: "⇧⌘N")
    private let archive = RailAction(symbol: "archivebox", title: "Archive", hint: "")
    private let scroll = PaneScrollView()
    private let list = FlippedView()
    private let note = Make.label("Drag a task onto a Team to give it to them, or open it.", Theme.font(10.5), Theme.secondaryInk.withAlphaComponent(0.8), lines: 0)
    private let footer = ConnectionButton()
    private var tasks: [RemoteTaskItem] = []
    private var drawn: ([RemoteTaskItem], CGFloat)?
    private struct Entry: Equatable { var id: String?, name: String, count: Int, calls: Int }
    private var projects: [Entry] = []
    /// The project shown alone, nil for all.
    var selected: String? { didSet { if selected != oldValue { relist() } } }

    init() {
        super.init(Theme.pane)
        backdrop.install(in: self)
        modes.tasks = true
        modes.onChange = { [weak self] in self?.onMode?($0) }
        newTask.onPress = { [weak self] in self?.onNewTask?() }
        newTeam.onPress = { [weak self] in self?.onNewTeam?() }
        archive.onPress = { [weak self] in self?.onArchive?() }
        archive.toolTip = "Finished tasks"
        footer.target = self
        footer.action = #selector(connection(_:))
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        for view in [modes, newTask, newTeam, archive, scroll, note, footer] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = true; addSubview(view) }
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    func update(inbox: [RemoteTaskItem], sections: [RemoteTasksBoard.Section] = [], connected: Bool, connection: ConnectionSummary) {
        newTask.isEnabled = connected
        newTeam.isEnabled = connected
        footer.summary = connection
        note.isHidden = inbox.isEmpty || !sections.isEmpty
        let entries = sections.isEmpty ? [] : [Entry(id: nil, name: "All projects", count: sections.reduce(0) { $0 + $1.total }, calls: 0)]
            + sections.map { Entry(id: $0.id, name: $0.project.name, count: $0.total, calls: $0.calls.count) }
        if tasks != inbox || projects != entries { tasks = inbox; projects = entries; relist() }
    }

    private func relist() { drawn = nil; needsLayout = true; resizeSubviews(withOldSize: bounds.size) }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        backdrop.frame = bounds
        let width = bounds.width
        var y = SidebarView.chromeTop
        modes.frame = NSRect(x: 12, y: y, width: width - 24, height: 24)
        y += 32
        newTask.frame = NSRect(x: 6, y: y, width: width - 12, height: 30)
        y += 32
        newTeam.frame = NSRect(x: 6, y: y, width: width - 12, height: 30)
        y += 32
        archive.frame = NSRect(x: 6, y: y, width: width - 12, height: 30)
        y += 34
        let foot: CGFloat = 60
        let noteHeight: CGFloat = note.isHidden ? 0 : 36
        footer.frame = NSRect(x: 8, y: bounds.height - foot + 8, width: width - 16, height: 44)
        note.frame = NSRect(x: 18, y: bounds.height - foot - noteHeight + 4, width: width - 36, height: noteHeight - 8)
        scroll.frame = NSRect(x: 0, y: y, width: width, height: max(0, bounds.height - foot - noteHeight - y))
        layoutList()
    }

    private func layoutList() {
        let width = scroll.contentSize.width
        guard width > 0, drawn?.0 != tasks || drawn?.1 != width else { return }
        drawn = (tasks, width)
        list.subviews.forEach { $0.removeFromSuperview() }
        var y: CGFloat = 6
        let caption = Make.label(!projects.isEmpty ? "Projects" : tasks.isEmpty ? "Inbox" : "Inbox  \(tasks.count)", Theme.font(11, .semibold), Theme.secondaryInk)
        caption.translatesAutoresizingMaskIntoConstraints = true
        caption.frame = NSRect(x: 18, y: y, width: width - 36, height: 16)
        caption.setAccessibilityRole(.staticText)
        list.addSubview(caption)
        y += 22
        for project in projects {
            let symbol = project.id == nil ? "square.stack" : project.id == "providerhub:no-folder" ? "tray" : "folder"
            let row = BoardLine(.rail(symbol: symbol, selected: project.id == selected, calls: project.calls), project.name,
                                trailing: project.count > 0 ? "\(project.count)" : "")
            row.frame = NSRect(x: 6, y: y, width: width - 12, height: BoardLine.height(row.kind))
            row.onPress = { [weak self] in self?.onProject?(project.id) }
            list.addSubview(row)
            y += row.frame.height + 2
        }
        if !projects.isEmpty {
            list.frame = NSRect(x: 0, y: 0, width: width, height: max(y + 8, scroll.contentSize.height))
            return
        }
        if tasks.isEmpty {
            let empty = Make.label("Tasks you write wait here until you give them to a Team.", Theme.font(11), Theme.secondaryInk, lines: 0)
            empty.translatesAutoresizingMaskIntoConstraints = true
            empty.frame = NSRect(x: 18, y: y, width: width - 36, height: 32)
            list.addSubview(empty)
            y += 40
        }
        for task in tasks {
            let row = InboxRow(task, width: width - 12)
            row.frame = NSRect(x: 6, y: y, width: width - 12, height: row.height)
            row.onOpen = { [weak self] in self?.onOpen?(task) }
            row.onDelete = { [weak self] in self?.onDelete?(task) }
            list.addSubview(row)
            y += row.height + 2
        }
        list.frame = NSRect(x: 0, y: 0, width: width, height: max(y + 8, scroll.contentSize.height))
    }

    @objc private func connection(_ sender: Any?) { onConnection?() }

    // MARK: Test access
    var listed: [String] { list.subviews.compactMap { ($0 as? InboxRow)?.task.title } }
    var projectLines: [BoardLine] { list.subviews.compactMap { $0 as? BoardLine } }
}

/// One Inbox task: a circle, its title on up to two lines, then what goes
/// with it, the folder it is about and its age.
final class InboxRow: NSView, NSDraggingSource {
    let task: RemoteTaskItem
    let height: CGFloat
    private let showsWorkspace: Bool
    var onOpen: (() -> Void)?
    var onDelete: (() -> Void)?
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?
    /// Where a press began; cleared once it becomes a drag, so it does not also open the task.
    private var pressed: NSPoint?

    init(_ task: RemoteTaskItem, width: CGFloat, showsWorkspace: Bool = true) {
        self.task = task
        self.showsWorkspace = showsWorkspace
        let title = TaskText.height(task.title, Theme.font(13, .medium), width: width - 36 - 8, lines: 2)
        height = ceil(6 + max(16, title) + 3 + 14 + 6)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(task.title)
        setAccessibilityHelp("Opens the task to edit it or give it to a Team.")
        toolTip = task.title
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) { pressed = convert(event.locationInWindow, from: nil) }
    override func mouseDragged(with event: NSEvent) {
        guard let pressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - pressed.x, point.y - pressed.y) > 4 else { return }
        self.pressed = nil
        TaskDrag(inbox: task).begin(from: self, rect: bounds, event: event)
    }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        if pressed != nil, bounds.contains(convert(event.locationInWindow, from: nil)) { onOpen?() }
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
    override func accessibilityPerformPress() -> Bool { onOpen?(); return true }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: task.title)
        let open = NSMenuItem(title: "Open Task", action: #selector(openChosen(_:)), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let delete = NSMenuItem(title: "Delete Task", action: #selector(deleteChosen(_:)), keyEquivalent: "")
        delete.target = self
        menu.addItem(delete)
        return menu
    }
    @objc private func openChosen(_ sender: Any?) { onOpen?() }
    @objc private func deleteChosen(_ sender: Any?) { onDelete?() }

    override func draw(_ dirtyRect: NSRect) {
        if hovered {
            Theme.Pane.raised.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
        }
        TaskPaint.symbol("circle", size: 11, color: Theme.secondaryInk, centre: NSPoint(x: 20, y: 14))
        let width = bounds.width - 36 - 8
        let titleHeight = max(16, TaskText.height(task.title, Theme.font(13, .medium), width: width, lines: 2))
        TaskText.draw(task.title, Theme.font(13, .medium), Theme.ink, in: NSRect(x: 36, y: 6, width: width, height: titleHeight), lines: 2)
        TaskMeta.draw(task, at: NSPoint(x: 36, y: 6 + titleHeight + 3), width: width, showsWorkspace: showsWorkspace)
    }
}
