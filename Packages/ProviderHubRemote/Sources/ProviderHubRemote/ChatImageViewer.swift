#if os(macOS)
import AppKit

/// A separate window keeps the preview open while the transcript scrolls or streams.
@MainActor final class ChatImageViewer: NSObject, NSWindowDelegate {
    static let shared = ChatImageViewer()
    private var window: NSWindow?

    func show(_ image: NSImage?, named name: String) {
        let panel = window ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.title = name
        panel.contentMinSize = NSSize(width: 280, height: 180)
        panel.contentView = ChatImageCanvas(image: image)
        if window == nil { panel.center() }
        window = panel
        panel.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { window = nil }
}

private final class ChatImageCanvas: NSView {
    let zoom = NSSegmentedControl(labels: ["Fit", "Actual Size"], trackingMode: .selectOne, target: nil, action: nil)
    let scroll = NSScrollView()
    let canvas = NSView()
    let picture = NSImageView()

    init(image: NSImage?) {
        super.init(frame: .zero)
        guard let image else {
            let label = NSTextField(labelWithString: "This image could not be opened.")
            label.alignment = .center
            label.autoresizingMask = [.width, .minYMargin, .maxYMargin]
            addSubview(label)
            label.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 24)
            return
        }
        zoom.selectedSegment = 0
        zoom.target = self
        zoom.action = #selector(changeZoom)
        zoom.setAccessibilityLabel("Image zoom")
        scroll.documentView = canvas
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        picture.image = image
        picture.imageScaling = .scaleProportionallyUpOrDown
        canvas.addSubview(picture)
        addSubview(scroll)
        addSubview(zoom)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func changeZoom() { needsLayout = true }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true }

    override func layout() {
        super.layout()
        guard let image = picture.image else { return }
        zoom.sizeToFit()
        zoom.setFrameOrigin(NSPoint(x: (bounds.width - zoom.frame.width) / 2, y: bounds.height - zoom.frame.height - 8))
        scroll.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, zoom.frame.minY - 8))
        let area = scroll.contentSize
        var size = area
        if zoom.selectedSegment == 1, let rep = image.representations.max(by: { $0.pixelsWide < $1.pixelsWide }) {
            let scale = window?.backingScaleFactor ?? 1
            size = NSSize(width: CGFloat(rep.pixelsWide) / scale, height: CGFloat(rep.pixelsHigh) / scale)
        }
        canvas.setFrameSize(NSSize(width: max(size.width, area.width), height: max(size.height, area.height)))
        picture.frame = NSRect(x: (canvas.frame.width - size.width) / 2, y: (canvas.frame.height - size.height) / 2,
                               width: size.width, height: size.height)
    }
}
#endif
