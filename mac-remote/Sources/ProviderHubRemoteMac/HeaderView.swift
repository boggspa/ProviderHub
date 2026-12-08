import AppKit
import ProviderHubRemoteCore

/// Everything the header draws.
struct HeaderState: Equatable {
    var hasChat = false
    var title = ""
    var zoom: CGFloat = 1
    var sidebarVisible = true
    var inspectorVisible = true
    var connected = false
    var isAdditionalPane = false
    /// Chat panes in the window, and whether one fills it (Maximize Pane):
    /// with more than one, each pane's header offers to maximize it.
    var panes = 1
    var maximized = false
}

/// Window controls and the chat title sit above the transcript on glass.
final class HeaderView: FillView {
    var onToggleSidebar: (() -> Void)?
    var onNewChat: (() -> Void)?
    var onToggleInspector: (() -> Void)?
    var onActualSize: (() -> Void)?
    /// Maximize Pane, or Show All Panes while one fills the window.
    var onMaximize: (() -> Void)?

    /// The first row's height: the title bar's, so its buttons line up with the traffic lights.
    static let rowHeight: CGFloat = 28

    private(set) var state = HeaderState()
    private let backdrop = GlassBackdrop(.bar)
    /// What the header draws, over the glass: a subview, since the glass is one.
    private let canvas = HeaderCanvas()
    private var railButton: GlyphButton!
    private var newChatButton: GlyphButton!
    private var inspectorButton: GlyphButton!
    private var maximizeButton: GlyphButton!
    private let zoomBadge = ZoomBadge()
    init() {
        super.init(Theme.pane)
        backdrop.install(in: self)
        canvas.header = self
        canvas.autoresizingMask = [.width, .height]
        addSubview(canvas)
        railButton = GlyphButton("sidebar.left", size: 13, weight: .regular, side: 24, label: "Hide saved chats", target: self, action: #selector(toggleSidebar(_:)))
        newChatButton = GlyphButton("square.and.pencil", size: 13, weight: .regular, side: 24, label: "New chat (⌘N)", target: self, action: #selector(newChat(_:)))
        inspectorButton = GlyphButton("sidebar.right", size: 13, weight: .regular, side: 24, label: "Inspector (⌃⌘I)", target: self, action: #selector(toggleInspector(_:)))
        maximizeButton = GlyphButton("arrow.up.left.and.arrow.down.right", size: 11, weight: .regular, side: 24, label: "Maximize pane",
                                     target: self, action: #selector(maximize(_:)))
        maximizeButton.isHidden = true
        zoomBadge.target = self
        zoomBadge.action = #selector(actualSize(_:))
        for view in [railButton!, newChatButton!, inspectorButton!, maximizeButton!, zoomBadge] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Chat header")
    }
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { true }

    func update(_ next: HeaderState) {
        guard next != state else { return }
        state = next
        let railLabel = next.isAdditionalPane ? "Choose chat for this pane" : (next.sidebarVisible ? "Hide saved chats" : "Show saved chats")
        let trailingLabel = next.isAdditionalPane ? "Close chat pane" : (next.inspectorVisible ? "Hide inspector" : "Show inspector")
        railButton.symbol = next.isAdditionalPane ? "chevron.down" : "sidebar.left"
        railButton.setAccessibilityLabel(railLabel)
        railButton.toolTip = next.isAdditionalPane ? railLabel : railLabel + " (⌃⌘S)"
        railButton.isEnabled = !next.isAdditionalPane || next.connected
        inspectorButton.symbol = next.isAdditionalPane ? "xmark" : "sidebar.right"
        inspectorButton.setAccessibilityLabel(trailingLabel)
        inspectorButton.toolTip = trailingLabel
        inspectorButton.tint = next.inspectorVisible ? Theme.ink : Theme.secondaryInk
        newChatButton.isHidden = next.sidebarVisible || next.isAdditionalPane
        newChatButton.isEnabled = next.connected
        // The Mac's pane header: maximize one pane, or show them all again (⌃⌥⌘F).
        maximizeButton.isHidden = next.panes < 2 && !next.maximized
        maximizeButton.symbol = next.maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        let maximizeLabel = next.maximized ? "Show all panes" : "Maximize pane"
        maximizeButton.setAccessibilityLabel(maximizeLabel)
        maximizeButton.toolTip = maximizeLabel + " (⌃⌥⌘F)"
        zoomBadge.zoom = next.zoom
        zoomBadge.isHidden = abs(next.zoom - 1) < 0.01
        needsLayout = true
        resizeSubviews(withOldSize: bounds.size)
        canvas.needsDisplay = true
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        backdrop.frame = bounds
        canvas.frame = bounds
        // Without the rail, the traffic lights sit over this row's leading end.
        var x = leadingInset
        let y = (Self.rowHeight - 22) / 2
        railButton.frame = NSRect(x: x, y: y, width: 24, height: 22)
        x += 28
        if !newChatButton.isHidden {
            newChatButton.frame = NSRect(x: x, y: y, width: 24, height: 22)
            x += 28
        }
        var right = bounds.maxX - 10
        inspectorButton.frame = NSRect(x: right - 24, y: y, width: 24, height: 22)
        right -= 30
        if !maximizeButton.isHidden {
            maximizeButton.frame = NSRect(x: right - 24, y: y, width: 24, height: 22)
            right -= 28
        }
        if !zoomBadge.isHidden {
            let width = zoomBadge.intrinsicContentSize.width
            zoomBadge.frame = NSRect(x: right - width, y: (Self.rowHeight - 18) / 2, width: width, height: 18)
        }
    }

    // MARK: Drawing

    private var leadingInset: CGFloat { state.sidebarVisible || state.isAdditionalPane ? 10 : 80 }
    private var leading: CGFloat { leadingInset + (newChatButton.isHidden ? 28 : 56) + 2 }
    private var trailing: CGFloat {
        bounds.maxX - 10 - 30 - (maximizeButton.isHidden ? 0 : 28) - (zoomBadge.isHidden ? 0 : zoomBadge.intrinsicContentSize.width + 8)
    }

    fileprivate func drawContent() {
        canvas.removeAllToolTips()
        // The rule under the header, as on the Mac.
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).paint(Theme.Pane.hairline)
        guard state.hasChat else { return }
        let title = state.title.trimmingCharacters(in: .whitespacesAndNewlines)
        draw(text: title.isEmpty ? "New chat" : title, font: Theme.font(13, .semibold), color: Theme.ink,
             left: leading, middle: Self.rowHeight / 2, width: trailing - leading, tip: title)
    }

    private func draw(text: String, font: NSFont, color: NSColor, left: CGFloat, middle: CGFloat, width: CGFloat, tip: String,
                      middleTruncation: Bool = false) {
        guard width > 4 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = middleTruncation ? .byTruncatingMiddle : .byTruncatingTail
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        let height = font.boundingRectForFont.height.rounded(.up)
        let rect = NSRect(x: left, y: middle - height / 2, width: width, height: height)
        string.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if !tip.isEmpty { canvas.addToolTip(rect, owner: tip as NSString, userData: nil) }
    }

    // MARK: Actions

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { Self.doubleClickTitleBar(window); return }
        window?.performDrag(with: event)
    }

    /// What a double-click on a title bar does, as set in System Settings
    /// (Desktop & Dock, or Dock & Menu Bar on Big Sur): zoom unless it says otherwise.
    static func doubleClickTitleBar(_ window: NSWindow?) {
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window?.performMiniaturize(nil)
        case "None": break
        default: window?.performZoom(nil)
        }
    }

    @objc private func toggleSidebar(_ sender: Any?) { onToggleSidebar?() }
    @objc private func newChat(_ sender: Any?) { onNewChat?() }
    @objc private func toggleInspector(_ sender: Any?) { onToggleInspector?() }
    @objc private func actualSize(_ sender: Any?) { onActualSize?() }
    @objc private func maximize(_ sender: Any?) { onMaximize?() }

    // MARK: Test access

    var shown: (title: String, buttons: [String], zoom: String?) {
        (state.title, [railButton, newChatButton, maximizeButton, inspectorButton].filter { !$0.isHidden }.compactMap { $0.accessibilityLabel() },
         zoomBadge.isHidden ? nil : zoomBadge.title)
    }
}

/// The title and divider, drawn over the header's glass.
private final class HeaderCanvas: NSView {
    weak var header: HeaderView?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { true }
    override func draw(_ dirtyRect: NSRect) { header?.drawContent() }
    override func mouseDown(with event: NSEvent) { header?.mouseDown(with: event) }
}

/// The zoom when it is not 100%: a quiet capsule that returns it to 100%.
private final class ZoomBadge: NSButton {
    var zoom: CGFloat = 1 {
        didSet {
            title = "\(Int((zoom * 100).rounded()))%"
            toolTip = "Zoom " + title + " · click for actual size (⌘0)"
            setAccessibilityLabel("Zoom " + title + ", actual size")
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
    init() {
        super.init(frame: .zero)
        isBordered = false
        title = "100%"
    }
    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ((title as NSString).size(withAttributes: [.font: Theme.mono(10, .semibold)]).width + 12).rounded(.up), height: 18)
    }
    override func draw(_ dirtyRect: NSRect) {
        Theme.Pane.raised.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        let text = NSAttributedString(string: title, attributes: [.font: Theme.mono(10, .semibold), .foregroundColor: Theme.ink])
        let size = text.size()
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}

extension RemoteModel {
    /// A Mac that answers a remote's `git_status` (options version 4).
    var gitAvailable: Bool { (store.controls["options"]?["version"].int ?? 0) >= 4 }
    /// The chat's Git line as the Mac last sent it; null outside a repository.
    var git: RemoteValue { store.controls["git"] ?? .null }
    /// Asks the Mac for the chat's Git line. It skips the ask while one runs.
    func refreshGit() {
        guard gitAvailable, selectionBound else { return }
        control("git_status")
    }
}
