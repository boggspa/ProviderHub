import AppKit

// Adapted from AVCMeterKit's PoorMansGlassBackground.

/// Whether the window's chrome is glass, as the Mac app's Glass style draws it,
/// or the opaque paint every surface had before. Glass is on unless the
/// person turns it off (View ▸ Glass Effects) or asks macOS to reduce
/// transparency, which turns it off for as long as it is asked.
enum Glass {
    /// Posted when glass turns on or off; every surface redraws.
    static let changed = Notification.Name("ProviderHubRemote.glassChanged")
    static let preferenceKey = "remote-glass-effects"

    /// How a behind-window blur shows: `live` leaves it to the window server.
    /// For snapshots, which have no desktop behind them, `backdrop` lets a
    /// stand-in show instead, and `flat` paints the solid colour a GPU without
    /// blur leaves in its place, so the static layers can be judged on their own.
    enum Render { case live, backdrop, flat }
    static var render = Render.live

    /// Read by colours at draw time, so it is a stored flag, not a lookup.
    private(set) static var isOn = false
    /// Set by snapshots and tests; nil follows the preference and the system.
    static var forced: Bool? { didSet { refresh() } }
    private static var preferences: UserDefaults = .standard
    private static var watching = false

    static var preferred: Bool {
        get { preferences.object(forKey: preferenceKey) as? Bool ?? true }
        set { preferences.set(newValue, forKey: preferenceKey); refresh() }
    }
    static var reducedTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }

    /// Follows the preference and the system's Reduce Transparency from now on.
    static func start(preferences: UserDefaults) {
        self.preferences = preferences
        if !watching {
            watching = true
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                              object: nil, queue: .main) { _ in refresh() }
        }
        refresh()
    }

    static func refresh() {
        let next = forced ?? (preferred && !reducedTransparency)
        guard next != isOn else { return }
        isOn = next
        NotificationCenter.default.post(name: changed, object: nil)
    }

    /// Every view under `view` draws again: colours that read `isOn` resolve anew.
    static func redraw(_ view: NSView) {
        view.needsDisplay = true
        view.subviews.forEach(redraw)
    }
}

/// A scroll view on a pane: its background is the pane's opaque surface
/// while glass is off, and nothing while it is on, so the glass shows.
final class PaneScrollView: NSScrollView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        backgroundColor = Theme.surface
        NotificationCenter.default.addObserver(self, selector: #selector(glassChanged(_:)), name: Glass.changed, object: nil)
        apply()
    }
    required init?(coder: NSCoder) { nil }
    @objc private func glassChanged(_ note: Notification) { apply() }
    private func apply() { drawsBackground = !Glass.isOn }
}

/// What a surface is, which sets its tint and how much sheen it takes.
enum GlassStyle {
    /// The sidebar and the inspector: one step off the glass, as the Mac's panes.
    case pane
    /// The header band over the transcript.
    case bar
    /// A sheet: floats, so it takes a rim and a stronger crest.
    case float
    /// A popover: floats too, inside the edge the popover draws itself.
    case popover

    var floats: Bool { self == .float || self == .popover }
}

/// A glass backdrop: the window server's behind-window blur, then static
/// layers drawn once (tint, a cool/warm chroma wash, the specular crest, a
/// frost haze, grain and, on a floating surface, a rim). Nothing animates and
/// nothing updates per frame: it redraws only when its size or appearance
/// changes. Placed under a surface's content; hidden while glass is off.
final class GlassBackdrop: NSView {
    /// How often any glass has drawn its layers: the tests check that a
    /// streamed reply never makes it draw them again.
    static var sheenDraws = 0
    let style: GlassStyle
    var radius: CGFloat { didSet { sheen.radius = radius; sheen.needsDisplay = true } }
    private let blur = NSVisualEffectView()
    private let sheen: GlassSheen

