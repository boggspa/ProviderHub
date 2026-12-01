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
}

/// How the link to the Mac stands, for the button above the chat list.
struct ConnectionSummary: Equatable {
    enum Tone { case connected, connecting, offline }
    var tone = Tone.offline
    var title = "Offline"
    var detail = ""
}

/// The Mac's chats as its own rail lists them: the provider's mark, the title,
/// the model and how the chat stands, and one mark for a run, a wait, a
/// failure or a reply that has not been read.
final class SidebarView: FillView, NSTableViewDataSource, NSTableViewDelegate {
    struct Row: Equatable {
        var chat: RemoteChat
        var brand: Presentation
        var unseen: Bool
    }

    var onSelect: ((String) -> Void)?
    var onConnection: (() -> Void)?

    private let header = ConnectionButton()
    private let caption = Make.label("Recents", Theme.font(11, .semibold), Theme.secondaryInk)
    private let empty = Make.label("", Theme.font(12), Theme.tertiaryInk, lines: 0)
    private let table = ChatTable()
    private let scroll = NSScrollView()
    private var rows: [Row] = []
    private var updating = false
    /// Chats that were running at the last refresh, and those that finished
    /// since without being looked at.
    private var wasRunning = Set<String>(), unseen = Set<String>()

    init() {
        super.init(Theme.surface)
        header.target = self
        header.action = #selector(connection(_:))
        addSubview(header)
        addSubview(caption)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("chat"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 46
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = Theme.surface
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.focusRingType = .none
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Chats")

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.surface
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        empty.alignment = .center
        addSubview(empty)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            header.heightAnchor.constraint(equalToConstant: 44),
            caption.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            caption.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            caption.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            scroll.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            empty.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 28),
            empty.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            empty.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
        ])
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
    }
    required init?(coder: NSCoder) { nil }

    func update(chats: [RemoteChat], selected: String?, models: [RemoteValue], connection: ConnectionSummary) {
        header.summary = connection
        let running = Set(chats.filter(\.running).map(\.id))
        unseen.formUnion(wasRunning.subtracting(running))
        unseen.formIntersection(Set(chats.map(\.id)))
        if let selected { unseen.remove(selected) }
        wasRunning = running

        let next = chats.map { chat in
            Row(chat: chat, brand: Branding.presentation(route: chat.route ?? "", label: chat.displayModel, models: models),
                unseen: unseen.contains(chat.id))
        }
        empty.stringValue = next.isEmpty ? (connection.tone == .connected ? "No chats yet. Start one in Provider Hub on your Mac."
                                                                           : "Your Mac’s chats appear here once it is reachable.") : ""
        empty.isHidden = !next.isEmpty
        let old = rows
        rows = next
        updating = true
        if old.map(\.chat.id) == next.map(\.chat.id) {
            for index in next.indices where next[index] != old[index] {
                (table.view(atColumn: 0, row: index, makeIfNecessary: false) as? ChatCell)?.row = next[index]
                table.rowView(atRow: index, makeIfNecessary: false)?.needsDisplay = true
            }
        } else {
            table.reloadData()
        }
        let index = next.firstIndex { $0.chat.id == selected } ?? -1
        if table.selectedRow != index {
            if index >= 0 { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) } else { table.deselectAll(nil) }
        }
        updating = false
    }

    @objc private func connection(_ sender: Any?) { onConnection?() }
    @objc private func scrolled(_ note: Notification) { table.trackHover() }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("chat")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? ChatCell ?? ChatCell()
        cell.identifier = identifier
        cell.row = rows[row]
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("row")
        let view = tableView.makeView(withIdentifier: identifier, owner: nil) as? ChatRowView ?? ChatRowView()
        view.identifier = identifier
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updating, table.selectedRow >= 0, table.selectedRow < rows.count else { return }
        onSelect?(rows[table.selectedRow].chat.id)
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

    func trackHover() {
        guard let window, window.isKeyWindow else { setHovered(-1); return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHovered(visibleRect.contains(point) ? row(at: point) : -1)
    }

    private func setHovered(_ next: Int) {
        guard next != hovered else { return }
        (rowView(atRow: hovered, makeIfNecessary: false) as? ChatRowView)?.hovered = false
        hovered = next
        (rowView(atRow: next, makeIfNecessary: false) as? ChatRowView)?.hovered = true
    }

    /// Rows are reused, so a reload must not leave a hover on whatever row took the view.
    override func reloadData() {
        setHovered(-1)
        super.reloadData()
    }
}

