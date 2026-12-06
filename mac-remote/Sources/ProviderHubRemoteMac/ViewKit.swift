import AppKit

// Small pieces every pane uses. Views here paint their own fill: one opaque
// colour, or on glass (GlassSurface.swift) nothing over the glass backdrop.

extension NSRect {
    /// The part of a dirty rect inside a view's bounds. From macOS 14 views
    /// do not clip their drawing, and AppKit may ask for a rect that reaches
    /// past them; an opaque fill of the whole rect would paint over siblings.
    func within(_ bounds: NSRect) -> NSRect { intersection(bounds) }

    /// Fills the rect over what is already drawn. NSRectFill copies, which
    /// for a clear or translucent colour would punch through what is under it
    /// wherever views share one context (a snapshot).
    func paint(_ color: NSColor) {
        color.setFill()
        fill(using: .sourceOver)
    }
}

extension NSColor {
    /// Opaque as `view` would draw it now: a glass colour can be clear.
    func isOpaque(in view: NSView) -> Bool {
        var alpha: CGFloat = 1
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            alpha = (self.usingColorSpace(.sRGB) ?? self).alphaComponent
        }
        return alpha >= 1
    }
}

/// A view with one colour behind its subviews: a pane's (Theme.pane, clear on
/// glass) unless it is given another.
class FillView: NSView {
    var fill: NSColor { didSet { needsDisplay = true } }
    init(_ fill: NSColor = Theme.pane) {
        self.fill = fill
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { fill.isOpaque(in: self) }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        dirtyRect.within(bounds).paint(fill)
    }
}

/// A rounded card on the surface: one fill and a one-point rim.
class CardView: NSView {
    var fill = Theme.Pane.card { didSet { needsDisplay = true } }
    var rim: NSColor? = Theme.Pane.rim { didSet { needsDisplay = true } }
    var radius = Theme.Radius.card { didSet { needsDisplay = true } }
    /// What shows through the rounded corners.
    var behind = Theme.pane
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { behind.isOpaque(in: self) }
    override func draw(_ dirtyRect: NSRect) {
        dirtyRect.within(bounds).paint(behind)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        fill.setFill()
        path.fill()
        if let rim {
            rim.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }
}

/// A one-point rule.
/// A plain field that wraps and grows with what is typed, from `minLines`
/// to `maxLines`, as the Mac's TextField(axis: .vertical) with a line limit.
/// Return stays its delegate's; Option-Return starts a new line.
final class GrowingTextField: NSTextField {
    var minLines = 1 { didSet { invalidateIntrinsicContentSize() } }
    var maxLines = 3 { didSet { invalidateIntrinsicContentSize() } }

    convenience init(string: String, lines: ClosedRange<Int>) {
        self.init(string: string)
        minLines = lines.lowerBound
        maxLines = lines.upperBound
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = false
        lineBreakMode = .byWordWrapping
        cell?.wraps = true
        cell?.isScrollable = false
    }

    private var lineHeight: CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: font ?? Theme.font(13))) }

    /// How many lines the text takes at this width, the field editor's while typing.
    var lines: Int {
        let width = max(20, bounds.width)
        var height: CGFloat
        if let editor = currentEditor() as? NSTextView, let manager = editor.layoutManager, let container = editor.textContainer {
            manager.ensureLayout(for: container)
            height = manager.usedRect(for: container).height
        } else {
            height = cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height ?? lineHeight
            height -= 2
        }
        return max(1, Int(ceil((height - 1) / lineHeight)))
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(min(maxLines, max(minLines, lines))) * lineHeight + 2)
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        invalidateIntrinsicContentSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let wider = newSize.width != frame.width
        super.setFrameSize(newSize)
        if wider { invalidateIntrinsicContentSize() }
    }
}

final class RuleView: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 1) }
    override func draw(_ dirtyRect: NSRect) {
        bounds.paint(Theme.Pane.hairline)
    }
}

enum Make {
    /// A label. `lines` of 0 wraps freely; 1 truncates.
    /// The width a one-line label needs to show its words whole, measured
    /// from its text, since a label laid out by frame can report too little.
    static func fitWidth(_ field: NSTextField) -> CGFloat {
        ceil(field.attributedStringValue.size().width) + 5
    }