    init(_ style: GlassStyle, radius: CGFloat = 0) {
        self.style = style
        self.radius = radius
        sheen = GlassSheen(style, radius: radius)
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.isEmphasized = false
        blur.autoresizingMask = [.width, .height]
        sheen.autoresizingMask = [.width, .height]
        addSubview(blur)
        addSubview(sheen)
        setAccessibilityElement(false)
        NotificationCenter.default.addObserver(self, selector: #selector(glassChanged(_:)), name: Glass.changed, object: nil)
        apply()
    }
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Puts the backdrop under every other subview of `surface`, filling it.
    func install(in surface: NSView) {
        frame = surface.bounds
        surface.addSubview(self, positioned: .below, relativeTo: nil)
    }

    @objc private func glassChanged(_ note: Notification) { apply() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        apply()
    }

    private func apply() {
        isHidden = !Glass.isOn
        // The Mac's window glass: HUD on dark, popover glass on light.
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        blur.material = dark ? .hudWindow : .popover
        blur.isHidden = Glass.render != .live
        sheen.needsDisplay = true
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        // No implicit animation: the layers follow the frame in the same pass.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blur.frame = bounds
        sheen.frame = bounds
        CATransaction.commit()
    }
}

/// The static layers over the blur, drawn with Core Graphics into the view's
/// own backing: one bitmap the window server composites, so a GPU without
/// Metal has nothing to blend per frame, and a snapshot draws exactly what the
/// screen shows.
private final class GlassSheen: NSView {
    let style: GlassStyle
    var radius: CGFloat

    init(_ style: GlassStyle, radius: CGFloat) {
        self.style = style
        self.radius = radius
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, bounds.width > 1, bounds.height > 1 else { return }
        GlassBackdrop.sheenDraws += 1
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let shape = CGPath(roundedRect: bounds, cornerWidth: min(radius, bounds.width / 2), cornerHeight: min(radius, bounds.height / 2), transform: nil)
        context.saveGState()
        context.addPath(shape)
        context.clip()
        let tints = GlassTints(style: style, dark: dark)

        // Where the GPU draws no blur, the material is a solid colour. Drawn
        // here only to judge the layers on it (Glass.render = .flat).
        if Glass.render == .flat {
            context.setFillColor(tints.flat.cgColor)
            context.fill(bounds)
        }
        // 1. The tint the Mac lays over its window glass, and the pane's step off it.
        context.setFillColor(tints.scrim.cgColor)
        context.fill(bounds)
        if let wash = tints.wash {
            context.setFillColor(wash.cgColor)
            context.fill(bounds)
        }
        // 2. Chroma: a cool wash from the bottom left to a warm one at the top right.
        linear(context, [tints.cool, tints.neutral, tints.warm], [0, 0.46, 1],
               from: CGPoint(x: bounds.minX, y: bounds.maxY), to: CGPoint(x: bounds.maxX, y: bounds.minY), blend: .overlay)
        // 3. The specular crest along the top edge, as light catching curved glass.
        linear(context, [tints.crest, tints.crestFade, tints.crestFade.withAlphaComponent(0)], [0, 0.2, 1],
               from: CGPoint(x: bounds.midX, y: bounds.minY), to: CGPoint(x: bounds.midX, y: min(bounds.maxY, bounds.minY + max(120, bounds.height * 0.54))),
               blend: .screen)
        // 4. Frost: a haze deepening toward the bottom left.
        linear(context, [tints.haze, tints.haze.withAlphaComponent(tints.haze.alphaComponent * 0.42), tints.haze.withAlphaComponent(0)], [0, 0.48, 1],
               from: CGPoint(x: bounds.minX, y: bounds.maxY), to: CGPoint(x: bounds.maxX, y: bounds.minY), blend: .softLight)
        // 5. Grain, so the gradients do not band.
        if let grain = GlassGrain.tile {
            context.saveGState()
            context.setAlpha(tints.grain)
            context.setBlendMode(.softLight)
            context.draw(grain, in: CGRect(x: 0, y: 0, width: grain.width, height: grain.height), byTiling: true)
            context.restoreGState()
        }
        context.restoreGState()
        // 6. A floating surface's rim: an outer line and an inner light.
        if style == .float {
            context.saveGState()
            context.addPath(CGPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), cornerWidth: max(0, radius - 0.5), cornerHeight: max(0, radius - 0.5), transform: nil))
            context.setStrokeColor(tints.rim.cgColor)
            context.setLineWidth(1)
            context.strokePath()
            context.addPath(CGPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), cornerWidth: max(0, radius - 1.5), cornerHeight: max(0, radius - 1.5), transform: nil))
            context.setStrokeColor(tints.innerRim.cgColor)
            context.setLineWidth(1)
            context.setBlendMode(.screen)
            context.strokePath()
            context.restoreGState()
        }
    }

    private func linear(_ context: CGContext, _ colors: [NSColor], _ locations: [CGFloat], from: CGPoint, to: CGPoint, blend: CGBlendMode) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let gradient = CGGradient(colorsSpace: space, colors: colors.map { ($0.usingColorSpace(.sRGB) ?? $0).cgColor } as CFArray,
                                        locations: locations) else { return }
        context.saveGState()
        context.setBlendMode(blend)
        context.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }
}