/// A row's backdrop: nothing, a hover wash, or the rounded selection with the
/// provider's accent down its leading edge.
private final class ChatRowView: NSTableRowView {
    var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }

    override var isOpaque: Bool { true }
    override var isEmphasized: Bool { get { false } set {} }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override var isSelected: Bool { didSet { if isSelected != oldValue { needsDisplay = true } } }

    private var plate: NSBezierPath {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 0), xRadius: Theme.Radius.row, yRadius: Theme.Radius.row)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        Theme.surface.setFill()
        dirtyRect.within(bounds).fill()
        if hovered, !isSelected {
            Theme.raised.setFill()
            plate.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        Theme.selection.setFill()
        plate.fill()
        let accent = (subviews.compactMap { $0 as? ChatCell }.first?.row?.chat.providerAccent) ?? Theme.secondaryInk
        accent.setFill()
        NSBezierPath(roundedRect: NSRect(x: 8, y: 9, width: 2, height: bounds.height - 18), xRadius: 1, yRadius: 1).fill()
    }
}

/// One chat, drawn rather than assembled from controls: a list of these
/// scrolls on the old Mac without a layout pass per row.
private final class ChatCell: NSView {
    var row: SidebarView.Row? {
        didSet {
            guard row != oldValue else { return }
            let spins = row.map { $0.chat.running && !$0.chat.waiting } ?? false
            if spins { Spinner.shared.add(self) { [weak self] in self?.markRect ?? .zero } } else { Spinner.shared.remove(self) }
            setAccessibilityLabel(row.map { row in
                [row.chat.title, row.chat.displayModel, row.chat.standing ?? (row.chat.running ? "Working" : nil)].compactMap { $0 }.joined(separator: ", ")
            })
            needsDisplay = true
        }
    }

    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }

    /// Where the trailing status mark sits.
    private var markRect: NSRect { NSRect(x: bounds.maxX - 34, y: (bounds.height - 14) / 2, width: 14, height: 14) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { Spinner.shared.remove(self) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let row else { return }
        let chat = row.chat
        ProviderMark.draw(row.brand, in: NSRect(x: 19, y: (bounds.height - 17) / 2, width: 17, height: 17))

        var marked = true
        if chat.waiting {
            draw(Symbols.tinted("hand.raised.fill", size: 11, color: Theme.approvalManual))
        } else if chat.running {
            Spinner.draw(in: markRect.insetBy(dx: 0.5, dy: 0.5), color: chat.providerAccent)
        } else if chat.status == "error" {
            draw(Symbols.tinted("exclamationmark.triangle.fill", size: 11, color: Theme.failure))
        } else if row.unseen {
            chat.providerAccent.setFill()
            NSBezierPath(ovalIn: NSRect(x: markRect.midX - 3.5, y: markRect.midY - 3.5, width: 7, height: 7)).fill()
        } else { marked = false }

        let left: CGFloat = 46, right = marked ? markRect.minX - 8 : bounds.maxX - 18
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        NSAttributedString(string: chat.title, attributes: [.font: Theme.font(13, .medium), .foregroundColor: Theme.ink, .paragraphStyle: style])
            .draw(with: NSRect(x: left, y: 6, width: right - left, height: 17), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        let second = [chat.displayModel, chat.standing].compactMap { $0 }.joined(separator: " · ")
        NSAttributedString(string: second, attributes: [.font: Theme.font(11), .foregroundColor: Theme.secondaryInk, .paragraphStyle: style])
            .draw(with: NSRect(x: left, y: 25, width: right - left, height: 15), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func draw(_ image: NSImage) {
        let rect = NSRect(x: markRect.midX - image.size.width / 2, y: markRect.midY - image.size.height / 2,
                          width: image.size.width, height: image.size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// The button above the list: how the link to the Mac stands. It opens the
/// connection sheet.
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
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel("Connection: Offline")
    }
    required init?(coder: NSCoder) { nil }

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
        Theme.surface.setFill()
        bounds.fill()
        if hovered || isHighlighted {
            (isHighlighted ? Theme.selection : Theme.raised).setFill()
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
        NSAttributedString(string: summary.title, attributes: [.font: Theme.font(12.5, .medium), .foregroundColor: Theme.ink, .paragraphStyle: style])
            .draw(with: NSRect(x: 30, y: single ? bounds.midY - 8 : 6, width: width, height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if !single {
            NSAttributedString(string: summary.detail, attributes: [.font: Theme.font(11), .foregroundColor: Theme.secondaryInk, .paragraphStyle: style])
                .draw(with: NSRect(x: 30, y: 23, width: width, height: 14), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        let chevron = Symbols.tinted("chevron.right", size: 9, weight: .semibold, color: Theme.tertiaryInk)
        chevron.draw(in: NSRect(x: bounds.maxX - 12 - chevron.size.width, y: bounds.midY - chevron.size.height / 2,
                                width: chevron.size.width, height: chevron.size.height),
                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}
