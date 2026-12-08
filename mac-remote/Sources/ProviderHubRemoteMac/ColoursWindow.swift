import AppKit

// Settings ▸ Custom Colours…, as the Mac's (ChatHueSettings.swift): a hue
// for each reading surface, previewed in Light and Dark side by side. Each
// choice writes straight to the preferences and every pane repaints as a
// track moves. A low-contrast pair is flagged, never fixed. Everything here
// is drawn with Core Graphics in a few small views, for the old Mac.

/// A colour as a circle, split on the diagonal when Light and Dark differ;
/// ringed in the brand colour while it is the choice.
final class HueSwatch: NSButton {
    var light: NSColor = .gray { didSet { needsDisplay = true } }
    var dark: NSColor = .gray { didSet { needsDisplay = true } }
    var selectedRing = false { didSet { needsDisplay = true } }
    private let side: CGFloat

    init(side: CGFloat, label: String, target: AnyObject?, action: Selector?) {
        self.side = side
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        toolTip = label
        setAccessibilityLabel(label)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side + 5).isActive = true
        heightAnchor.constraint(equalToConstant: side + 5).isActive = true
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: side + 5, height: side + 5) }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(ovalIn: circle).addClip()
        light.setFill()
        circle.fill()
        let half = NSBezierPath()
        half.move(to: NSPoint(x: circle.maxX, y: circle.minY))
        half.line(to: NSPoint(x: circle.maxX, y: circle.maxY))
        half.line(to: NSPoint(x: circle.minX, y: circle.maxY))
        half.close()
        dark.setFill()
        half.fill()
        NSGraphicsContext.restoreGraphicsState()
        let rim = NSBezierPath(ovalIn: circle.insetBy(dx: 0.25, dy: 0.25))
        rim.lineWidth = 0.5
        Theme.ink.withAlphaComponent(0.18).setStroke()
        rim.stroke()
        if selectedRing {
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75))
            ring.lineWidth = 1.5
            Theme.brand.setStroke()
            ring.stroke()
        }
    }
    override func accessibilityValue() -> Any? { selectedRing ? "Selected" : nil }
}

/// A slider drawn as the range it sets: a capsule of colour, and a thumb in
/// the chosen colour. Arrow keys and VoiceOver step it by 2%.
final class HueTrack: NSControl {
    /// 0 to 1 along the track.
    var value: Double = 0 { didSet { needsDisplay = true } }
    var colours: [NSColor] = [] { didSet { needsDisplay = true } }
    var thumb: NSColor = .gray { didSet { needsDisplay = true } }
    var dimmed = false { didSet { needsDisplay = true } }
    var onChange: ((Double) -> Void)?
    private let thumbSize: CGFloat = 16

    init(label: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 20).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(label)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let alpha: CGFloat = dimmed ? 0.55 : 1
        let track = NSRect(x: thumbSize / 2 - 2, y: bounds.midY - 4, width: bounds.width - thumbSize + 4, height: 8)
        let capsule = NSBezierPath(roundedRect: track, xRadius: 4, yRadius: 4)
        if let gradient = NSGradient(colors: colours.map { $0.withAlphaComponent(alpha) }) { gradient.draw(in: capsule, angle: 0) }
        capsule.lineWidth = 0.5
        Theme.Pane.hairline.setStroke()
        capsule.stroke()
        let span = max(bounds.width - thumbSize, 1)
        let knob = NSRect(x: CGFloat(min(max(value, 0), 1)) * span, y: bounds.midY - thumbSize / 2, width: thumbSize, height: thumbSize)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35 * alpha)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        thumb.withAlphaComponent(alpha).setFill()
        NSBezierPath(ovalIn: knob).fill()
        NSGraphicsContext.restoreGraphicsState()
        let ring = NSBezierPath(ovalIn: knob.insetBy(dx: 1, dy: 1))
        ring.lineWidth = 2
        NSColor.white.withAlphaComponent(alpha).setStroke()
        ring.stroke()
    }

    override func mouseDown(with event: NSEvent) { track(event) }
    override func mouseDragged(with event: NSEvent) { track(event) }
    private func track(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let span = max(bounds.width - thumbSize, 1)
        set(Double(min(max((point.x - thumbSize / 2) / span, 0), 1)))
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 125: set(max(value - 0.02, 0))
        case 124, 126: set(min(value + 0.02, 1))
        default: super.keyDown(with: event)
        }
    }
    private func set(_ next: Double) { onChange?(next) }
    override func accessibilityPerformIncrement() -> Bool { set(min(value + 0.02, 1)); return true }
    override func accessibilityPerformDecrement() -> Bool { set(max(value - 0.02, 0)); return true }
}