    static func label(_ text: String, _ font: NSFont = Theme.font(13), _ color: NSColor = Theme.ink, lines: Int = 1,
                      selectable: Bool = false) -> NSTextField {
        let field = lines == 1 ? NSTextField(labelWithString: text) : NSTextField(wrappingLabelWithString: text)
        field.font = font
        field.textColor = color
        field.isSelectable = selectable
        field.maximumNumberOfLines = lines
        field.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        field.cell?.truncatesLastVisibleLine = true
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    static func button(_ title: String, target: AnyObject?, action: Selector, prominent: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .regular
        if prominent { button.keyEquivalent = "\r" }
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    /// A borderless button that shows one symbol.
    static func icon(_ symbol: String, size: CGFloat = 13, label: String, target: AnyObject?, action: Selector) -> NSButton {
        let button = NSButton(image: Symbols.image(symbol, size: size, weight: .medium), target: target, action: action)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.contentTintColor = Theme.secondaryInk
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    static func stack(_ orientation: NSUserInterfaceLayoutOrientation, spacing: CGFloat, _ views: [NSView] = [],
                      alignment: NSLayoutConstraint.Attribute? = nil) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = orientation
        stack.spacing = spacing
        stack.alignment = alignment ?? (orientation == .vertical ? .leading : .centerY)
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    /// A view that takes whatever room is left in a stack.
    static func spacer() -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        view.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        return view
    }

    /// A TextKit 1 text view, built from its parts so it is TextKit 1 on every
    /// macOS version; a plain NSTextView() is TextKit 2 from macOS 13.
    static func textView<View: NSTextView>(_ type: View.Type = NSTextView.self, layoutManager: NSLayoutManager = NSLayoutManager()) -> View {
        let storage = NSTextStorage()
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        // As wide as the scroll view it goes in, which has no size yet: it
        // then tracks the scroll view's width exactly, and a selection at the
        // end of a long line never scrolls the start of it out of sight.
        let view = View(frame: NSRect(x: 0, y: 0, width: 0, height: 20), textContainer: container)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.usesFontPanel = false
        view.usesRuler = false
        return view
    }
}

extension NSView {
    /// Adds `child` and pins it to this view's edges.
    func embed(_ child: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        child.translatesAutoresizingMaskIntoConstraints = false
        addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            child.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.right),
            child.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            child.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
        ])
    }
}

/// A vertical stack whose rows take its whole width, as a card's contents do.
final class Column: NSStackView {
    init(spacing: CGFloat, insets: NSEdgeInsets = NSEdgeInsets()) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        self.spacing = spacing
        edgeInsets = insets
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { nil }

    /// Appends the row, or puts it at `index`.
    func add(_ view: NSView, at index: Int? = nil, fill: Bool = true) {
        view.translatesAutoresizingMaskIntoConstraints = false
        if let index { insertArrangedSubview(view, at: min(index, arrangedSubviews.count)) } else { addArrangedSubview(view) }
        if fill { view.widthAnchor.constraint(equalTo: widthAnchor, constant: -(edgeInsets.left + edgeInsets.right)).isActive = true }
    }

    func removeAll() { arrangedSubviews.forEach { $0.removeFromSuperview() } }
}

/// Monospaced text in a well: the command an approval is asking about, or a
/// background process's output. It takes the height of its text up to a
/// limit, then scrolls; one that opens at the end shows the latest lines.
final class CodeWell: NSView {
    private let textView: NSTextView = Make.textView()
    private let scroll = NSScrollView()
    private var height: NSLayoutConstraint!
    private let limit: CGFloat
    private let fill: NSColor
    private let rim: NSColor?
    private let opensAtEnd: Bool
    private var endPending = false
    /// What shows through the rounded corners.
    var behind = Theme.composerFill

    init(limit: CGFloat, font: NSFont = Theme.mono(11.5), fill: NSColor = Theme.card, rim: NSColor? = nil, opensAtEnd: Bool = false) {
        self.limit = limit
        self.fill = fill
        self.rim = rim
        self.opensAtEnd = opensAtEnd
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = font
        textView.textColor = Theme.ink
        textView.drawsBackground = true
        textView.backgroundColor = fill
        textView.textContainerInset = NSSize(width: 2, height: 5)
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = fill
        embed(scroll, insets: NSEdgeInsets(top: 3, left: 4, bottom: 3, right: 4))
        height = heightAnchor.constraint(equalToConstant: 30)
        height.isActive = true
    }
    required init?(coder: NSCoder) { nil }

    var text: String {
        get { textView.string }
        set {
            guard newValue != textView.string else { return }
            textView.string = newValue
            endPending = opensAtEnd
            fit()
        }
    }

    /// The colour of its words: secondary for a stand-in such as "(no output)".
    var ink: NSColor {
        get { textView.textColor ?? Theme.ink }
        set { textView.textColor = newValue }
    }

