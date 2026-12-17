import AppKit
import ProviderHubRemoteCore

extension RemoteChat {
    /// Busy in the Mac rail's sense: a run, a steer, a branch or a side chat.
    var running: Bool { active ?? busy }
    /// Stopped until its person answers: an approval, or a Team's question.
    var waiting: Bool { pendingApproval || status == "needs_input" }
    /// How a chat that is neither ready nor running stands, for the second
    /// line of its row. Ready says nothing and a run is the spinner's to say.
    var standing: String? {
        if pendingApproval { return "Needs approval" }
        switch status {
        case "needs_input": return "Needs your answer"
        case "stopped": return "Stopped"
        case "interrupted": return "Interrupted"
        case "limit_reached": return "Limit reached"
        case "error": return "Failed"
        default: return nil
        }
    }
    /// The folder it works in, when the Mac says.
    var folder: String? { workspace.flatMap { $0.isEmpty ? nil : $0 } }
}

/// A folder as the rail names it: its last component, or "/" for the root.
func folderLabel(_ path: String) -> String {
    if path == RemoteWorkspaceChoice.noFolder { return "No Folder" }
    let name = (path as NSString).lastPathComponent
    return name.isEmpty || name == "/" ? "/" : name
}

/// How the link to the Mac stands, for the button at the foot of the rail.
struct ConnectionSummary: Equatable {
    enum Tone { case connected, connecting, offline }
    var tone = Tone.offline
    var title = "Offline"
    var detail = ""
}

/// What the rail lists, in order. Pure, so it is tested without a window.
enum Rail {
    enum Item: Equatable {
        /// The Recents heading, which folds.
        case recents(open: Bool)
        case scheduled(open: Bool)
        case section(String)
        /// A folder's heading: its path, its name, the path again when two
        /// folders share a name, and whether its chats show.
        case workspace(path: String, label: String, detail: String, open: Bool)
        /// A chat in one place: `place` tells its rows apart when it shows twice.
        case chat(id: String, place: String, showsFolder: Bool)
        case note(String)
    }

    static let recentsKey = "~recents"
    static let scheduledKey = "~scheduled"
    static let otherKey = "~other"

    /// The rail as the Mac lays it out: the ten chats the user messaged last,
    /// then every folder with its chats, newest message first. Replies and
    /// helpers never move a row. Hosts that do not send a chat's folder get
    /// Recents with every chat. A search lists the chats whose title, model
    /// or folder has the words.
    static func items(_ chats: [RemoteChat], collapsed: Set<String>, search: String = "", connected: Bool = true) -> [Item] {
        let newest = RemoteChat.newestFirst(chats)
        let words = search.lowercased().split(separator: " ").map(String.init)
        if !words.isEmpty {
            let found = newest.filter { chat in
                let text = [chat.title, chat.displayModel, chat.folder.map(folderLabel) ?? ""].joined(separator: " ").lowercased()
                return words.allSatisfy(text.contains)
            }
            return found.isEmpty ? [.note("No matches")] : found.map { .chat(id: $0.id, place: "search:" + $0.id, showsFolder: true) }
        }
        guard !chats.isEmpty else {
            return [.note(connected ? "No chats yet. Start one in Provider Hub on your Mac." : "Your Mac’s chats appear here once it is reachable.")]
        }
        let grouped = chats.contains { $0.folder != nil }
        var items: [Item] = [.recents(open: !collapsed.contains(recentsKey))]
        if !collapsed.contains(recentsKey) {
            for chat in grouped ? Array(newest.prefix(10)) : newest {
                items.append(.chat(id: chat.id, place: "recent:" + chat.id, showsFolder: grouped))
            }
        }
        let scheduled = RemoteChat.scheduled(in: newest)
        if !scheduled.isEmpty {
            let open = !collapsed.contains(scheduledKey)
            items.append(.scheduled(open: open))
            if open {
                items += scheduled.map { .chat(id: $0.id, place: "scheduled:" + $0.id, showsFolder: true) }
            }
        }
        guard grouped else { return items }
        items.append(.section("Workspaces"))
        var order: [String] = [], members: [String: [RemoteChat]] = [:]
        for chat in newest {
            let key = chat.folder ?? otherKey
            if members[key] == nil { order.append(key) }
            members[key, default: []].append(chat)
        }
        // Folders in the order their newest chat moved; chats without one last.
        if let other = order.firstIndex(of: otherKey) { order.append(order.remove(at: other)) }
        let names = Dictionary(grouping: order.filter { $0 != otherKey }, by: folderLabel)
        for key in order {
            let open = !collapsed.contains(key)
            let label = key == otherKey ? "Other chats" : folderLabel(key)
            let shared = key != otherKey && (names[label]?.count ?? 0) > 1
            items.append(.workspace(path: key, label: label, detail: shared ? key : "", open: open))
            if open {
                for chat in members[key] ?? [] { items.append(.chat(id: chat.id, place: "workspace:" + key + ":" + chat.id, showsFolder: false)) }
            }
        }
        return items
    }