/// A few lines of transcript in one appearance: your bubble, a reply and the
/// composer, in the colours the window will paint (ChatHuePreview).
final class HuePreview: NSView {
    var colours: ChatHues.Resolved? { didSet { needsDisplay = true } }
    let dark: Bool

    init(dark: Bool) {
        self.dark = dark
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 168).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(dark ? "Dark preview" : "Light preview")
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let colours else { return }
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        colours.transcript.setFill()
        card.fill()
        card.lineWidth = 1
        Theme.Pane.hairline.setStroke()
        card.stroke()
        let ink = colours.composerText
        // The brand accent as each appearance shows it.
        let accent = dark ? Theme.rgb(1.0, 0.43, 0.18) : Theme.rgb(0.87, 0.34, 0.1)
        let pad: CGFloat = 12
        var y: CGFloat = pad
        NSAttributedString(string: dark ? "DARK" : "LIGHT", attributes: [.font: Theme.font(9.5, .semibold), .kern: 0.6,
                                                                         .foregroundColor: ink.withAlphaComponent(0.45)])
            .draw(at: NSPoint(x: pad, y: y))
        y += 22
        // Your bubble, on the right.
        let said = NSMutableAttributedString(string: "User: ", attributes: [.font: Theme.font(11.5, .bold), .foregroundColor: colours.text])
        said.append(NSAttributedString(string: "Can you tighten the intro?", attributes: [.font: Theme.font(11.5), .foregroundColor: colours.text]))
        let saidSize = said.size()
        let bubble = NSRect(x: bounds.width - pad - saidSize.width - 20, y: y, width: saidSize.width + 20, height: saidSize.height + 12)
        colours.bubble.setFill()
        NSBezierPath(roundedRect: bubble, xRadius: 11, yRadius: 11).fill()
        said.draw(at: NSPoint(x: bubble.minX + 10, y: bubble.minY + 6))
        y = bubble.maxY + 9
        // The reply, under its dot and name.
        accent.setFill()
        NSBezierPath(ovalIn: NSRect(x: pad, y: y + 4, width: 6, height: 6)).fill()
        NSAttributedString(string: "Reply", attributes: [.font: Theme.font(10, .semibold), .foregroundColor: accent]).draw(at: NSPoint(x: pad + 10, y: y))
        y += 16
        let reply = NSAttributedString(string: "Done. It now opens with what the hub does, then a two-line quick start.",
                                       attributes: [.font: Theme.font(11.5), .foregroundColor: colours.text])
        reply.draw(with: NSRect(x: pad, y: y, width: bounds.width - pad * 2, height: 32), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        // The composer, along the bottom.
        let composer = NSRect(x: pad, y: bounds.height - pad - 28, width: bounds.width - pad * 2, height: 28)
        let plate = NSBezierPath(roundedRect: composer, xRadius: 10, yRadius: 10)
        colours.composer.setFill()
        plate.fill()
        plate.lineWidth = 0.5
        ink.withAlphaComponent(0.13).setStroke()
        plate.stroke()
        NSAttributedString(string: "Message…", attributes: [.font: Theme.font(11.5), .foregroundColor: ink.withAlphaComponent(0.4)])
            .draw(at: NSPoint(x: composer.minX + 10, y: composer.midY - 7.5))
        let send = NSRect(x: composer.maxX - 23, y: composer.midY - 9, width: 18, height: 18)
        ink.setFill()
        NSBezierPath(ovalIn: send).fill()
        let arrow = Symbols.tinted("arrow.up", size: 8.5, weight: .bold, color: colours.composer)
        arrow.draw(in: NSRect(x: send.midX - arrow.size.width / 2, y: send.midY - arrow.size.height / 2, width: arrow.size.width, height: arrow.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// One surface's card: its Light and Dark colours, its name, and whether it is custom.
final class SurfaceCard: NSButton {
    let surface: ChatHueSurface
    var chosen = false { didSet { needsDisplay = true } }
    var custom = false { didSet { needsDisplay = true; setAccessibilityValue(custom ? "Custom" : "Default") } }
    var swatch: (light: NSColor, dark: NSColor) = (.gray, .gray) { didSet { needsDisplay = true } }

    init(_ surface: ChatHueSurface, target: AnyObject?, action: Selector) {
        self.surface = surface
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        setAccessibilityLabel(surface.title)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 40).isActive = true
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        (chosen ? Theme.brand.withAlphaComponent(0.10) : Theme.Pane.raised).setFill()
        shape.fill()
        shape.lineWidth = chosen ? 1 : 0.5
        (chosen ? Theme.brand : Theme.Pane.hairline).setStroke()
        shape.stroke()
        let circle = NSRect(x: 8, y: (bounds.height - 18) / 2, width: 18, height: 18)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(ovalIn: circle).addClip()
        swatch.light.setFill()
        circle.fill()
        let half = NSBezierPath()
        half.move(to: NSPoint(x: circle.maxX, y: circle.minY))
        half.line(to: NSPoint(x: circle.maxX, y: circle.maxY))
        half.line(to: NSPoint(x: circle.minX, y: circle.maxY))
        half.close()
        swatch.dark.setFill()
        half.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSAttributedString(string: surface.shortTitle, attributes: [.font: Theme.font(11.5, .semibold), .foregroundColor: Theme.ink])
            .draw(at: NSPoint(x: 33, y: 5))
        NSAttributedString(string: custom ? "Custom" : "Default",
                           attributes: [.font: Theme.font(10), .foregroundColor: custom ? Theme.brand : Theme.secondaryInk])
            .draw(at: NSPoint(x: 33, y: 21))
    }
}

final class ColoursWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: ColoursWindowController?

    static func show() {
        let controller = shared ?? ColoursWindowController()
        shared = controller
        controller.refresh()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }
    /// Built without showing it, for snapshots and tests.
    static func make() -> ColoursWindowController { ColoursWindowController() }

    /// Where the tracks sit for a surface still on Default; moving one makes it custom.
    static let start = ChatHue(hue: 215, intensity: 0.45)

    private(set) var surface = ChatHueSurface.transcript
    private let lightPreview = HuePreview(dark: false), darkPreview = HuePreview(dark: true)
    private var cards: [SurfaceCard] = []
    private let editorTitle = Make.label("", Theme.font(13, .semibold), Theme.ink)
    private let editorValue = Make.label("", Theme.font(11), Theme.secondaryInk)
    private lazy var reset = Make.button("Reset", target: self, action: #selector(resetSurface(_:)))
    private lazy var resetAll = Make.button("Reset All", target: self, action: #selector(resetEverything(_:)))
    private lazy var done = Make.button("Done", target: self, action: #selector(closeWindow(_:)))
    private lazy var defaultSwatch = HueSwatch(side: 22, label: "Default", target: self, action: #selector(chooseDefault(_:)))
    private var presets: [HueSwatch] = []
    private let hueTrack = HueTrack(label: "Hue"), intensityTrack = HueTrack(label: "Intensity")
    private let hueValue = Make.label("", .monospacedSystemFont(ofSize: 10.5, weight: .regular), Theme.secondaryInk)
    private let intensityValue = Make.label("", .monospacedSystemFont(ofSize: 10.5, weight: .regular), Theme.secondaryInk)
    private let contrast = Column(spacing: 4)

    static let width: CGFloat = 560

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        super.init(window: window)
        window.title = "Custom Colours"
        window.isReleasedWhenClosed = false
        window.backgroundColor = Theme.surface
        window.delegate = self
        build(in: window)
        for name in [Hues.changed, Glass.changed, Appearance.changed] {
            NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
        }
        refresh()
        window.center()
    }
    required init?(coder: NSCoder) { nil }

    private func build(in window: NSWindow) {
        let title = Column(spacing: 2)
        title.add(Make.label("Custom Colours", Theme.font(15, .semibold), Theme.ink))
        title.add(Make.label("Pick a hue for each surface; its brightness follows Light and Dark.", Theme.font(11), Theme.secondaryInk, lines: 0))
        for button in [reset, resetAll, done] { button.controlSize = .small }
        done.keyEquivalent = "\u{1b}"
        let header = Make.stack(.horizontal, spacing: 8, [title, Make.spacer(), resetAll, done], alignment: .top)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let previews = Make.stack(.horizontal, spacing: 10, [lightPreview, darkPreview])
        previews.distribution = .fillEqually

        cards = ChatHueSurface.allCases.map { SurfaceCard($0, target: self, action: #selector(chooseSurface(_:))) }
        let surfaces = Make.stack(.horizontal, spacing: 8, cards)
        surfaces.distribution = .fillEqually

        presets = ChatHue.presets.map { preset in
            let swatch = HueSwatch(side: 22, label: preset.name, target: self, action: #selector(choosePreset(_:)))
            swatch.light = preset.hue.vivid
            swatch.dark = preset.hue.vivid
            swatch.identifier = NSUserInterfaceItemIdentifier(preset.name)
            return swatch
        }
        let divider = FillView(Theme.Pane.hairline)
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        divider.heightAnchor.constraint(equalToConstant: 18).isActive = true
        let swatches = Make.stack(.horizontal, spacing: 6, [defaultSwatch, divider] + presets + [Make.spacer()])
        swatches.setCustomSpacing(9, after: defaultSwatch)
        swatches.setCustomSpacing(9, after: divider)

        hueTrack.colours = stride(from: 0.0, through: 360, by: 30).map { ChatHue(hue: $0, intensity: 0.75).vivid }
        hueTrack.onChange = { [weak self] in self?.store(hue: $0 * 359) }
        intensityTrack.onChange = { [weak self] in self?.store(intensity: $0) }
        func trackRow(_ name: String, _ track: HueTrack, _ value: NSTextField) -> NSStackView {
            let label = Make.label(name, Theme.font(11), Theme.secondaryInk)
            label.widthAnchor.constraint(equalToConstant: 58).isActive = true
            value.alignment = .right
            value.widthAnchor.constraint(equalToConstant: 36).isActive = true
            track.setContentHuggingPriority(.defaultLow, for: .horizontal)
            return Make.stack(.horizontal, spacing: 10, [label, track, value])
        }

        let editor = SettingsCard()
        editor.column.spacing = 10
        editor.column.add(Make.stack(.horizontal, spacing: 8, [editorTitle, editorValue, Make.spacer(), reset], alignment: .firstBaseline))
        editor.column.add(swatches)
        editor.column.add(trackRow("Hue", hueTrack, hueValue))
        editor.column.add(trackRow("Intensity", intensityTrack, intensityValue))

        let column = Column(spacing: 14, insets: NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20))
        column.add(header)
        column.add(previews)
        column.add(surfaces)
        column.add(editor)
        column.add(contrast)
        let content = FillView(Theme.pane)
        content.embed(column)
        GlassBackdrop(.pane).install(in: content)
        content.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        window.contentView = content
    }

    /// The choices as they stand: previews, cards, the editor and the contrast note.
    func refresh() {
        let hues = Hues.current, glass = Glass.isOn
        let light = hues.resolved(dark: false, base: Theme.hueBase(dark: false, glass: glass))
        let dark = hues.resolved(dark: true, base: Theme.hueBase(dark: true, glass: glass))
        lightPreview.colours = light
        darkPreview.colours = dark
        for card in cards {
            card.chosen = card.surface == surface
            card.custom = hues[card.surface] != nil
            card.swatch = (Self.colour(card.surface, light), Self.colour(card.surface, dark))
        }
        let choice = hues[surface], shown = choice ?? Self.start
        editorTitle.stringValue = surface.title
        editorValue.stringValue = choice == nil ? "Default" : "\(Int(shown.hue))° · \(Int((shown.intensity * 100).rounded()))%"
        reset.isEnabled = choice != nil
        resetAll.isEnabled = !hues.isDefault
        let fallback = (light: ChatHues().resolved(dark: false, base: Theme.hueBase(dark: false, glass: glass)),
                        dark: ChatHues().resolved(dark: true, base: Theme.hueBase(dark: true, glass: glass)))
        defaultSwatch.light = Self.colour(surface, fallback.light)
        defaultSwatch.dark = Self.colour(surface, fallback.dark)
        defaultSwatch.selectedRing = choice == nil
        for (swatch, preset) in zip(presets, ChatHue.presets) { swatch.selectedRing = choice == preset.hue }
        // On Default the tracks wait, dimmed, at a starting hue; moving one makes the surface custom.
        hueTrack.value = shown.hue / 359
        hueTrack.thumb = ChatHue(hue: shown.hue, intensity: 0.75).vivid
        hueTrack.dimmed = choice == nil
        hueTrack.setAccessibilityValue("\(Int(shown.hue))°")
        hueValue.stringValue = "\(Int(shown.hue))°"
        intensityTrack.value = shown.intensity
        intensityTrack.colours = [ChatHue(hue: shown.hue, intensity: 0).vivid, ChatHue(hue: shown.hue, intensity: 1).vivid]
        intensityTrack.thumb = shown.vivid
        intensityTrack.dimmed = choice == nil
        intensityTrack.setAccessibilityValue("\(Int((shown.intensity * 100).rounded()))%")
        intensityValue.stringValue = "\(Int((shown.intensity * 100).rounded()))%"
        contrast.removeAll()
        let issues = hues.contrastIssues { Theme.hueBase(dark: $0, glass: glass) }
        if !issues.isEmpty {
            for issue in issues {
                let line = NSMutableAttributedString(attributedString: InlineGlyph.symbol("exclamationmark.triangle.fill", tint: .warn, size: 10,
                                                                                         beside: Theme.font(11)))
                line.append(NSAttributedString(string: " " + issue.message, attributes: [.font: Theme.font(11), .foregroundColor: Theme.contextWarn]))
                let label = NSTextField(labelWithAttributedString: line)
                contrast.add(label)
            }
            contrast.add(Make.label("Your colours are kept as chosen. A lower intensity or another hue raises the contrast.",
                                    Theme.font(10.5), Theme.secondaryInk, lines: 0))
        } else if !hues.isDefault {
            contrast.add(Make.label("Text contrast holds in Light and Dark.", Theme.font(11), Theme.secondaryInk))
        }
        if let content = window?.contentView { window?.setContentSize(content.fittingSize) }
    }

    @objc private func changed(_ note: Notification) { refresh() }

    private static func colour(_ surface: ChatHueSurface, _ colours: ChatHues.Resolved) -> NSColor {
        switch surface {
        case .transcript: return colours.transcript
        case .text: return colours.text
        case .composer: return colours.composer
        case .bubble: return colours.bubble
        }
    }

    // MARK: Choosing

    @objc private func chooseSurface(_ sender: SurfaceCard) {
        surface = sender.surface
        refresh()
    }
    @objc private func chooseDefault(_ sender: Any?) { Hues.set(nil, for: surface) }
    @objc private func choosePreset(_ sender: HueSwatch) {
        guard let preset = ChatHue.presets.first(where: { $0.name == sender.identifier?.rawValue }) else { return }
        Hues.set(preset.hue, for: surface)
    }
    private func store(hue: Double) {
        let shown = Hues.current[surface] ?? Self.start
        Hues.set(ChatHue(hue: hue, intensity: shown.intensity), for: surface)
    }
    private func store(intensity: Double) {
        let shown = Hues.current[surface] ?? Self.start
        Hues.set(ChatHue(hue: shown.hue, intensity: intensity), for: surface)
    }
    @objc private func resetSurface(_ sender: Any?) { Hues.set(nil, for: surface) }
    @objc private func resetEverything(_ sender: Any?) { Hues.resetAll() }
    @objc private func closeWindow(_ sender: Any?) { window?.performClose(nil) }

    // MARK: Test access

    func choose(_ surface: ChatHueSurface) { self.surface = surface; refresh() }
    var cardsShown: [String] { cards.map { $0.surface.shortTitle + ": " + ($0.custom ? "Custom" : "Default") } }
    var contrastShown: [String] { contrast.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue } }
}
