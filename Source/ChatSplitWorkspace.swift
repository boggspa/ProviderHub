import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

extension UTType {
    static let chatPaneChatID = UTType(exportedAs: "com.mistralbridge.providerhub.chat-id")
}

public enum ChatPaneDropZone: Equatable, Sendable { case left, right, top, bottom, center }

public enum ChatPaneDropGeometry {
    public static func zone(at point: CGPoint, in size: CGSize, canDrop: ((ChatPaneDropZone) -> Bool)? = nil) -> ChatPaneDropZone {
        guard size.width > 0, size.height > 0 else { return .center }
        let x = min(120, size.width / 4), y = min(120, size.height / 4)
        let edges: [(zone: ChatPaneDropZone, distance: CGFloat)] = [
            (.left, point.x / x), (.right, (size.width - point.x) / x),
            (.top, point.y / y), (.bottom, (size.height - point.y) / y)
        ]
        let nearby = edges.filter { $0.distance < 1 }.sorted { $0.distance < $1.distance }
        return nearby.first(where: { canDrop?($0.zone) ?? allowed($0.zone, size: size) })?.zone ?? nearby.first?.zone ?? .center
    }
    public static func allowed(_ zone: ChatPaneDropZone, size: CGSize) -> Bool {
        switch zone {
        case .left, .right: return size.width >= 848 && size.height >= 300
        case .top, .bottom: return size.height >= 608 && size.width >= 420
        case .center: return true
        }
    }
    public static func preview(_ zone: ChatPaneDropZone, bounds: CGRect) -> CGRect {
        switch zone {
        case .left: return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width/2, height: bounds.height)
        case .right: return CGRect(x: bounds.midX, y: bounds.minY, width: bounds.width/2, height: bounds.height)
        case .top: return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height/2)
        case .bottom: return CGRect(x: bounds.minX, y: bounds.midY, width: bounds.width, height: bounds.height/2)
        case .center: return bounds
        }
    }
}

@MainActor
public struct ChatSplitWorkspace<Leaf: View>: NSViewControllerRepresentable {
    @Binding var layout: ChatWorkspaceLayout
    @Binding var focusedPaneID: UUID?
    let leafContent: (UUID, ChatPaneAssignment?) -> Leaf
    let contentKey: ((UUID, ChatPaneAssignment?) -> AnyHashable)?
    let onFocus: (UUID) -> Void
    let onDropChat: (UUID, ChatPaneDropZone, String) -> Void
    let focusedOnly: Bool
    let keyboardFocusRequest: (pane: UUID, token: UUID)?
    let onRoom: (CGSize) -> Void

    public init(layout: Binding<ChatWorkspaceLayout>, focusedPaneID: Binding<UUID?>,
                leafContent: @escaping (UUID, ChatPaneAssignment?) -> Leaf,
                onFocus: @escaping (UUID) -> Void,
                onDropChat: @escaping (UUID, ChatPaneDropZone, String) -> Void,
                focusedOnly: Bool = false, keyboardFocusRequest: (pane: UUID, token: UUID)? = nil,
                contentKey: ((UUID, ChatPaneAssignment?) -> AnyHashable)? = nil,
                onRoom: @escaping (CGSize) -> Void = { _ in }) {
        _layout = layout; _focusedPaneID = focusedPaneID
        self.contentKey = contentKey; self.onRoom = onRoom
        self.leafContent = leafContent; self.onFocus = onFocus; self.onDropChat = onDropChat
        self.focusedOnly = focusedOnly; self.keyboardFocusRequest = keyboardFocusRequest
    }
    public func makeNSViewController(context: Context) -> ChatNativeWorkspaceController {
        let controller = ChatNativeWorkspaceController(); controller.onRoom = onRoom; update(controller); return controller
    }
    public func updateNSViewController(_ controller: ChatNativeWorkspaceController, context: Context) { update(controller) }
    private func update(_ controller: ChatNativeWorkspaceController) {
        controller.update(layout: layout, focused: focusedPaneID, focusedOnly: focusedOnly,
            content: { AnyView(leafContent($0, $1)) }, onFocus: onFocus, onDrop: onDropChat,
            onResize: { id, ratio in layout.setRatio(splitID: id, ratio: ratio) }, keyboardFocusRequest: keyboardFocusRequest,
            contentKey: contentKey)
    }
}

