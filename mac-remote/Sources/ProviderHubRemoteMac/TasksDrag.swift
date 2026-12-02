import AppKit
import ProviderHubRemoteCore

// Dragging tasks, as the Mac's board does: an Inbox task onto a Team's card
// or one of its lanes gives it to that Team (`give`, for that member); a
// Team's task onto another of its lanes reassigns it (`assign`, or the
// inspector's `changeTeamTask`). A task never moves between Teams.

/// What a dragged task carries: which task, whose it is, and who holds it.
struct TaskDrag: Equatable {
    static let type = NSPasteboard.PasteboardType("com.mistralbridge.providerhub.remote.task")

    var task: String
    /// The Team's chat; nil for an Inbox task.
    var team: String?
    /// The member holding it, "" when unassigned or in the Inbox.
    var owner: String

    init(task: String, team: String?, owner: String) { self.task = task; self.team = team; self.owner = owner }

    /// An Inbox task.
    init(inbox task: RemoteTaskItem) { self.init(task: task.id, team: nil, owner: "") }
    /// A Team's task.
    init(_ task: RemoteTaskItem, team: String) { self.init(task: task.id, team: team, owner: task.owner) }

    var string: String { [task, team ?? "", owner].joined(separator: "\n") }

    init?(string: String) {
        let parts = string.components(separatedBy: "\n")
        guard parts.count == 3, !parts[0].isEmpty else { return nil }
        self.init(task: parts[0], team: parts[1].isEmpty ? nil : parts[1], owner: parts[2])
    }

    init?(_ pasteboard: NSPasteboard) {
        guard let string = pasteboard.string(forType: Self.type) else { return nil }
        self.init(string: string)
    }

    var item: NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(string, forType: Self.type)
        return item
    }

    /// Starts dragging from `view`, showing `rect` of it under the pointer.
    func begin(from view: NSView & NSDraggingSource, rect: NSRect, event: NSEvent) {
        let image = NSImage(size: rect.size)
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: rect) {
            view.cacheDisplay(in: rect, to: bitmap)
            image.addRepresentation(bitmap)
        }
        let dragging = NSDraggingItem(pasteboardWriter: item)
        dragging.setDraggingFrame(rect, contents: image)
        view.beginDraggingSession(with: [dragging], event: event, source: view)
    }
}

/// A view's side of a drop: whether it takes a task, the highlight while one
/// is over it, and what it does with it.
final class TaskDropState {
    /// Whether this target takes the task; nil takes none.
    var accepts: ((TaskDrag) -> Bool)?
    var onDrop: ((TaskDrag) -> Void)?
    private(set) var hovering = false { didSet { if hovering != oldValue { view?.needsDisplay = true } } }
    private weak var view: NSView?

    init(_ view: NSView) {
        self.view = view
        view.registerForDraggedTypes([TaskDrag.type])
    }

    func entered(_ info: NSDraggingInfo) -> NSDragOperation {
        guard let drag = TaskDrag(info.draggingPasteboard), accepts?(drag) == true else { hovering = false; return [] }
        hovering = true
        return .move
    }
    func exited() { hovering = false }

    func perform(_ info: NSDraggingInfo) -> Bool {
        hovering = false
        guard let drag = TaskDrag(info.draggingPasteboard) else { return false }
        return accept(drag)
    }

    /// Takes a task as a drop would; false when this target does not take it.
    @discardableResult
    func accept(_ drag: TaskDrag) -> Bool {
        guard accepts?(drag) == true else { return false }
        onDrop?(drag)
        return true
    }

    /// The accent ring a target draws while a task it takes is over it.
    func drawRing(in rect: NSRect, radius: CGFloat) {
        guard hovering else { return }
        let ring = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: radius, yRadius: radius)
        ring.lineWidth = 2
        NSColor.controlAccentColor.setStroke()
        ring.stroke()
        NSColor.controlAccentColor.withAlphaComponent(0.06).setFill()
        ring.fill()
    }
}
