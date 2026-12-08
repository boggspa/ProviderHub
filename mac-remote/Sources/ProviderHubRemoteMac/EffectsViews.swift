import AppKit

/// Seasonal touches and the living sky, the Mac app's two Appearance
/// switches (Settings ▸ Appearance there, View here). Both start off, as on
/// the Mac: this Mac may be old, and every frame is drawn on its processor.
enum Effects {
    /// Posted when either switch or the season changes; the panes redraw.
    static let changed = Notification.Name("ProviderHubRemote.effectsChanged")
    /// The Mac app's own keys, in this app's preferences.
    static let seasonalKey = "chatSeasonalTouches", seasonKey = "chatSeasonalTheme", skyKey = "chatSkyEffects"

    private static var preferences: UserDefaults = .standard
    /// Set by snapshots: a season to show (nil follows the switch), and the sky.
    static var forcedSeason: ChatSeason?? { didSet { post() } }
    static var forcedSky: Bool? { didSet { post() } }

    static func start(preferences: UserDefaults) { self.preferences = preferences }

    static var seasonalEnabled: Bool {
        get { preferences.bool(forKey: seasonalKey) }
        set { preferences.set(newValue, forKey: seasonalKey); post() }
    }
    static var choice: ChatSeasonChoice {
        get { ChatSeasonChoice(rawValue: preferences.string(forKey: seasonKey) ?? "") ?? .auto }
        set { preferences.set(newValue.rawValue, forKey: seasonKey); post() }
    }
    static var skyEnabled: Bool {
        get { forcedSky ?? preferences.bool(forKey: skyKey) }
        set { preferences.set(newValue, forKey: skyKey); post() }
    }

    /// The season drawn now, or nil while seasonal touches are off.
    static var season: ChatSeason? {
        if let forcedSeason { return forcedSeason }
        guard seasonalEnabled else { return nil }
        return choice.pinnedSeason ?? calendarSeason()
    }