/// The tints for one surface in one appearance. The scrim and the pane wash
/// are the Mac's (HubTheme.Semantic.glassScrim, HubTheme.Glass.pane); the
/// chroma, crest, haze and grain are the poor man's glass, kept faint enough
/// that a blur drawn flat still reads as a surface meant to look like that.
struct GlassTints {
    var flat: NSColor, scrim: NSColor, wash: NSColor?
    var cool: NSColor, neutral: NSColor, warm: NSColor
    var crest: NSColor, crestFade: NSColor, haze: NSColor
    var grain: CGFloat, rim: NSColor, innerRim: NSColor

    init(style: GlassStyle, dark: Bool) {
        let black = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1), white = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let floating = style.floats
        flat = dark ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.18, alpha: 1) : NSColor(srgbRed: 0.91, green: 0.91, blue: 0.92, alpha: 1)
        // The Mac veils its glass at 75% so text holds on a busy wallpaper.
        // A popover or sheet floats over the window, not the desktop: less veil.
        scrim = (dark ? black : white).withAlphaComponent(floating ? 0.55 : 0.75)
        wash = style == .pane ? (dark ? white.withAlphaComponent(0.07) : black.withAlphaComponent(0.06)) : nil
        cool = NSColor(srgbRed: 0.34, green: 0.84, blue: 0.98, alpha: (floating ? 0.095 : 0.055) * (dark ? 0.72 : 0.5))
        neutral = black.withAlphaComponent((floating ? 0.018 : 0.013) * 0.72)
        warm = NSColor(srgbRed: 1, green: 0.63, blue: 0.34, alpha: (floating ? 0.075 : 0.045) * (dark ? 0.72 : 0.5))
        crest = white.withAlphaComponent(dark ? (floating ? 0.12 : 0.09) : (floating ? 0.5 : 0.35))
        crestFade = black.withAlphaComponent(dark ? (floating ? 0.06 : 0.035) : 0.015)
        haze = black.withAlphaComponent(dark ? (floating ? 0.065 : 0.11) : 0.04)
        grain = dark ? 0.035 : 0.025
        rim = dark ? white.withAlphaComponent(0.16) : black.withAlphaComponent(0.12)
        innerRim = white.withAlphaComponent(dark ? 0.06 : 0.45)
    }
}

/// A small grey noise tile, made once.
enum GlassGrain {
    static let tile: CGImage? = {
        let side = 128
        var pixels = [UInt8](repeating: 0, count: side * side)
        var state: UInt32 = 42
        for index in pixels.indices {
            state = 1_664_525 &* state &+ 1_013_904_223
            pixels[index] = 110 &+ UInt8(truncatingIfNeeded: (state >> 24) % 36)
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: side,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }()
}