    /// "BF2-Rework · Claude Opus 5.5" in Recents, the model alone under its folder.
    static func detail(_ chat: RemoteChat, showsFolder: Bool) -> String {
        let parts = [showsFolder ? chat.folder.map(folderLabel) : nil, chat.displayModel, chat.standing]
        return parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// "now", "5m", "22h", "2d", as the Mac's rail writes a chat's age: since
    /// the user's last message, the time the rail is ordered by.
    static func age(_ chat: RemoteChat, now: Date = Date()) -> String? {
        chat.listTime.map { ChatRailTime.short(Date(timeIntervalSince1970: $0), now: now) }
    }
}

/// The Mac's chats as its own rail lists them (ChatWorkspaceRail): New chat
/// and Search, Recents with where each chat works, and Workspaces, each
/// folder's chats under it. A row is the provider's mark, the title, "folder ·
/// model · age" and one mark for a wait, a run, a failure or a reply not yet
/// read. The selected chat carries its model's accent down its leading edge.
final class SidebarView: FillView, NSTableViewDataSource, NSTableViewDelegate {
    struct Row: Equatable {
        var chat: RemoteChat
        var brand: Presentation
        var unseen: Bool
        var selected: Bool
    }

    var onSelect: ((String) -> Void)?
    var onSchedule: ((String) -> Void)?
    var onConnection: (() -> Void)?
    /// New chat, in a folder or (nil) the one on screen.
    var onNewChat: ((String?) -> Void)?
    /// The Code / Tasks switch was used: true for Tasks.
    var onMode: ((Bool) -> Void)?
    /// The menu for a chat's row, as the Mac's rail offers it; nil for no menu.
    var chatMenu: ((String) -> NSMenu?)?
    /// A chat's row drags onto a chat pane while the Mac can split chats.
    var canDragChats = false

    /// Room at the top for the window's traffic lights.
    static let chromeTop: CGFloat = 38

    private let backdrop = GlassBackdrop(.pane)
    /// Code / Tasks, at the rail's head while the Mac has Tasks.
    let modes = ModeSwitch()
    private let newChat = RailAction(symbol: "square.and.pencil", title: "New chat", hint: "⌘N")
    private let searchRow = RailAction(symbol: "magnifyingglass", title: "Search", hint: "⇧⌘F")
    private let searchField = RailSearchField()
    private let footer = ConnectionButton()
    private let table = ChatTable()
    private let scroll = PaneScrollView()
    private(set) var items: [Rail.Item] = []
    private var rows: [String: Row] = [:]
    private var chats: [RemoteChat] = []
    private var selected: String?
    private var models: [RemoteValue] = []
    private var connected = false
    private var collapsed: Set<String> = []
    private(set) var searching = false
    /// Chats that were running at the last refresh, and those that finished
    /// since without being looked at.
    private var wasRunning = Set<String>(), unseen = Set<String>()

