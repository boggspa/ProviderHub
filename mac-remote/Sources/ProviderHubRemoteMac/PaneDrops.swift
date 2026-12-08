import AppKit

// A chat dragged from the rail onto a chat pane, as the Mac's split workspace
// takes one (ChatSplitWorkspace.swift): near an edge it opens beside or under
// that pane, in the middle it takes the pane's place. The zone maths and the
// half-pane preview are the Mac's (ChatPaneDropGeometry).

/// What a dragged chat carries: its ID, under a type only chat panes take, so
/// no text view reads it as words to paste.
enum ChatDrag {
    static let type = NSPasteboard.PasteboardType("com.mistralbridge.providerhub.remote.chat")

    static func item(_ chat: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(chat, forType: type)
        return item
    }

    static func chat(_ pasteboard: NSPasteboard) -> String? {
        guard let chat = pasteboard.string(forType: type), !chat.isEmpty, chat.count <= 128 else { return nil }
        return chat
    }
}

/// Where on a pane a chat lands.
enum PaneDropZone: Equatable {
    case left, right, top, bottom, center

    /// Beside the pane (true) or above or below it (false); nil for the middle.
    var sideBySide: Bool? {
        switch self {
        case .left, .right: return true
        case .top, .bottom: return false
        case .center: return nil
        }
    }
    /// The new pane comes first: dropped on the left or top edge.
    var before: Bool { self == .left || self == .top }

    /// The zone under `point`, measured from the top-left of a pane of `size`:
    /// within a quarter of the pane (at most 120 points) of an edge, the
    /// nearest edge `allowed` takes; otherwise, and when none is allowed, the middle.
    static func at(_ point: NSPoint, in size: NSSize, allowed: (PaneDropZone) -> Bool) -> PaneDropZone {
        guard size.width > 0, size.height > 0 else { return .center }
        let x = min(120, size.width / 4), y = min(120, size.height / 4)
        let edges: [(zone: PaneDropZone, distance: CGFloat)] = [
            (.left, point.x / x), (.right, (size.width - point.x) / x),
            (.top, point.y / y), (.bottom, (size.height - point.y) / y),
        ]
        return edges.filter { $0.distance < 1 }.sorted { $0.distance < $1.distance }
            .first { allowed($0.zone) }?.zone ?? .center
    }

    /// The part of the pane the preview fills, in a flipped pane's coordinates.
    func preview(in bounds: NSRect) -> NSRect {
        switch self {
        case .left: return NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width / 2, height: bounds.height)
        case .right: return NSRect(x: bounds.midX, y: bounds.minY, width: bounds.width / 2, height: bounds.height)
        case .top: return NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height / 2)
        case .bottom: return NSRect(x: bounds.minX, y: bounds.midY, width: bounds.width, height: bounds.height / 2)
        case .center: return bounds
        }
    }
}

/// The preview over a pane while a chat is dragged across it: the half it
/// would take, or all of it, in the Mac's translucent blue. It never takes a
/// click; drawn once per move, it costs nothing between drags.
final class PaneDropOverlay: NSView {
    var zone: PaneDropZone? { didSet { if zone != oldValue { isHidden = zone == nil; needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let zone else { return }
        let rect = zone.preview(in: bounds).insetBy(dx: 3, dy: 3)
        let shape = NSBezierPath(roundedRect: rect, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row)
        NSColor.systemBlue.withAlphaComponent(0.22).setFill()
        shape.fill()
        shape.lineWidth = 1.5
        NSColor.systemBlue.withAlphaComponent(0.55).setStroke()
        shape.stroke()
    }
}