    static func calendarSeason(_ date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> ChatSeason {
        switch calendar.component(.month, from: date) {
        case 3...5: return .spring
        case 6...8: return .summer
        case 9...11: return .autumn
        default: return .winter
        }
    }

    /// Anything is drawn behind the reading pane, so it must let it through.
    static var drawsBehind: Bool { season != nil || skyEnabled }

    private static func post() { NotificationCenter.default.post(name: changed, object: nil) }
}

/// A view that redraws on its own clock while it shows, the app is in front,
/// its window is visible and Reduce Motion is off: the Mac's TimelineView.
class AnimatedEffectView: NSView {
    private var timer: Timer?
    /// Frames a second; slow scenes ask for few.
    var fps: Double { 20 }
    /// Whether this view has anything to animate at all.
    var animates: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification, Effects.changed] {
            center.addObserver(self, selector: #selector(stateChanged(_:)), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(stateChanged(_:)),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { nil }
    deinit { timer?.invalidate() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    @objc func stateChanged(_ note: Notification) {
        needsDisplay = true
        schedule()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(stateChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        schedule()
    }
    override func viewDidHide() { super.viewDidHide(); schedule() }
    override func viewDidUnhide() { super.viewDidUnhide(); needsDisplay = true; schedule() }

    /// One frame: what changed is drawn again.
    func tick() { needsDisplay = true }

    /// The clock the animation runs on: still under Reduce Motion.
    var now: Double { Theme.reducesMotion ? 12 : Date().timeIntervalSinceReferenceDate }

    func schedule() {
        let wanted = animates && window != nil && !isHiddenOrHasHiddenAncestor && NSApp?.isActive != false && !Theme.reducesMotion
            && window?.occlusionState.contains(.visible) != false
        guard wanted != (timer != nil) else { return }
        timer?.invalidate(); timer = nil
        guard wanted else { return }
        let timer = Timer(timeInterval: 1 / fps, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 0.25 / fps
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}

/// The sky behind the chat on screen, under the seasonal particles: from the
/// New Thread room on through its thread, where the transcript lets it show.
final class SkyBackdropView: AnimatedEffectView {
    /// A chat is on show, new or under way. The Mac keeps its sky to the New
    /// Thread room; here it stays part of the thread's pane once the chat starts.
    var behindChat = false { didSet { if behindChat != oldValue { needsDisplay = true; schedule() } } }
    /// The chat has a thread on screen (past the New Thread room): text sits
    /// over the sky, so the sky takes a wash of the paper where it would
    /// otherwise make that text hard to read.
    var behindThread = false { didSet { if behindThread != oldValue { needsDisplay = true } } }
    private var shows: Bool { behindChat && Effects.skyEnabled }
    /// For tests: whether the sky draws now.
    var isShowing: Bool { shows }
    // The sky moves slowly; a few frames a second is smooth enough and spares an old processor.
    override var fps: Double { 8 }
    override var animates: Bool { shows }

    override func draw(_ dirtyRect: NSRect) {
        guard shows, let context = NSGraphicsContext.current?.cgContext else { return }
        let date = Theme.reducesMotion ? (Calendar.autoupdatingCurrent.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()) : Date()
        let scene = ChatSkyScene.compute(at: date)
        SkyPainter.paint(context, size: bounds.size, scene: scene, elapsed: date.timeIntervalSinceReferenceDate)
        guard behindThread, let ink = Theme.prose.usingColorSpace(.sRGB), let paper = Theme.paper.usingColorSpace(.sRGB) else { return }
        let wash = SkyWash.alpha(scene, ink: ink, paper: paper)
        guard wash > 0 else { return }
        paper.withAlphaComponent(CGFloat(wash)).setFill()
        bounds.fill(using: .sourceOver)
    }
}

/// How much of the paper a thread lays over the sky, so its text keeps
/// 4.5:1 against every band of the sky's gradient. The sky follows the
/// clock and the text the appearance: a night sky behind Dark's light ink
/// needs almost none, the same sky behind Light's dark ink most of it.
enum SkyWash {
    static func alpha(_ scene: ChatSkyScene, ink: NSColor, paper: NSColor, minimum: Double = ChatContrast.minimum) -> Double {
        let bands: [NSColor] = [scene.top, scene.upper, scene.mid, scene.horizon].map(color)
        // The least paper that lifts the worst band to the minimum, in steps of 5%.
        for step in 0...20 {
            let alpha = Double(step) / 20
            let washed = bands.map { ChatContrast.composite(paper.withAlphaComponent(CGFloat(alpha)), over: $0) }
            if washed.allSatisfy({ ChatContrast.ratio(ink, $0) >= minimum }) { return alpha }
        }
        return 1
    }

    private static func color(_ rgb: ChatSkyRGB) -> NSColor {
        let red = CGFloat(rgb.r / 255), green = CGFloat(rgb.g / 255), blue = CGFloat(rgb.b / 255)
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }
}

/// Snow, petals, fireflies or leaves drifting across the reading pane.
final class SeasonalBackdropView: AnimatedEffectView {
    override var fps: Double { 24 }
    override var animates: Bool { Effects.season != nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let season = Effects.season, let context = NSGraphicsContext.current?.cgContext else { return }
        SeasonPainter.particles(context, size: bounds.size, season: season, elapsed: now, dark: Theme.isDark)
    }
}

/// What rests on the composer's top edge: settled snow (or petals, a sunlit
/// rim, leaves) and in winter the little fir. It overhangs the composer, so
/// it stands over its neighbours and lets every click through.
final class ComposerTrimView: AnimatedEffectView {
    /// The composer it rests on; its card is read when drawing, after layout.
    weak var composer: NSView?
    private var card: NSRect {
        guard let composer, !composer.isHiddenOrHasHiddenAncestor, composer.window != nil else { return .zero }
        return convert(composer.bounds, from: composer).insetBy(dx: 0.5, dy: 0.5)
    }
    // The icicles drip and the crest glints; nothing else moves.
    override var fps: Double { 10 }
    override var animates: Bool { Effects.season == .winter }
    /// Only the strip along the card's top edge moves.
    override func tick() {
        setNeedsDisplay(NSRect(x: card.minX - 4, y: card.minY - SeasonPainter.rimY - 2, width: card.width + 8, height: SeasonPainter.capHeight + 4))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let season = Effects.season, card.width > 48, let context = NSGraphicsContext.current?.cgContext else { return }
        let dark = Theme.isDark
        if season == .winter {
            // Under the snow, so the drift buries its trunk.
            context.saveGState()
            context.translateBy(x: card.maxX - SeasonPainter.firTrailingInset - SeasonPainter.firSize.width,
                                y: card.minY - SeasonPainter.firSize.height + SeasonPainter.firSink)
            SeasonPainter.fir(context, dark: dark)
            context.restoreGState()
        }
        context.saveGState()
        context.translateBy(x: card.minX, y: card.minY - SeasonPainter.rimY)
        SeasonPainter.cap(context, width: card.width, season: season, t: Theme.reducesMotion ? 0 : now, dark: dark, radius: Theme.Radius.composer)
        context.restoreGState()
    }
}

/// "Hide snow ×": turns seasonal touches off in one click, as on the Mac.
final class SeasonHidePill: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(hide(_:))
        toolTip = "Hide seasonal touches (turn them on again from View ▸ Seasonal Touches)"
        translatesAutoresizingMaskIntoConstraints = false
        NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: Effects.changed, object: nil)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil))
        changed(nil)
    }
    required init?(coder: NSCoder) { nil }

    /// One pill a window: an added chat pane leaves it to the window's own.
    var allowed = true { didSet { changed(nil) } }
    private var label: String { Effects.season?.hideLabel ?? "" }
    @objc private func changed(_ note: Notification?) {
        isHidden = Effects.season == nil || !allowed
        setAccessibilityLabel(label)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }
    @objc private func hide(_ sender: Any?) { Effects.seasonalEnabled = false }

    private var attributed: NSAttributedString {
        NSAttributedString(string: label, attributes: [.font: Theme.font(11, .medium), .foregroundColor: hovering ? Theme.ink : Theme.secondaryInk])
    }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(attributed.size().width) + 20 + 13, height: 22)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let capsule = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        let alpha: CGFloat = hovering ? 1 : 0.76
        Theme.composerFill.withAlphaComponent((hovering ? 0.92 : 0.72) * alpha).setFill()
        capsule.fill()
        (hovering ? Theme.composerRimFocused : Theme.composerRim).withAlphaComponent(alpha).setStroke()
        capsule.lineWidth = 0.65
        capsule.stroke()
        let text = attributed
        let size = text.size()
        text.draw(at: NSPoint(x: 10, y: (bounds.height - size.height) / 2))
        let cross = Symbols.tinted("xmark", size: 8.5, weight: .semibold, color: (hovering ? Theme.ink : Theme.secondaryInk).withAlphaComponent(0.75))
        cross.draw(in: NSRect(x: 10 + size.width + 5, y: (bounds.height - cross.size.height) / 2, width: cross.size.width, height: cross.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}