    init() {
        super.init(Theme.pane)
        backdrop.install(in: self)
        newChat.onPress = { [weak self] in self?.onNewChat?(nil) }
        searchRow.onPress = { [weak self] in self?.beginSearch() }
        searchField.onChange = { [weak self] _ in self?.reload() }
        searchField.onClose = { [weak self] in self?.endSearch() }
        searchField.isHidden = true
        footer.target = self
        footer.action = #selector(connection(_:))
        modes.isHidden = true
        modes.onChange = { [weak self] in self?.onMode?($0) }
        [modes, newChat, searchRow, searchField, footer].forEach(addSubview)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("rail"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.focusRingType = .none
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.menuForRow = { [weak self] index in self?.menu(forRow: index) }
        table.action = #selector(clicked(_:))
        table.setAccessibilityLabel("Chats")
        // A chat's row drags onto a chat pane, as on the Mac: never out of the app.
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
    }
    required init?(coder: NSCoder) { nil }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        let width = bounds.width
        backdrop.frame = bounds
        var y = Self.chromeTop
        if !modes.isHidden {
            modes.frame = NSRect(x: 12, y: y, width: width - 24, height: 24)
            y += 32
        }
        newChat.frame = NSRect(x: 6, y: y, width: width - 12, height: 30)
        y += 32
        searchRow.frame = NSRect(x: 6, y: y, width: width - 12, height: 30)
        searchField.frame = searchRow.frame
        y += 32
        let foot: CGFloat = 60
        footer.frame = NSRect(x: 8, y: bounds.height - foot + 8, width: width - 16, height: 44)
        scroll.frame = NSRect(x: 0, y: y + 2, width: width, height: max(0, bounds.height - foot - y - 2))
    }

    /// Shows or hides the Code / Tasks switch: only a Mac with Tasks has one.
    func showModes(_ shown: Bool) {
        guard modes.isHidden == shown else { return }
        modes.isHidden = !shown
        modes.tasks = false
        resizeSubviews(withOldSize: bounds.size)
    }

    func update(chats: [RemoteChat], selected: String?, models: [RemoteValue], connection: ConnectionSummary) {
        footer.summary = connection
        connected = connection.tone == .connected
        newChat.isEnabled = connected
        let running = Set(chats.filter(\.running).map(\.id))
        unseen.formUnion(wasRunning.subtracting(running))
        unseen.formIntersection(Set(chats.map(\.id)))
        if let selected { unseen.remove(selected) }
        wasRunning = running
        // Opening a chat opens its folder, as the Mac's rail does.
        if let selected, selected != self.selected, let folder = chats.first(where: { $0.id == selected })?.folder {
            collapsed.remove(folder)
        }
        self.chats = chats
        self.selected = selected
        self.models = models
        reload()
    }

    /// Lists the rail again; rows whose look did not change are left alone.
    private func reload() {
        var next: [String: Row] = [:]
        for chat in chats {
            next[chat.id] = Row(chat: chat, brand: Branding.presentation(route: chat.route ?? "", label: chat.displayModel, models: models),
                                unseen: unseen.contains(chat.id), selected: chat.id == selected)
        }
        let listed = Rail.items(chats, collapsed: collapsed, search: searching ? searchField.text : "", connected: connected)
        let oldItems = items, oldRows = rows
        items = listed
        rows = next
        if oldItems == listed {
            for (index, item) in listed.enumerated() {
                guard case .chat(let id, _, _) = item, oldRows[id] != next[id] else { continue }
                (table.view(atColumn: 0, row: index, makeIfNecessary: false) as? RailCell)?.show(item, row: next[id])
                table.rowView(atRow: index, makeIfNecessary: false)?.needsDisplay = true
            }
        } else {
            table.reloadData()
        }
    }

    // MARK: Search

    @objc func beginSearch() {
        searching = true
        searchRow.isHidden = true
        searchField.isHidden = false
        searchField.focus()
        reload()
    }

    private func endSearch() {
        searching = false
        searchField.text = ""
        searchField.isHidden = true
        searchRow.isHidden = false
        window?.makeFirstResponder(nil)
        reload()
    }

    // MARK: Table

    @objc private func connection(_ sender: Any?) { onConnection?() }