    override var isOpaque: Bool { behind.isOpaque(in: self) }
    override func draw(_ dirtyRect: NSRect) {
        dirtyRect.within(bounds).paint(behind)
        let well = NSBezierPath(roundedRect: rim == nil ? bounds : bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: Theme.Radius.row, yRadius: Theme.Radius.row)
        fill.setFill()
        well.fill()
        if let rim {
            rim.setStroke()
            well.lineWidth = 0.5
            well.stroke()
        }
    }

    override func layout() {
        super.layout()
        // Once its height has settled, so the end it scrolls to stays put.
        if !fit(), endPending, scroll.frame.height > 0 {
            endPending = false
            textView.scrollToEndOfDocument(nil)
        }
    }

    /// Sizes the well to its text; true when that changed its height.
    @discardableResult private func fit() -> Bool {
        guard let manager = textView.layoutManager, let container = textView.textContainer else { return false }
        manager.ensureLayout(for: container)
        let needed = ceil(manager.usedRect(for: container).height) + textView.textContainerInset.height * 2 + 6
        let next = min(limit, max(needed, 26))
        guard abs(height.constant - next) > 0.5 else { return false }
        height.constant = next
        return true
    }
}

/// The one moving thing in the app: a small spinner beside a chat or a turn
/// that is running. It is drawn, not layered, and every spinner on screen
/// shares one ten-a-second timer that runs only while something is spinning.
/// With Reduce Motion it stands still.
final class Spinner {
    static let shared = Spinner()
    private(set) var phase = 0
    private var timer: Timer?
    private let hosts = NSHashTable<NSView>.weakObjects()
    private var areas: [ObjectIdentifier: () -> NSRect] = [:]

    /// `area` is the part of `host` the spinner occupies, in its coordinates.
    func add(_ host: NSView, area: @escaping () -> NSRect) {
        hosts.add(host)
        areas[ObjectIdentifier(host)] = area
        guard timer == nil, !Theme.reducesMotion else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 0.03
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func remove(_ host: NSView) {
        hosts.remove(host)
        areas[ObjectIdentifier(host)] = nil
        if hosts.count == 0 { timer?.invalidate(); timer = nil }
    }

    private func tick() {
        phase = (phase + 1) % 8
        let live = hosts.allObjects
        if live.isEmpty { timer?.invalidate(); timer = nil; areas.removeAll(); return }
        for host in live where host.window?.occlusionState.contains(.visible) == true {
            if let area = areas[ObjectIdentifier(host)] { host.setNeedsDisplay(area()) }
        }
    }

    /// Eight spokes, the leading one solid and the rest fading behind it.
    static func draw(in rect: NSRect, color: NSColor) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let size = min(rect.width, rect.height), centre = CGPoint(x: rect.midX, y: rect.midY)
        let resolved = color.usingColorSpace(.sRGB) ?? color
        context.saveGState()
        context.setLineCap(.round)
        context.setLineWidth(max(1.2, size * 0.13))
        for spoke in 0..<8 {
            let age = (spoke - shared.phase + 8) % 8
            let angle = CGFloat(spoke) * .pi / 4
            context.setStrokeColor(resolved.withAlphaComponent(1 - CGFloat(age) * 0.105).cgColor)
            context.move(to: CGPoint(x: centre.x + cos(angle) * size * 0.26, y: centre.y + sin(angle) * size * 0.26))
            context.addLine(to: CGPoint(x: centre.x + cos(angle) * size * 0.46, y: centre.y + sin(angle) * size * 0.46))
            context.strokePath()
        }
        context.restoreGState()
    }
}

/// A spinner as a view of its own, for places that are laid out rather than drawn.
final class SpinnerView: NSView {
    var color = Theme.secondaryInk { didSet { needsDisplay = true } }
    var isSpinning = false {
        didSet {
            guard isSpinning != oldValue else { return }
            if isSpinning { Spinner.shared.add(self) { [weak self] in self?.bounds ?? .zero } } else { Spinner.shared.remove(self) }
            needsDisplay = true
        }
    }
    override var intrinsicContentSize: NSSize { NSSize(width: 12, height: 12) }
    override func draw(_ dirtyRect: NSRect) {
        if isSpinning { Spinner.draw(in: bounds, color: color) }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { Spinner.shared.remove(self) } else if isSpinning { Spinner.shared.add(self) { [weak self] in self?.bounds ?? .zero } }
    }
}