@MainActor
public final class ChatNativeWorkspaceController: NSViewController {
    private var hosts: [UUID: ChatLeafController] = [:]
    private var splits: [UUID: ChatNativeSplitController] = [:]
    private var signature = ""
    private var mounted: NSViewController?
    private var monitor: Any?
    private var focusedPaneID: UUID?
    private var lastKeyboardFocusRequest: UUID?
    /// The room the panes share, told only while they are on screen.
    var onRoom: (CGSize) -> Void = { _ in }
    private var room: CGSize?
    /// Code and Lanes each draw one arrangement of panes, one hidden behind
    /// the other. The hidden one has no part in clicks, keys or room.
    private var onScreen: Bool { view.window != nil && !view.isHiddenOrHasHiddenAncestor }
    public override func loadView() {
        let ground = ChatWorkspaceGround()
        // The other view's room was the last one told, so this one's is told
        // again whether it has changed or not.
        ground.wantsLayer = true; ground.shown = { [weak self] in self?.room = nil; self?.tellRoom() }
        view = ground
    }
    public override func viewDidLayout() { super.viewDidLayout(); tellRoom() }
    /// After the pass that found it: whoever hears may have views to update.
    private func tellRoom() {
        guard onScreen else { room = nil; return }
        guard room != view.bounds.size else { return }
        room = view.bounds.size
        DispatchQueue.main.async { [weak self] in if let self, let room = self.room { self.onRoom(room) } }
    }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

    // Exposed internally for executable identity/geometry qualification.
    func leafController(_ id: UUID) -> NSViewController? { hosts[id] }
    func splitController(_ id: UUID) -> NSSplitViewController? { splits[id] }