    /// A right click on a chat's row: the owner's menu for that chat. Folder
    /// headings and notes have none.
    fileprivate func menu(forRow index: Int) -> NSMenu? {
        guard items.indices.contains(index), case .chat(let id, _, _) = items[index] else { return nil }
        return chatMenu?(id)
    }
    @objc private func scrolled(_ note: Notification) { table.trackHover() }

    @objc private func clicked(_ sender: Any?) {
        let index = table.clickedRow
        guard items.indices.contains(index) else { return }
        switch items[index] {
        case .chat(let id, let place, _):
            let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? RailCell
            let point = window?.mouseLocationOutsideOfEventStream
            let hitClock = point.map { p in cell.map { $0.clockHit.contains($0.convert(p, from: nil)) } ?? false } ?? false
            if place.hasPrefix("scheduled:") || hitClock { onSchedule?(id) } else { onSelect?(id) }
            if searching { endSearch() }
        case .scheduled: toggle(Rail.scheduledKey)
        case .recents:
            toggle(Rail.recentsKey)
        case .workspace(let path, _, _, _):
            let point = table.convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
            let row = table.rect(ofRow: index)
            if point.x > row.maxX - 31, path != Rail.otherKey { onNewChat?(path) } else { toggle(path) }
        default: break
        }
    }

    private func toggle(_ key: String) {
        if !collapsed.insert(key).inserted { collapsed.remove(key) }
        reload()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    /// Dragging a chat's row: the chat, for a pane to open beside itself or
    /// in its place (PaneDrops.swift). Headings and notes stay put.
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard canDragChats, items.indices.contains(row), case .chat(let id, _, _) = items[row] else { return nil }
        return ChatDrag.item(id)
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard items.indices.contains(row) else { return 30 }
        switch items[row] {
        case .recents, .scheduled: return 30
        case .section: return 34
        case .workspace(_, _, let detail, _): return detail.isEmpty ? 32 : 44
        case .chat: return 46
        case .note: return 30
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("rail")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? RailCell ?? RailCell()
        cell.identifier = identifier
        let item = items[row]
        if case .chat(let id, _, _) = item { cell.show(item, row: rows[id]) } else { cell.show(item, row: nil) }
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("railRow")
        let view = tableView.makeView(withIdentifier: identifier, owner: nil) as? RailRowView ?? RailRowView()
        view.identifier = identifier
        view.item = items[row]
        if case .chat(let id, _, _) = items[row] { view.row = rows[id] } else { view.row = nil }
        return view
    }

    // MARK: Test access

    /// The rail as listed: one line per item, for tests.
    var listed: [String] {
        items.map { item in
            switch item {
            case .scheduled(let open): return "Scheduled" + (open ? "" : " (folded)")
            case .recents(let open): return "Recents" + (open ? "" : " (folded)")
            case .section(let title): return "# " + title
            case .workspace(_, let label, _, let open): return "> " + label + (open ? "" : " (folded)")
            case .chat(let id, _, let showsFolder):
                guard let chat = rows[id]?.chat else { return id }
                return chat.title + " | " + Rail.detail(chat, showsFolder: showsFolder)
            case .note(let text): return "~ " + text
            }
        }
    }
    func click(row index: Int, onPlus: Bool = false) {
        guard items.indices.contains(index) else { return }
        switch items[index] {
        case .chat(let id, _, _): onSelect?(id)
        case .scheduled: toggle(Rail.scheduledKey)
        case .recents: toggle(Rail.recentsKey)
        case .workspace(let path, _, _, _): if onPlus { onNewChat?(path) } else { toggle(path) }
        default: break
        }
    }
    func search(_ text: String) {
        if !searching { beginSearch() }
        searchField.text = text
        reload()
    }
}

/// The table, which also says which row the pointer is over. One tracking
/// area on the table is told apart by row; a tracking area per row goes stale
/// when rows scroll under a still pointer.
private final class ChatTable: NSTableView {
    private var hovered = -1
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) { trackHover() }
    override func mouseEntered(with event: NSEvent) { trackHover() }
    override func mouseExited(with event: NSEvent) { setHovered(-1) }

    /// The menu of the row under a right click (or Control-click), if it has one.
    var menuForRow: ((Int) -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        return index >= 0 ? menuForRow?(index) : nil
    }