/// A flat button that opens a menu under itself: the approval mode and the
/// model in the composer. The menu is asked for when it opens, so it always
/// shows the Mac's current choices.
final class MenuButton: NSButton {
    /// Returns nil when there is nothing to choose; the button is then a label.
    var menuProvider: (() -> NSMenu?)?
    /// Called instead of opening a menu, for a button that goes somewhere.
    var onPress: (() -> Void)?

    private var text = NSAttributedString()
    private var marks: [NSImage] = []
    private var chevron: NSImage?
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?
    private static let pad: CGFloat = 7, gap: CGFloat = 5, overlap: CGFloat = 5

    init(label: String) {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        setAccessibilityRole(.popUpButton)
        setAccessibilityLabel(label)
        toolTip = label
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { nil }

    /// Marks first (several overlap, as a Team's members do), then the
    /// words, then a small chevron when there is a menu behind it.
    func show(_ string: String, color: NSColor, marks: [NSImage] = [], size: CGFloat = 11.5, weight: NSFont.Weight = .regular,
              chevron: Bool = true, value: String? = nil) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        text = NSAttributedString(string: string, attributes: [.font: Theme.font(size, weight), .foregroundColor: color, .paragraphStyle: style])
        self.marks = marks
        self.chevron = chevron ? Symbols.tinted("chevron.down", size: 7.5, weight: .bold, color: color) : nil
        setAccessibilityValue(value ?? string)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private var marksWidth: CGFloat {
        guard let first = marks.first else { return 0 }
        return first.size.width + CGFloat(marks.count - 1) * (first.size.width - Self.overlap)
    }

    /// Marks and chevron only, for a row that is short; the words stay its value.
    var compact = false { didSet { if compact != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    private var words: Bool { !compact && text.length > 0 }

    /// Its width with its words, whether or not it shows them now.
    var fullWidth: CGFloat { width(words: text.length > 0) }
    var compactWidth: CGFloat { width(words: false) }

    private func width(words: Bool) -> CGFloat {
        var width = Self.pad * 2 + marksWidth + (words ? ceil(text.size().width) : 0)
        if !marks.isEmpty, words { width += Self.gap }
        if let chevron { width += Self.gap + chevron.size.width }
        return ceil(width)
    }

    override var intrinsicContentSize: NSSize { NSSize(width: width(words: words), height: 24) }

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
        if hovered, chevron != nil || onPress != nil {
            Theme.ink.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.chip, yRadius: Theme.Radius.chip).fill()
        }
        var x = Self.pad
        for (index, mark) in marks.enumerated() {
            let rect = NSRect(x: x, y: bounds.midY - mark.size.height / 2, width: mark.size.width, height: mark.size.height)
            mark.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += mark.size.width - (index < marks.count - 1 ? Self.overlap : 0)
        }
        if !marks.isEmpty, words { x += Self.gap }
        var right = bounds.maxX - Self.pad
        if let chevron {
            chevron.draw(in: NSRect(x: right - chevron.size.width, y: bounds.midY - chevron.size.height / 2 + 0.5,
                                    width: chevron.size.width, height: chevron.size.height),
                         from: .zero, operation: .sourceOver, fraction: 0.75, respectFlipped: true, hints: nil)
            right -= chevron.size.width + Self.gap
        }
        guard words, right > x else { return }
        let height = ceil(text.size().height)
        text.draw(with: NSRect(x: x, y: bounds.midY - height / 2 - 0.5, width: right - x, height: height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override func mouseDown(with event: NSEvent) { press() }
    override func accessibilityPerformPress() -> Bool { press(); return true }

    private func press() {
        if let onPress { onPress(); return }
        guard let menu = menuProvider?() else { return }
        menu.font = Theme.font(13)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY + 6), in: self)
        hovered = false
    }
}

/// A quiet glyph that acts: the composer's + and clock, the picker's refresh,
/// `⋯` and remove. Nothing at rest and a wash under the pointer, as the Mac's
/// toolbar pills; a count may follow the glyph, as banked messages do.
final class GlyphButton: NSButton {
    var symbol: String { didSet { needsDisplay = true } }
    var tint = Theme.secondaryInk { didSet { needsDisplay = true } }
    var count = 0 { didSet { if count != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    private let size: CGFloat
    private let weight: NSFont.Weight
    private let side: CGFloat
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(_ symbol: String, size: CGFloat, weight: NSFont.Weight = .medium, side: CGFloat = 26, label: String, target: AnyObject?, action: Selector?) {
        self.symbol = symbol
        self.size = size
        self.weight = weight
        self.side = side
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        toolTip = label
        setAccessibilityLabel(label)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { nil }

    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }

    private var countText: NSAttributedString? {
        count > 0 ? NSAttributedString(string: "\(count)", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
                                                                        .foregroundColor: tint]) : nil
    }

    override var intrinsicContentSize: NSSize {
        guard let countText else { return NSSize(width: side, height: side) }
        return NSSize(width: max(side, ceil(Symbols.image(symbol, size: size, weight: weight).size.width + countText.size().width) + 17), height: side)
    }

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
        if hovered && isEnabled || isHighlighted {
            Theme.ink.withAlphaComponent(isHighlighted ? 0.12 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
        }
        let alpha: CGFloat = isEnabled ? 1 : 0.35
        let image = Symbols.tinted(symbol, size: size, weight: weight, color: tint)
        let countWidth = countText.map { ceil($0.size().width) + 2 } ?? 0
        let x = (bounds.width - image.size.width - countWidth) / 2
        image.draw(in: NSRect(x: x, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: nil)
        if let countText {
            let text = NSMutableAttributedString(attributedString: countText)
            text.addAttribute(.foregroundColor, value: tint.withAlphaComponent(alpha), range: NSRange(location: 0, length: text.length))
            text.draw(at: NSPoint(x: x + image.size.width + 2, y: (bounds.height - text.size().height) / 2))
        }
    }
}

/// A text button drawn in the app's own look: filled with the ink for the
/// action a card is asking for, a quiet wash for the one beside it. A tint
/// fills it with an accent instead, as a picker's commit wears its model's.
final class PillButton: NSButton {
    var filled = false { didSet { needsDisplay = true } }
    var tint: NSColor? { didSet { needsDisplay = true } }
    private let height: CGFloat
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(_ title: String, filled: Bool = false, height: CGFloat = 26, target: AnyObject?, action: Selector) {
        self.height = height
        super.init(frame: .zero)
        self.title = title
        self.filled = filled
        self.target = target
        self.action = action
        isBordered = false
        font = Theme.font(height < 26 ? 11.5 : 12, .semibold)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let width = NSAttributedString(string: title, attributes: [.font: font ?? Theme.font(12, .semibold)]).size().width
        return NSSize(width: ceil(width) + height, height: height)
    }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }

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
        let alpha: CGFloat = isEnabled ? (isHighlighted ? 0.7 : hovered ? 0.88 : 1) : 0.4
        let plate = NSBezierPath(roundedRect: bounds, xRadius: min(Theme.Radius.row, height / 2 - 3), yRadius: min(Theme.Radius.row, height / 2 - 3))
        // A tinted button that cannot act loses its tint, as a prominent one does on the Mac.
        let tint = isEnabled ? self.tint : nil
        let quiet = self.tint != nil && !isEnabled
        if let tint {
            tint.withAlphaComponent(alpha).setFill()
        } else if filled, !quiet {
            Theme.ink.withAlphaComponent(alpha).setFill()
        } else {
            Theme.ink.withAlphaComponent(isHighlighted ? 0.16 : hovered ? 0.12 : 0.08).setFill()
        }
        plate.fill()
        let ink = tint != nil ? NSColor.white : filled && !quiet ? Theme.surface : Theme.ink
        let label = NSAttributedString(string: title, attributes: [
            .font: font ?? Theme.font(12, .semibold),
            .foregroundColor: ink.withAlphaComponent((filled && !quiet) || tint != nil ? 1 : alpha)])
        let size = label.size()
        label.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2 - 0.5))
    }
}

/// The composer's round Send and Stop buttons.
final class RoundButton: NSButton {
    var symbol = "arrow.up" { didSet { needsDisplay = true } }
    /// A filled button is the main action; an unfilled one sits beside it.
    var filled = true { didSet { needsDisplay = true } }

    init(label: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        setAccessibilityLabel(label)
        toolTip = label
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 28).isActive = true
        heightAnchor.constraint(equalToConstant: 28).isActive = true
    }
    required init?(coder: NSCoder) { nil }

    override var isEnabled: Bool { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let alpha: CGFloat = isEnabled ? (isHighlighted ? 0.75 : 1) : 0.35
        let circle = NSBezierPath(ovalIn: bounds)
        (filled ? Theme.ink : Theme.selection).withAlphaComponent(alpha).setFill()
        circle.fill()
        let image = Symbols.tinted(symbol, size: symbol == "stop.fill" ? 11 : 13, weight: .bold, color: filled ? Theme.composerFill : Theme.ink)
        let rect = NSRect(x: bounds.midX - image.size.width / 2, y: bounds.midY - image.size.height / 2,
                          width: image.size.width, height: image.size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: nil)
    }
}
