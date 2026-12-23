import AppKit
import ProviderHubRemoteCore

// The Tasks board by project, as the Mac's board draws it (ChatTasksProjects
// .swift there): the lines a board of projects adds to its cards. Core works
// out the sections; TasksBoardView lays them out and TasksRail lists them.

/// One line of the board or its rail: a project's header, a fold, an idle or
/// finished chat, or something that waits on the user. Drawn, with one press.
final class BoardLine: NSView {
    enum Kind: Equatable {
        /// A project's header over its rule, with its chevron.
        case project(open: Bool)
        /// The idle and finished work, folded or open.
        case fold(open: Bool)
        case quiet(done: Bool)
        /// What waits on the user, and its project.
        case call(symbol: String)
        /// A project in the rail.
        case rail(symbol: String, selected: Bool, calls: Int)
        /// A plain way on: "9 more".
        case more
    }
    let kind: Kind
    let title: String
    let detail: String
    let trailing: String
    var onPress: (() -> Void)?
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(_ kind: Kind, _ title: String, detail: String = "", trailing: String = "") {
        self.kind = kind; self.title = title; self.detail = detail; self.trailing = trailing
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        var said = [title, detail, trailing]
        if case .rail(_, let selected, let calls) = kind {
            if calls > 0 { said.append(calls == 1 ? "1 needs you" : "\(calls) need you") }
            setAccessibilitySelected(selected)
        }
        setAccessibilityLabel(said.filter { !$0.isEmpty }.joined(separator: ", "))
        switch kind {
        case .project(let open), .fold(let open): setAccessibilityValue(open ? "Expanded" : "Collapsed")
        default: break
        }
        toolTip = title
    }
    required init?(coder: NSCoder) { nil }

    static func height(_ kind: Kind) -> CGFloat {
        switch kind {
        case .project: return 34
        case .call, .rail: return 28
        case .fold, .quiet, .more: return 26
        }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func accessibilityPerformPress() -> Bool { onPress?(); return onPress != nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    // Taken here, so a press on a line never drags the window or its scroll.
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        var selected = false
        if case .rail(_, let on, _) = kind { selected = on }
        if case .project = kind {} else if hovered || selected {
            (selected ? Theme.Pane.selection : Theme.raised).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
        }
        let quiet = Theme.secondaryInk
        var middle = bounds.height / 2, x: CGFloat = 0, right = bounds.width - 10
        func chevron(_ open: Bool, at x: CGFloat) {
            TaskPaint.symbol(open ? "chevron.down" : "chevron.right", size: 8.5, color: quiet, centre: NSPoint(x: x, y: middle))
        }
        func text(_ value: String, _ font: NSFont, _ color: NSColor, limit: CGFloat? = nil) {
            let width = min(TaskText.width(value, font) + 2, limit ?? .greatestFiniteMagnitude, max(0, right - x))
            TaskText.draw(value, font, color, in: NSRect(x: x, y: middle - TaskText.lineHeight(font) / 2, width: width, height: TaskText.lineHeight(font)))
            x += width + 8
        }
        func ending(_ value: String, _ color: NSColor = Theme.secondaryInk) {
            guard !value.isEmpty else { return }
            let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), width = TaskText.width(value, font) + 2
            TaskText.draw(value, font, color, in: NSRect(x: right - width, y: middle - 7, width: width, height: 15))
            right -= width + 8
        }
        switch kind {
        case .project(let open):
            middle = 14
            chevron(open, at: 6)
            x = 20
            text(title, Theme.font(15, .semibold), Theme.ink)
            text(detail, Theme.font(11.5), quiet)
            NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).paint(Theme.hairline)
        case .fold(let open):
            chevron(open, at: 17)
            x = 32
            text(title, Theme.font(11.5), quiet)
        case .quiet(let done):
            TaskPaint.glyph(done ? "completed" : "pending", centre: NSPoint(x: 17, y: middle))
            ending(trailing)
            x = 32
            text(title, Theme.font(12.5), done ? quiet : Theme.ink)
        case .call(let symbol):
            let tone = symbol == "hand.raised.fill" ? Theme.approvalManual : symbol == "exclamationmark.circle" ? Theme.removed : Theme.failure
            TaskPaint.symbol(symbol, size: 11, color: tone, centre: NSPoint(x: 18, y: middle))
            ending(trailing)
            x = 34
            text(title, Theme.font(12.5, .medium), Theme.ink, limit: max(80, (right - x) * 0.6))
            text(detail, Theme.font(12), quiet)
        case .rail(let symbol, let selected, let calls):
            TaskPaint.symbol(symbol, size: 12, color: quiet, centre: NSPoint(x: 20, y: middle))
            ending(trailing)
            if calls > 0 {
                ending("\(calls)", Theme.approvalManual)
                TaskPaint.symbol("hand.raised.fill", size: 9, color: Theme.approvalManual, centre: NSPoint(x: right + 1, y: middle))
                right -= 12
            }
            x = 36
            text(title, Theme.font(13, selected ? .medium : .regular), Theme.ink)
        case .more:
            x = 34
            text(title, Theme.font(11.5), quiet)
        }
    }
}

/// The card behind the lines of what waits on the user.
final class BoardCallPlate: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.Radius.card, yRadius: Theme.Radius.card)
        Theme.card.setFill()
        shape.fill()
        shape.lineWidth = 1
        Theme.approvalManual.withAlphaComponent(0.45).setStroke()
        shape.stroke()
    }
}

extension RemoteTasksBoard {
    /// What the board can be narrowed to: its projects, or from a Mac that
    /// sends none, every folder a Team or chat works in.
    var filters: [RemoteFolder] {
        projects.isEmpty ? folders : sections.map { RemoteFolder(path: $0.id, name: $0.project.name) }
    }
}

extension RemoteTasksBoard.Section {
    /// Everything it holds, for the rail's count.
    var total: Int { live.count + inbox.count + quiet.count }
}

extension RemoteTasksBoard.Card {
    /// The mark of what it waits on the user for.
    var callSymbol: String {
        switch self {
        case .team(let team): return team.state == .failed ? "exclamationmark.triangle.fill" : "hand.raised.fill"
        case .chat(let chat): return chat.asksUser ? "hand.raised.fill" : "exclamationmark.circle"
        }
    }
    var quietDetail: String {
        [progress, updated.map { ChatRailTime.short(Date(timeIntervalSince1970: $0)) } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