    /// Nothing under the rows: the pane, or its glass, shows.
    override func drawBackground(inClipRect clipRect: NSRect) {}

    func trackHover() {
        guard let window, window.isKeyWindow else { setHovered(-1); return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHovered(visibleRect.contains(point) ? row(at: point) : -1)
    }

    private func setHovered(_ next: Int) {
        guard next != hovered else { return }
        if (0..<numberOfRows).contains(hovered) {
            (rowView(atRow: hovered, makeIfNecessary: false) as? RailRowView)?.hovered = false
        }
        hovered = next
        if (0..<numberOfRows).contains(next) {
            (rowView(atRow: next, makeIfNecessary: false) as? RailRowView)?.hovered = true
        }
    }

    /// Rows are reused, so a reload must not leave a hover on whatever row took the view.
    override func reloadData() {
        setHovered(-1)
        super.reloadData()
    }
}

/// A row's backdrop: nothing, a hover wash, or for the open chat the
/// selection with its model's accent down the leading edge.
private final class RailRowView: NSTableRowView {
    var item: Rail.Item? { didSet { if item != oldValue { needsDisplay = true } } }
    var row: SidebarView.Row? { didSet { if row != oldValue { needsDisplay = true } } }
    var hovered = false {
        didSet {
            guard hovered != oldValue else { return }
            needsDisplay = true
            subviews.compactMap { $0 as? RailCell }.forEach { $0.hovered = hovered }
        }
    }

    override var isOpaque: Bool { false }
    override var isEmphasized: Bool { get { false } set {} }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    private var plate: NSBezierPath {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 0), xRadius: Theme.Radius.row, yRadius: Theme.Radius.row)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard case .chat = item else { return }
        if let row, row.selected {
            Theme.Pane.selection.setFill()
            plate.fill()
            row.chat.providerAccent.setFill()
            NSBezierPath(roundedRect: NSRect(x: 10, y: 8, width: 2, height: bounds.height - 16), xRadius: 1, yRadius: 1).fill()
        } else if hovered {
            Theme.Pane.raised.setFill()
            plate.fill()
        }
    }
    override func drawSelection(in dirtyRect: NSRect) {}
}