    func update(layout: ChatWorkspaceLayout, focused: UUID?, focusedOnly: Bool,
                content: (UUID, ChatPaneAssignment?) -> AnyView,
                onFocus: @escaping (UUID) -> Void,
                onDrop: @escaping (UUID, ChatPaneDropZone, String) -> Void,
                onResize: @escaping (UUID, Double) -> Void,
                keyboardFocusRequest: (pane: UUID, token: UUID)? = nil,
                contentKey: ((UUID, ChatPaneAssignment?) -> AnyHashable)? = nil) {
        _ = view
        focusedPaneID = focused ?? layout.focusedPaneID
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, let window = self.view.window, event.window === window, self.onScreen else { return event }
                let point = self.view.convert(event.locationInWindow, from: nil)
                for host in self.hosts.values where host.view.window != nil {
                    if host.view.convert(host.view.bounds, to: self.view).contains(point) { host.focus(); break }
                }
                return event // Never consume the inner control's click.
            }
        }
        let panes = layout.panes
        let valid = Set(panes.map(\.id))
        for id in Array(hosts.keys) where !valid.contains(id) { hosts[id] = nil }
        for pane in panes {
            let host = hosts[pane.id] ?? ChatLeafController(id: pane.id)
            hosts[pane.id] = host
            let key = contentKey?(pane.id, pane.assignment)
            if key == nil || key != host.contentKey || pane.assignment != host.assignment {
                host.host.rootView = content(pane.id, pane.assignment)
                host.contentKey = key
                host.assignment = pane.assignment
            }
            host.focus = { onFocus(pane.id) }; host.drop = { zone, chat in onDrop(pane.id, zone, chat) }
            host.surface.canDrop = { [weak self] zone in
                if zone == .center { return true }
                guard !focusedOnly, let self else { return false }
                return layout.canSplit(pane.id, along: zone == .left || zone == .right ? .horizontal : .vertical, in: self.view.bounds.size)
            }
            host.surface.focused = panes.count > 1 && pane.id == focused
            host.surface.card = panes.count > 1 && !focusedOnly
        }
        func shape(_ node: ChatWorkspaceNode) -> String {
            switch node {
            case .leaf(let pane): return pane.id.uuidString
            case .split(let split): return split.id.uuidString + split.axis.rawValue + "(" + shape(split.first) + "," + shape(split.second) + ")"
            }
        }
        let next = focusedOnly ? "focus:" + (focused ?? layout.focusedPaneID).uuidString : shape(layout.root)
        if next != signature {
            // Detach every parent before rebuilding. Leaf controllers remain cached.
            for split in splits.values { for item in split.splitViewItems { split.removeSplitViewItem(item) } }
            mounted?.view.removeFromSuperview(); mounted?.removeFromParent(); mounted = nil
            splits.removeAll()
            func build(_ node: ChatWorkspaceNode) -> NSViewController {
                switch node {
                case .leaf(let pane): return hosts[pane.id]!
                case .split(let split):
                    let controller = ChatNativeSplitController(id: split.id, axis: split.axis)
                    controller.firstMinimum = split.first.minimumSize(); controller.secondMinimum = split.second.minimumSize()
                    controller.ratio = split.preferredRatio; controller.changed = onResize
                    for (node,size) in [(split.first,controller.firstMinimum),(split.second,controller.secondMinimum)] {
                        let item = NSSplitViewItem(viewController:build(node))
                        item.minimumThickness = split.axis == .horizontal ? size.width : size.height
                        item.maximumThickness = 100_000
                        controller.addSplitViewItem(item)
                    }
                    splits[split.id] = controller; return controller
                }
            }
            let root = focusedOnly ? hosts[focused ?? layout.focusedPaneID]! : build(layout.root)
            addChild(root); root.view.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(root.view)
            NSLayoutConstraint.activate([root.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), root.view.trailingAnchor.constraint(equalTo: view.trailingAnchor), root.view.topAnchor.constraint(equalTo: view.topAnchor), root.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
            mounted = root; signature = next
        }
        func refresh(_ node: ChatWorkspaceNode) {
            if case .split(let split) = node {
                splits[split.id]?.ratio = split.preferredRatio; splits[split.id]?.changed = onResize
                refresh(split.first); refresh(split.second)
            }
        }
        refresh(layout.root)
        if let request = keyboardFocusRequest, request.token != lastKeyboardFocusRequest {
            lastKeyboardFocusRequest = request.token
            // Materialize the destination before the deferred handoff, including
            // when maximized mode has just reparented a different leaf.
            if onScreen { view.layoutSubtreeIfNeeded() }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lastKeyboardFocusRequest == request.token,
                      self.onScreen, self.focusedPaneID == request.pane, let host = self.hosts[request.pane],
                      let window = self.view.window, host.view.window === window else { return }
                host.view.layoutSubtreeIfNeeded()
                let target = self.keyboardTarget(in: host.view) ?? host.surface
                if !window.makeFirstResponder(target) { window.makeFirstResponder(host.surface) }
            }
        }
    }

    private func keyboardTarget(in root: NSView) -> NSView? {
        func find(_ view: NSView, matching predicate: (NSView) -> Bool) -> NSView? {
            guard !view.isHiddenOrHasHiddenAncestor else { return nil }
            if predicate(view) { return view }
            for child in view.subviews { if let found = find(child, matching: predicate) { return found } }
            return nil
        }
        // The composer is marked explicitly so selectable transcript text and
        // other controls cannot receive a chat's keyboard-navigation request.
        if let composer = find(root, matching: {
            $0.identifier?.rawValue == "ProviderHubChatComposer" && ($0 as? NSTextView)?.isEditable == true
        }) { return composer }
        return find(root, matching: { $0 is WKWebView && $0.acceptsFirstResponder })
    }
}

/// What the panes stand on, which says when it comes back on screen.
@MainActor
private final class ChatWorkspaceGround: NSView {
    var shown: () -> Void = {}
    override func viewDidUnhide() { super.viewDidUnhide(); shown() }
}

@MainActor
private final class ChatLeafController: NSViewController {
    let id: UUID
    var contentKey: AnyHashable?
    var assignment: ChatPaneAssignment?
    let host = NSHostingController(rootView: AnyView(EmptyView()))
    let surface = ChatDropSurface()
    var focus: () -> Void = {}
    var drop: (ChatPaneDropZone, String) -> Void = { _,_ in }
    init(id: UUID) { self.id = id; super.init(nibName:nil,bundle:nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:)") }
    override func loadView() {
        host.sizingOptions = []
        view = surface; surface.drop = { [weak self] zone, chat in self?.drop(zone,chat) }
        for constraint in [view.widthAnchor.constraint(greaterThanOrEqualToConstant:420), view.heightAnchor.constraint(greaterThanOrEqualToConstant:300)] {
            constraint.priority = NSLayoutConstraint.Priority(900); constraint.isActive = true
        }
        addChild(host); host.view.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(host.view)
        NSLayoutConstraint.activate([host.view.leadingAnchor.constraint(equalTo:view.leadingAnchor),host.view.trailingAnchor.constraint(equalTo:view.trailingAnchor),host.view.topAnchor.constraint(equalTo:view.topAnchor),host.view.bottomAnchor.constraint(equalTo:view.bottomAnchor)])
        surface.raiseOverlay()
    }
}

/// Draws the focus ring and drop preview above the pane's content, whose own
/// layers (the transcript's scroll view and glass) would otherwise cover a
/// sublayer of the pane. It never takes a click or a drag.
@MainActor
private final class ChatPaneOverlay: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
private final class ChatDropSurface: NSView {
    override var isFlipped: Bool { true }
    // Empty panes still take keyboard focus away from the previous composer.
    override var acceptsFirstResponder: Bool { true }
    private let previewLayer = CALayer()
    private let overlay = ChatPaneOverlay()
    var drop: (ChatPaneDropZone,String) -> Void = { _,_ in }
    var canDrop: (ChatPaneDropZone) -> Bool = { _ in false }
    var focused = false { didSet { if focused != oldValue { updatePreview() } } }
    /// Side by side, each pane is a rounded card, as in Claude Desktop, and
    /// the focused card is ringed in the accent colour.
    var card = false {
        didSet {
            guard card != oldValue else { return }
            layer?.cornerRadius = card ? Self.radius : 0; layer?.masksToBounds = card; updatePreview()
        }
    }
    static let radius: CGFloat = 10
    var zone: ChatPaneDropZone? { didSet { if zone != oldValue { updatePreview() } } }
    override init(frame: NSRect) {
        super.init(frame:frame); wantsLayer = true
        overlay.wantsLayer = true; overlay.layer?.addSublayer(previewLayer); addSubview(overlay)
        registerForDraggedTypes([NSPasteboard.PasteboardType(UTType.chatPaneChatID.identifier)])
    }
    convenience init() { self.init(frame:.zero) }
    required init?(coder:NSCoder) { fatalError("init(coder:)") }
    private func updateZone(_ sender:NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.availableType(from:[NSPasteboard.PasteboardType(UTType.chatPaneChatID.identifier)]) != nil else { zone = nil; return [] }
        let candidate = ChatPaneDropGeometry.zone(at:convert(sender.draggingLocation,from:nil),in:bounds.size,canDrop:canDrop)
        zone = canDrop(candidate) ? candidate : nil
        return zone == nil ? [] : .copy
    }
    override func draggingEntered(_ sender:NSDraggingInfo) -> NSDragOperation { updateZone(sender) }
    override func draggingUpdated(_ sender:NSDraggingInfo) -> NSDragOperation { updateZone(sender) }
    override func draggingExited(_ sender:NSDraggingInfo?) { zone = nil }
    override func performDragOperation(_ sender:NSDraggingInfo) -> Bool {
        guard updateZone(sender) == .copy, let zone,
              let data = sender.draggingPasteboard.data(forType:NSPasteboard.PasteboardType(UTType.chatPaneChatID.identifier)), data.count <= 4096 else { self.zone = nil; return false }
        self.zone = nil
        guard let chat = String(data: data, encoding: .utf8), !chat.isEmpty else { return false }
        drop(zone, chat)
        return true
    }
    /// Keep the overlay above content added after it.
    func raiseOverlay() { addSubview(overlay, positioned: .above, relativeTo: nil) }
    override func layout() { super.layout(); overlay.frame = bounds; updatePreview() }
    private func updatePreview() {
        CATransaction.begin();CATransaction.setDisableActions(true)
        previewLayer.frame = zone.map { ChatPaneDropGeometry.preview($0,bounds:bounds) } ?? bounds.insetBy(dx:card ? 0.75 : 2,dy:card ? 0.75 : 2)
        previewLayer.cornerRadius = card ? Self.radius - 0.75 : 0
        previewLayer.backgroundColor = zone == nil ? nil : NSColor.systemBlue.withAlphaComponent(0.3).cgColor
        previewLayer.borderWidth = focused && zone == nil ? 1.5 : 0
        previewLayer.borderColor = NSColor.controlAccentColor.cgColor
        CATransaction.commit()
    }
}

@MainActor
private final class ChatDividerSplitView: NSSplitView {
    override var dividerThickness: CGFloat { ChatWorkspaceLayout.dividerSize }
    private(set) var trackingDivider = false
    var dividerMoved: () -> Void = {}