/// One item of the rail, drawn rather than assembled from controls: a long
/// list scrolls on the old Mac without a layout pass per row.
private final class RailCell: NSView {
    private(set) var item: Rail.Item?
    private(set) var row: SidebarView.Row?
    private(set) var clockHit = NSRect.zero
    var hovered = false { didSet { if hovered != oldValue, case .workspace = item { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? {
        switch item { case .chat, .recents, .scheduled, .workspace: return .button; default: return .staticText }
    }

    func show(_ item: Rail.Item, row: SidebarView.Row?) {
        guard item != self.item || row != self.row else { return }
        self.item = item
        self.row = row
        clockHit = .zero
        let spins = row.map { $0.chat.running && !$0.chat.waiting } ?? false
        if spins { Spinner.shared.add(self) { [weak self] in self?.markRect ?? .zero } } else { Spinner.shared.remove(self) }
        switch item {
        case .chat(_, _, let showsFolder):
            setAccessibilityLabel(row.map { row in
                [row.chat.title, Rail.detail(row.chat, showsFolder: showsFolder), row.chat.running ? "Working" : nil,
                 Rail.scheduledLabel(row.chat), row.selected ? "Selected" : nil].compactMap { $0 }.joined(separator: ", ")
            })
        case .scheduled(let open): setAccessibilityLabel("Scheduled, " + (open ? "expanded" : "collapsed"))
        case .recents(let open): setAccessibilityLabel("Recents, " + (open ? "expanded" : "collapsed"))
        case .section(let title): setAccessibilityLabel(title)
        case .workspace(_, let label, _, let open): setAccessibilityLabel(label + ", " + (open ? "expanded" : "collapsed"))
        case .note(let text): setAccessibilityLabel(text)
        }
        needsDisplay = true
    }

    /// Where the trailing state mark sits: beside the title.
    private var markRect: NSRect { NSRect(x: bounds.maxX - 28, y: 6.5, width: 15, height: 15) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { Spinner.shared.remove(self) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let item else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        func text(_ string: String, _ font: NSFont, _ color: NSColor, _ rect: NSRect) {
            NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
                .draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        switch item {
        case .scheduled(let open), .recents(let open):
            text(item == .scheduled(open: open) ? "Scheduled" : "Recents", Theme.font(11, .semibold), Theme.secondaryInk, NSRect(x: 18, y: 12, width: bounds.width - 60, height: 15))
            glyph(open ? "chevron.down" : "chevron.right", size: 8, weight: .semibold, color: Theme.secondaryInk.withAlphaComponent(0.42),
                  center: NSPoint(x: bounds.maxX - 20, y: 19.5))
        case .section(let title):
            text(title, Theme.font(11, .semibold), Theme.secondaryInk, NSRect(x: 18, y: 15, width: bounds.width - 30, height: 15))
        case .workspace(_, let label, let detail, let open):
            glyph(open ? "chevron.down" : "chevron.right", size: 8.5, weight: .semibold, color: Theme.secondaryInk,
                  center: NSPoint(x: 26, y: 19))
            glyph("folder", size: 13, weight: .medium, color: Theme.secondaryInk, center: NSPoint(x: 44, y: 18))
            text(label, Theme.font(13, .semibold), Theme.ink, NSRect(x: 56, y: 10, width: bounds.width - 56 - 34, height: 18))
            if !detail.isEmpty {
                let middle = NSMutableParagraphStyle()
                middle.lineBreakMode = .byTruncatingMiddle
                NSAttributedString(string: detail, attributes: [.font: Theme.font(10), .foregroundColor: Theme.secondaryInk, .paragraphStyle: middle])
                    .draw(with: NSRect(x: 42, y: 27, width: bounds.width - 42 - 34, height: 13), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
            if case .workspace(let path, _, _, _) = item, path != Rail.otherKey {
                glyph("plus", size: 11, weight: .medium, color: hovered ? Theme.ink : Theme.secondaryInk.withAlphaComponent(0.55),
                      center: NSPoint(x: bounds.maxX - 20, y: 19))
            }
        case .note(let note):
            text(note, Theme.font(11), Theme.secondaryInk, NSRect(x: 42, y: 7, width: bounds.width - 54, height: 15))
        case .chat(_, _, let showsFolder):
            guard let row else { return }
            drawChat(row, showsFolder: showsFolder, style: style)
        }
    }

    private func drawChat(_ row: SidebarView.Row, showsFolder: Bool, style: NSParagraphStyle) {
        let chat = row.chat
        ProviderMark.draw(row.brand, in: NSRect(x: 18, y: 7, width: 16, height: 16))
        // The mark's place stays beside the title whether or not there is one,
        // so a title does not reflow as a chat starts and stops.
        if chat.waiting {
            image(Symbols.tinted("hand.raised.fill", size: 11, color: Theme.approvalManual), in: markRect)
        } else if chat.running {
            Spinner.draw(in: markRect.insetBy(dx: 0.5, dy: 0.5), color: chat.providerAccent)
        } else if chat.status == "error" {
            image(Symbols.tinted("exclamationmark.triangle.fill", size: 11, color: Theme.failure), in: markRect)
        } else if row.unseen {
            chat.providerAccent.setFill()
            NSBezierPath(ovalIn: NSRect(x: markRect.midX - 3.5, y: markRect.midY - 3.5, width: 7, height: 7)).fill()
        }
        let left: CGFloat = 42, titleRight = markRect.minX - 6
        NSAttributedString(string: chat.title.isEmpty ? "New chat" : chat.title,
                           attributes: [.font: Theme.font(13, .medium), .foregroundColor: Theme.ink, .paragraphStyle: style])
            .draw(with: NSRect(x: left, y: 6, width: titleRight - left, height: 17), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])

        // The age never gives way: the folder and model truncate before it.
        let detailFont = Theme.font(11)
        var trailing = ""
        if let age = Rail.age(chat) { trailing = " · " + age }
        var trailingWidth = (trailing as NSString).size(withAttributes: [.font: detailFont]).width.rounded(.up)
        let right = bounds.maxX - 12
        var clock: NSImage?
        if let count = chat.scheduledCount, count > 0 {
            clock = Symbols.tinted("clock", size: 9.5, weight: .medium, color: Theme.secondaryInk)
            trailingWidth += 6 + (clock?.size.width ?? 0) + (count > 1 ? (" \(count)" as NSString).size(withAttributes: [.font: detailFont]).width : 0)
        }
        let detailRight = max(left + 20, right - trailingWidth)
        NSAttributedString(string: Rail.detail(chat, showsFolder: showsFolder),
                           attributes: [.font: detailFont, .foregroundColor: Theme.secondaryInk, .paragraphStyle: style])
            .draw(with: NSRect(x: left, y: 25, width: detailRight - left, height: 15), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        let detailWidth = min(detailRight - left, (Rail.detail(chat, showsFolder: showsFolder) as NSString).size(withAttributes: [.font: detailFont]).width.rounded(.up))
        var x = left + detailWidth
        if !trailing.isEmpty {
            NSAttributedString(string: trailing, attributes: [.font: detailFont, .foregroundColor: Theme.secondaryInk]).draw(at: NSPoint(x: x, y: 25))
            x += (trailing as NSString).size(withAttributes: [.font: detailFont]).width
        }
        if let clock, let count = chat.scheduledCount {
            x += 6
            clockHit = NSRect(x: x - 3, y: 20, width: bounds.width - x + 3, height: 22)
            image(clock, in: NSRect(x: x, y: 26, width: clock.size.width, height: 13))
            x += clock.size.width
            if count > 1 {
                NSAttributedString(string: " \(count)", attributes: [.font: detailFont, .foregroundColor: Theme.secondaryInk]).draw(at: NSPoint(x: x, y: 25))
            }
        }
    }

    private func glyph(_ name: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, center: NSPoint) {
        let image = Symbols.tinted(name, size: size, weight: weight, color: color)
        self.image(image, in: NSRect(x: center.x - image.size.width / 2, y: center.y - image.size.height / 2, width: image.size.width, height: image.size.height))
    }

    private func image(_ image: NSImage, in rect: NSRect) {
        let target = NSRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2, width: image.size.width, height: image.size.height)
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// New chat and Search: a glyph in the rows' mark column, the name, and the
/// shortcut as a quiet hint, on a wash under the pointer.
final class RailAction: NSControl {
    var onPress: (() -> Void)?
    private let symbol: String, title: String, hint: String
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(symbol: String, title: String, hint: String) {
        self.symbol = symbol; self.title = title; self.hint = hint
        super.init(frame: .zero)
        toolTip = title + " (" + hint + ")"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override func accessibilityPerformPress() -> Bool { press(); return true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { press() }
    }
    private func press() { if isEnabled { onPress?() } }

    override func draw(_ dirtyRect: NSRect) {
        if hovered, isEnabled {
            Theme.Pane.raised.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
        }
        let ink = isEnabled ? Theme.ink : Theme.tertiaryInk
        let image = Symbols.tinted(symbol, size: 12.5, color: Theme.secondaryInk)
        image.draw(in: NSRect(x: 12 + (16 - image.size.width) / 2, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.5, respectFlipped: true, hints: nil)
        let font = Theme.font(13)
        NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: ink]).draw(at: NSPoint(x: 36, y: (bounds.height - 16) / 2))
        let hintFont = Theme.font(11)
        let size = (hint as NSString).size(withAttributes: [.font: hintFont])
        NSAttributedString(string: hint, attributes: [.font: hintFont, .foregroundColor: Theme.secondaryInk.withAlphaComponent(0.7)])
            .draw(at: NSPoint(x: bounds.maxX - 8 - size.width, y: (bounds.height - size.height) / 2))
    }
}

/// The Search row turned into its field, in the same place: a quiet well, the
/// glass, the words, and a close button. Escape closes it.
private final class RailSearchField: NSView, NSTextFieldDelegate {
    var onChange: ((String) -> Void)?
    var onClose: (() -> Void)?
    private let field = NSTextField()
    private var close: GlyphButton!

    var text: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        close = GlyphButton("xmark", size: 9.5, weight: .semibold, side: 20, label: "Close search", target: self, action: #selector(closeSearch(_:)))
        close.translatesAutoresizingMaskIntoConstraints = true
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Theme.font(13)
        field.textColor = Theme.ink
        field.placeholderAttributedString = NSAttributedString(string: "Search chats", attributes: [.font: Theme.font(13), .foregroundColor: Theme.secondaryInk])
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.setAccessibilityLabel("Search chats")
        addSubview(field)
        addSubview(close)
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        field.frame = NSRect(x: 36, y: (bounds.height - 18) / 2, width: max(0, bounds.width - 36 - 30), height: 18)
        close.frame = NSRect(x: bounds.maxX - 26, y: (bounds.height - 20) / 2, width: 20, height: 20)
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.Pane.raised.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
        let image = Symbols.tinted("magnifyingglass", size: 12.5, color: Theme.secondaryInk)
        image.draw(in: NSRect(x: 12 + (16 - image.size.width) / 2, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    func focus() { window?.makeFirstResponder(field) }

    func controlTextDidChange(_ obj: Notification) { onChange?(field.stringValue) }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        onClose?()
        return true
    }
    @objc private func closeSearch(_ sender: Any?) { onClose?() }
}

/// The button at the foot of the rail: how the link to the Mac stands. It
/// opens the connection sheet.
final class ConnectionButton: NSButton {
    var summary = ConnectionSummary() {
        didSet {
            guard summary != oldValue else { return }
            setAccessibilityLabel("Connection: " + summary.title + (summary.detail.isEmpty ? "" : ", " + summary.detail))
            needsDisplay = true
        }
    }
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        toolTip = "Connection to your Mac"
        setAccessibilityLabel("Connection: Offline")
    }
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        if hovered || isHighlighted {
            (isHighlighted ? Theme.Pane.selection : Theme.Pane.raised).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
        }
        let tone: NSColor
        switch summary.tone { case .connected: tone = Theme.added; case .connecting: tone = Theme.contextWarn; case .offline: tone = Theme.tertiaryInk }
        tone.setFill()
        NSBezierPath(ovalIn: NSRect(x: 13, y: bounds.midY - 3.5, width: 7, height: 7)).fill()

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        let width = bounds.width - 32 - 26
        let single = summary.detail.isEmpty
        let flipped = isFlipped
        let titleY = single ? bounds.midY - 8 : (flipped ? 6 : bounds.height - 22)
        NSAttributedString(string: summary.title, attributes: [.font: Theme.font(12.5, .medium), .foregroundColor: Theme.ink, .paragraphStyle: style])
            .draw(with: NSRect(x: 30, y: titleY, width: width, height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if !single {
            NSAttributedString(string: summary.detail, attributes: [.font: Theme.font(11), .foregroundColor: Theme.secondaryInk, .paragraphStyle: style])
                .draw(with: NSRect(x: 30, y: flipped ? 23 : 7, width: width, height: 14), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        let chevron = Symbols.tinted("chevron.right", size: 9, weight: .semibold, color: Theme.tertiaryInk)
        chevron.draw(in: NSRect(x: bounds.maxX - 12 - chevron.size.width, y: bounds.midY - chevron.size.height / 2,
                                width: chevron.size.width, height: chevron.size.height),
                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// A menu item's action as a closure. The item keeps it alive, since an
/// NSMenuItem holds its target weakly.
final class RailMenuAction: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire(_ sender: Any?) { run() }
}

extension Rail {
    /// The clock's words: how many are banked and, without a next time,
    /// whether the rest wait on work or failed.
    static func scheduledLabel(_ chat: RemoteChat) -> String? {
        guard let count = chat.scheduledCount, count > 0 else { return nil }
        if chat.scheduledNext != nil { return "\(count) scheduled" }
        return "\(count) scheduled, " + ((chat.scheduledAfter ?? 0) > 0 ? "waiting on work" : "failed")
    }
}