    override func mouseDown(with event: NSEvent) {
        let before = arrangedSubviews.first?.frame.size
        trackingDivider = true
        NotificationCenter.default.post(name: Notification.Name("ProviderHub.chatDividerDidBeginTracking"), object: self)
        super.mouseDown(with: event) // AppKit tracks the divider through mouse-up.
        trackingDivider = false
        if before != arrangedSubviews.first?.frame.size { dividerMoved() }
        NotificationCenter.default.post(name: Notification.Name("ProviderHub.chatDividerDidEndTracking"), object: self)
    }
}

@MainActor
private final class ChatNativeSplitController: NSSplitViewController {
    let id: UUID
    let axis: ChatWorkspaceAxis
    var firstMinimum = CGSize.zero, secondMinimum = CGSize.zero
    var ratio: Double? { didSet { if ratio != oldValue { scheduleRatio() } } }
    var changed: (UUID,Double) -> Void = { _,_ in }
    private var ratioScheduled = false
    private var lastExtent: CGFloat = 0
    init(id:UUID,axis:ChatWorkspaceAxis) { self.id=id; self.axis=axis;super.init(nibName:nil,bundle:nil) }
    required init?(coder:NSCoder) { fatalError("init(coder:)") }
    override func loadView() {
        let divider = ChatDividerSplitView()
        divider.isVertical = axis == .horizontal
        divider.dividerStyle = .thick
        divider.dividerMoved = { [weak self] in self?.saveDividerPosition() }
        splitView = divider
        super.loadView()
    }
    private var extent: CGFloat { axis == .horizontal ? splitView.bounds.width : splitView.bounds.height }
    override func viewDidLayout() {
        super.viewDidLayout()
        if extent != lastExtent {
            lastExtent = extent
            scheduleRatio()
        }
    }
    private func scheduleRatio() {
        guard !ratioScheduled else { return }
        ratioScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.ratioScheduled = false
            self.applyRatio()
        }
    }
    private func applyRatio() {
        guard splitViewItems.count == 2, (splitView as? ChatDividerSplitView)?.trackingDivider == false else { return }
        let total = extent - splitView.dividerThickness
        guard total > 0 else { return }
        let a = axis == .horizontal ? firstMinimum.width : firstMinimum.height
        let b = axis == .horizontal ? secondMinimum.width : secondMinimum.height
        let position = ChatWorkspaceSplit.position(available: total, first: a, second: b,
                                                   gap: splitView.dividerThickness, preferredRatio: ratio)
        let frame = splitViewItems[0].viewController.view.frame
        let current = axis == .horizontal ? frame.width : frame.height
        if abs(current-position) > 0.5 { splitView.setPosition(position,ofDividerAt:0) }
    }
    private func saveDividerPosition() {
        let total = extent - splitView.dividerThickness
        guard splitViewItems.count == 2, total > 0 else { return }
        let frame = splitViewItems[0].viewController.view.frame
        let first = axis == .horizontal ? frame.width : frame.height
        let preferred = ChatWorkspaceSplit.clampRatio(Double(first/total))
        if preferred != ratio {
            ratio = preferred
            changed(id, preferred)
        } else {
            scheduleRatio()
        }
    }
}
