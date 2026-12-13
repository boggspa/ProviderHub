import AppKit
import SwiftUI

// Seasonal touches for Provider Hub Chat: subtle seasonal themes with
// calendar-aware defaults (Winter snow & frost in Dec–Feb, Spring blossom
// petals, Summer warm fireflies, Autumn drifting leaves), an Appearance
// settings toggle + season override, and a quiet one-click dismiss pill.
//
// All particle motion uses pure analytical functions of elapsed time inside
// SwiftUI Canvas, paused automatically when Reduce Motion is enabled, when
// seasonal touches are off, or while the host is hidden or inactive.

/// The active seasonal atmosphere rendered across the chat pane and composer.
enum ChatSeason: String, CaseIterable, Equatable, Sendable, Identifiable {
    case winter
    case spring
    case summer
    case autumn

    var id: String { rawValue }

    var title: String {
        switch self {
        case .winter: "Winter"
        case .spring: "Spring"
        case .summer: "Summer"
        case .autumn: "Autumn"
        }
    }

    var symbol: String {
        switch self {
        case .winter: "snowflake"
        case .spring: "camera.macro"
        case .summer: "sun.max"
        case .autumn: "leaf"
        }
    }

    /// Label shown on the quiet dismiss pill in the upper-right of the chat pane.
    var hideLabel: String {
        switch self {
        case .winter: "Hide snow"
        case .spring: "Hide petals"
        case .summer: "Hide glow"
        case .autumn: "Hide leaves"
        }
    }

    /// Short description shown in Appearance settings.
    var summary: String {
        switch self {
        case .winter: "Falling snow, composer frost and a settled snowdrift"
        case .spring: "Drifting cherry blossom petals and soft floral accents"
        case .summer: "Warm drifting fireflies and a subtle sunlit shimmer"
        case .autumn: "Drifting autumn leaves and warm seasonal trim"
        }
    }
}

/// User preference in Appearance settings: follow the calendar automatically
/// or pin a specific seasonal theme year-round.
enum ChatSeasonChoice: String, CaseIterable, Equatable, Sendable, Identifiable {
    case auto
    case winter
    case spring
    case summer
    case autumn

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Auto"
        case .winter: "Winter"
        case .spring: "Spring"
        case .summer: "Summer"
        case .autumn: "Autumn"
        }
    }

    var pinnedSeason: ChatSeason? {
        switch self {
        case .auto: nil
        case .winter: .winter
        case .spring: .spring
        case .summer: .summer
        case .autumn: .autumn
        }
    }
}

/// Current seasonal preferences, injected once per window from UserDefaults.
struct ChatSeasonal: Equatable, Sendable {
    /// Beside hubAppearance and hubWindowStyle. No dots: @AppStorage observes
    /// UserDefaults by key path.
    static let enabledKey = "chatSeasonalTouches"
    static let choiceKey = "chatSeasonalTheme"
    static let defaultEnabled = false

    var enabled: Bool = Self.defaultEnabled
    var choice: ChatSeasonChoice = .auto

    var activeSeason: ChatSeason? {
        Self.resolve(enabled: enabled, choice: choice)
    }

    /// Resolve the meteorological season from a calendar date.
    static func season(for date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> ChatSeason {
        let month = calendar.component(.month, from: date)
        switch month {
        case 3...5: return .spring
        case 6...8: return .summer
        case 9...11: return .autumn
        default: return .winter
        }
    }

    static func resolve(enabled: Bool, choice: ChatSeasonChoice, date: Date = Date(),
                        calendar: Calendar = .autoupdatingCurrent) -> ChatSeason? {
        guard enabled else { return nil }
        return choice.pinnedSeason ?? season(for: date, calendar: calendar)
    }

    static func resolve(enabled: Bool, choiceRaw: String, date: Date = Date(),
                        calendar: Calendar = .autoupdatingCurrent) -> ChatSeason? {
        resolve(enabled: enabled, choice: ChatSeasonChoice(rawValue: choiceRaw) ?? .auto, date: date, calendar: calendar)
    }

    /// Concise caption for the Appearance settings toggle row.
    static func settingsSubtitle(enabled: Bool, choice: ChatSeasonChoice, date: Date = Date(),
                                 calendar: Calendar = .autoupdatingCurrent) -> String {
        guard enabled else {
            return "Subtle seasonal touches across the chat window are off."
        }
        let resolved = choice.pinnedSeason ?? season(for: date, calendar: calendar)
        let detail = resolved.summary.prefix(1).lowercased() + resolved.summary.dropFirst()
        if choice == .auto {
            return "\(resolved.title) active (Auto) — \(detail)."
        }
        return "\(resolved.summary)."
    }
}

// MARK: - Environment

private struct ChatSeasonalKey: EnvironmentKey { static let defaultValue = ChatSeasonal() }

extension EnvironmentValues {
    /// Injected once per window from UserDefaults; split panes' hosting
    /// controllers inherit it, so a settings toggle updates every pane live.
    var chatSeasonal: ChatSeasonal {
        get { self[ChatSeasonalKey.self] }
        set { self[ChatSeasonalKey.self] = newValue }
    }
}

/// The hub keeps inactive tabs mounted, and split panes have their own
/// hosting controllers. Observe each host once for all of its animations.
struct ChatAnimationVisibility: ViewModifier {
    @State private var visible = false
    @State private var appActive = NSApp?.isActive ?? false

    func body(content: Content) -> some View {
        content
            .environment(\.chatAnimationsActive, visible && appActive)
            .background { Probe(visible: $visible).allowsHitTesting(false).accessibilityHidden(true) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                appActive = true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                appActive = false
            }
    }

    private struct Probe: NSViewRepresentable {
        @Binding var visible: Bool

        func makeNSView(context: Context) -> VisibilityView {
            let view = VisibilityView()
            view.onChange = { visible = $0 }
            return view
        }

        func updateNSView(_ view: VisibilityView, context: Context) {}
    }

    final class VisibilityView: NSView {
        var onChange: (Bool) -> Void = { _ in }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                             NSWindow.didDeminiaturizeNotification] {
                    center.addObserver(self, selector: #selector(refresh), name: name, object: window)
                }
            }
            refresh()
        }

        override func viewDidHide() { super.viewDidHide(); refresh() }
        override func viewDidUnhide() { super.viewDidUnhide(); refresh() }

        @objc private func refresh() {
            // AppKit can move the probe during a SwiftUI update. Read the
            // final hierarchy on the next pass before publishing any state.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard let window, !isHiddenOrHasHiddenAncestor else { onChange(false); return }
                onChange(window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible))
            }
        }
    }
}

struct ChatSeasonalEnvironment: ViewModifier {
    @AppStorage(ChatSeasonal.enabledKey) private var enabled = ChatSeasonal.defaultEnabled
    @AppStorage(ChatSeasonal.choiceKey) private var choiceRaw = ChatSeasonChoice.auto.rawValue
    @AppStorage(ChatSkySettings.enabledKey) private var skyEnabled = ChatSkySettings.defaultEnabled

    func body(content: Content) -> some View {
        content
            .environment(\.chatSeasonal, ChatSeasonal(enabled: enabled, choice: ChatSeasonChoice(rawValue: choiceRaw) ?? .auto))
            .environment(\.chatSkyEnabled, skyEnabled)
            .modifier(ChatAnimationVisibility())
    }
}

extension View {
    func chatSeasonal() -> some View { modifier(ChatSeasonalEnvironment()) }
}

// MARK: - Deterministic Procedural Geometry & Seeded PRNG

/// Lightweight deterministic generator (SplitMix64) so flakes, frost crystals
/// and settled accents never jitter across redraws or resizes.
struct ChatSeasonalRNG: Sendable {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double {
        Double(nextUInt64() >> 11) / Double(1 << 53)
    }

    mutating func range(_ lo: Double, _ hi: Double) -> Double {
        lo + (hi - lo) * unit()
    }

    mutating func cgRange(_ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
        CGFloat(range(Double(lo), Double(hi)))
    }
}

/// Pure snowdrift contour math for the settled snow bed resting atop the
/// composer shell. Tested directly for smooth tapering and bounded relief.
enum ChatSeasonalSnowGeometry {
    static func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
        let span = edge1 - edge0
        guard abs(span) > 1e-6 else { return x < edge0 ? 0 : 1 }
        let t = max(0, min(1, (x - edge0) / span))
        return t * t * (3 - 2 * t)
    }

    /// Vertical drop along the composer's rounded top corners at horizontal
    /// position `x` across a shell of width `width` and corner radius `radius`.
    static func cornerDrop(x: CGFloat, width: CGFloat, radius: CGFloat) -> CGFloat {
        let r = max(0, min(radius, width / 2))
        if x < r {
            let dx = r - x
            return r - sqrt(max(0, r * r - dx * dx))
        }
        if x > width - r {
            let dx = x - (width - r)
            return r - sqrt(max(0, r * r - dx * dx))
        }
        return 0
    }

    /// Height of the front snowdrift crest (in points above the composer rim)
    /// at normalized horizontal coordinate `u` in `0...1`.
    static func frontCrestHeight(u: CGFloat) -> CGFloat {
        let clamped = max(0, min(1, u))
        // A longer taper on the right lets the deeper bank ease round the corner.
        let shoulder = smoothstep(0.0, 0.055, clamped) * smoothstep(1.0, 0.91, clamped)
        // Lopsided on purpose: thin through the middle, one wind-blown hump
        // near the left, and a deeper bank piling up toward the fir on the right.
        let pileUp = 3.0 * smoothstep(0.30, 0.92, clamped)
        let hump = 2.1 * exp(-pow((clamped - 0.17) / 0.045, 2) / 2)
        let wave1 = sin(clamped * .pi * 2.3 + 0.9) * 0.9
        let wave2 = sin(clamped * .pi * 8.6 + 0.4) * 0.7
        let wave3 = cos(clamped * .pi * 15.1 + 1.2) * 0.35
        let base: CGFloat = 4.4
        return max(0, (base + pileUp + hump + wave1 + wave2 + wave3) * shoulder)
    }

    /// Slightly phase-shifted secondary snow bank crest behind the main drift
    /// for dimensional layering.
    static func backCrestHeight(u: CGFloat) -> CGFloat {
        let clamped = max(0, min(1, u))
        let shoulder = smoothstep(0.02, 0.09, clamped) * smoothstep(0.98, 0.91, clamped)
        let wave1 = sin(clamped * .pi * 2.6 + 1.75) * 1.35
        let wave2 = cos(clamped * .pi * 6.3 + 0.6) * 0.85
        let wave3 = sin(clamped * .pi * 11.8 + 2.1) * 0.35
        let base: CGFloat = 6.8
        return max(0, (base + wave1 + wave2 + wave3) * shoulder)
    }

    /// Subtle organic lip where the settled snow hugs the top edge of the
    /// composer shell (points below the rim).
    static func rimOverlap(u: CGFloat) -> CGFloat {
        let clamped = max(0, min(1, u))
        let shoulder = smoothstep(0.0, 0.045, clamped) * smoothstep(1.0, 0.955, clamped)
        let lip = 1.9 + sin(clamped * .pi * 9.0 + 0.7) * 0.42 + cos(clamped * .pi * 17.0) * 0.22
        return lip * shoulder
    }
}

/// Pre-seeded particle descriptor for deterministic, zero-allocation Canvas motion.
struct ChatSeasonalParticle: Sendable {
    var xSeed: Double          // 0...1 normalized horizontal origin
    var ySeed: Double          // 0...1 normalized vertical phase
    var speed: Double          // points per second
    var size: CGFloat          // base visual radius / scale in points
    var swayAmplitude: Double  // horizontal sway in points
    var swayFrequency: Double  // radians per second
    var phase: Double          // initial trigonometric phase
    var opacity: Double        // peak opacity
    var spinSpeed: Double      // radians per second (for petals/leaves/crystals)
    var depthLayer: Int        // 0 = far, 1 = mid, 2 = near
    var variant: Int           // palette / shape variant
}

enum ChatSeasonalParticles {
    static let winter: [ChatSeasonalParticle] = makeWinter()
    static let spring: [ChatSeasonalParticle] = makeSpring()
    static let summer: [ChatSeasonalParticle] = makeSummer()
    static let autumn: [ChatSeasonalParticle] = makeAutumn()

    static func particles(for season: ChatSeason) -> [ChatSeasonalParticle] {
        switch season {
        case .winter: winter
        case .spring: spring
        case .summer: summer
        case .autumn: autumn
        }
    }

    /// Deterministic particle position and edge-fade envelope at elapsed time `t`.
    static func position(of particle: ChatSeasonalParticle, at t: Double, in size: CGSize,
                         season: ChatSeason) -> (x: CGFloat, y: CGFloat, alphaEnvelope: Double) {
        let w = max(Double(size.width), 1)
        let h = max(Double(size.height), 1)
        let span = h + 28.0
        let rawProgress: Double
        if season == .summer {
            // Fireflies drift gently upward.
            let travel = particle.ySeed - (particle.speed * t) / span
            rawProgress = travel - floor(travel)
        } else {
            let travel = particle.ySeed + (particle.speed * t) / span
            rawProgress = travel - floor(travel)
        }
        let y = rawProgress * span - 14.0

        // Gentle shared seasonal breeze plus per-particle sinusoidal flutter.
        let breeze: Double
        switch season {
        case .winter:
            breeze = sin(t * 0.16 + Double(particle.depthLayer) * 0.6) * (8.0 + Double(particle.depthLayer) * 4.0)
        case .spring:
            breeze = t * 9.0 + sin(t * 0.32) * 18.0
        case .autumn:
            breeze = t * 6.5 + sin(t * 0.24) * 22.0
        case .summer:
            breeze = cos(t * 0.22 + particle.phase) * 14.0
        }
        let sway = sin(t * particle.swayFrequency + particle.phase) * particle.swayAmplitude
        var x = (particle.xSeed * w + breeze + sway).truncatingRemainder(dividingBy: w + 28.0)
        if x < -14.0 { x += w + 28.0 }
        if x > w + 14.0 { x -= w + 28.0 }

        // Smooth entry/exit fade so particles never pop at any pane border:
        // vertical fades mask the top/bottom wrap, a side fade the left/right one.
        let topFade = min(1.0, max(0.0, (y + 10.0) / 38.0))
        let bottomFade = min(1.0, max(0.0, (h - y + 6.0) / 48.0))
        let sideFade = min(1.0, max(0.0, (x + 14.0) / 30.0)) * min(1.0, max(0.0, (w + 14.0 - x) / 30.0))
        let edgeFade = topFade * bottomFade * sideFade
        let envelope: Double
        if season == .summer {
            let pulse = 0.28 + 0.72 * pow(0.5 + 0.5 * sin(t * particle.spinSpeed + particle.phase), 1.8)
            envelope = edgeFade * pulse
        } else {
            envelope = edgeFade
        }
        return (CGFloat(x), CGFloat(y), envelope)
    }

    private static func makeWinter() -> [ChatSeasonalParticle] {
        var rng = ChatSeasonalRNG(seed: 0x2026_1206_5749_4E54)
        var out: [ChatSeasonalParticle] = []
        // 22 far flakes, 20 mid flakes, 10 near soft-halo flakes (52 total).
        let specs: [(count: Int, layer: Int, size: (CGFloat, CGFloat), speed: (Double, Double), sway: (Double, Double), alpha: (Double, Double))] = [
            (22, 0, (1.0, 1.7), (12, 20), (4, 10), (0.20, 0.42)),
            (20, 1, (1.8, 2.9), (22, 34), (8, 17), (0.42, 0.72)),
            (10, 2, (3.1, 4.4), (34, 48), (12, 24), (0.52, 0.84)),
        ]
        for spec in specs {
            for i in 0..<spec.count {
                out.append(ChatSeasonalParticle(
                    xSeed: rng.unit(),
                    ySeed: rng.unit(),
                    speed: rng.range(spec.speed.0, spec.speed.1),
                    size: rng.cgRange(spec.size.0, spec.size.1),
                    swayAmplitude: rng.range(spec.sway.0, spec.sway.1),
                    swayFrequency: rng.range(0.42, 1.05),
                    phase: rng.range(0, .pi * 2),
                    opacity: rng.range(spec.alpha.0, spec.alpha.1),
                    spinSpeed: rng.range(-0.6, 0.6),
                    depthLayer: spec.layer,
                    variant: i % 4
                ))
            }
        }
        return out
    }

    private static func makeSpring() -> [ChatSeasonalParticle] {
        var rng = ChatSeasonalRNG(seed: 0x2026_0401_5350_5247)
        return (0..<26).map { i in
            let layer = i < 10 ? 0 : (i < 20 ? 1 : 2)
            return ChatSeasonalParticle(
                xSeed: rng.unit(), ySeed: rng.unit(),
                speed: rng.range(16 + Double(layer) * 7, 26 + Double(layer) * 10),
                size: rng.cgRange(3.2 + CGFloat(layer) * 1.1, 4.8 + CGFloat(layer) * 1.5),
                swayAmplitude: rng.range(12, 28),
                swayFrequency: rng.range(0.6, 1.3),
                phase: rng.range(0, .pi * 2),
                opacity: rng.range(0.32 + Double(layer) * 0.12, 0.56 + Double(layer) * 0.14),
                spinSpeed: rng.range(-1.3, 1.3),
                depthLayer: layer,
                variant: i % 3
            )
        }
    }

    private static func makeSummer() -> [ChatSeasonalParticle] {
        var rng = ChatSeasonalRNG(seed: 0x2026_0715_5355_4D4D)
        return (0..<24).map { i in
            let layer = i < 9 ? 0 : (i < 18 ? 1 : 2)
            return ChatSeasonalParticle(
                xSeed: rng.unit(), ySeed: rng.unit(),
                speed: rng.range(6 + Double(layer) * 3, 13 + Double(layer) * 5),
                size: rng.cgRange(2.2 + CGFloat(layer) * 0.8, 3.6 + CGFloat(layer) * 1.1),
                swayAmplitude: rng.range(14, 34),
                swayFrequency: rng.range(0.35, 0.85),
                phase: rng.range(0, .pi * 2),
                opacity: rng.range(0.38 + Double(layer) * 0.12, 0.68 + Double(layer) * 0.12),
                spinSpeed: rng.range(1.1, 2.4),
                depthLayer: layer,
                variant: i % 3
            )
        }
    }

    private static func makeAutumn() -> [ChatSeasonalParticle] {
        var rng = ChatSeasonalRNG(seed: 0x2026_1015_4155_544D)
        return (0..<22).map { i in
            let layer = i < 8 ? 0 : (i < 16 ? 1 : 2)
            return ChatSeasonalParticle(
                xSeed: rng.unit(), ySeed: rng.unit(),
                speed: rng.range(18 + Double(layer) * 8, 28 + Double(layer) * 11),
                size: rng.cgRange(4.0 + CGFloat(layer) * 1.2, 5.6 + CGFloat(layer) * 1.6),
                swayAmplitude: rng.range(16, 36),
                swayFrequency: rng.range(0.55, 1.15),
                phase: rng.range(0, .pi * 2),
                opacity: rng.range(0.34 + Double(layer) * 0.12, 0.60 + Double(layer) * 0.14),
                spinSpeed: rng.range(-1.4, 1.4),
                depthLayer: layer,
                variant: i % 4
            )
        }
    }
}

// MARK: - Ambient Pane Backdrop (Snowfall / Petals / Fireflies / Leaves)

/// Ambient seasonal particles drawn behind the transcript and composer on the
/// reading pane. Pauses automatically when Reduce Motion is active or the app
/// moves to the background.
struct ChatSeasonalBackdrop: View {
    @Environment(\.chatSeasonal) private var seasonal
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatAnimationsActive) private var animationsActive

    private static let referenceEpoch = Date(timeIntervalSinceReferenceDate: 0)

    var body: some View {
        if let season = seasonal.activeSeason {
            let paused = reduceMotion || !animationsActive
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: paused)) { timeline in
                let elapsed = reduceMotion ? 12.0 : timeline.date.timeIntervalSince(Self.referenceEpoch)
                Canvas { context, size in
                    guard size.width > 40, size.height > 40 else { return }
                    drawParticles(in: &context, size: size, season: season, elapsed: elapsed, isDark: colorScheme == .dark)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
        }
    }

    private func drawParticles(in context: inout GraphicsContext, size: CGSize, season: ChatSeason,
                               elapsed: Double, isDark: Bool) {
        let items = ChatSeasonalParticles.particles(for: season)
        for item in items {
            let pos = ChatSeasonalParticles.position(of: item, at: elapsed, in: size, season: season)
            let alpha = item.opacity * pos.alphaEnvelope
            guard alpha > 0.01 else { continue }
            let center = CGPoint(x: pos.x, y: pos.y)

            switch season {
            case .winter:
                drawSnowflake(in: &context, at: center, item: item, elapsed: elapsed, alpha: alpha, isDark: isDark)
            case .spring:
                drawPetal(in: &context, at: center, item: item, elapsed: elapsed, alpha: alpha, isDark: isDark)
            case .summer:
                drawFirefly(in: &context, at: center, item: item, alpha: alpha, isDark: isDark)
            case .autumn:
                drawLeaf(in: &context, at: center, item: item, elapsed: elapsed, alpha: alpha, isDark: isDark)
            }
        }
    }

    private func drawSnowflake(in context: inout GraphicsContext, at center: CGPoint, item: ChatSeasonalParticle,
                               elapsed: Double, alpha: Double, isDark: Bool) {
        let r = item.size
        // Soft bokeh halo for mid/near snowflakes (plus glacier-blue halo on light paper).
        if item.depthLayer >= 1 || !isDark {
            let haloRadius = r * (isDark ? 2.3 : 2.1)
            let haloRect = CGRect(x: center.x - haloRadius, y: center.y - haloRadius, width: haloRadius * 2, height: haloRadius * 2)
            let haloColor = isDark
                ? Color(red: 0.86, green: 0.93, blue: 1.0)
                : Color(red: 0.48, green: 0.68, blue: 0.88)
            context.fill(
                Path(ellipseIn: haloRect),
                with: .radialGradient(
                    Gradient(colors: [haloColor.opacity(alpha * (isDark ? 0.42 : 0.48)), haloColor.opacity(0)]),
                    center: center,
                    startRadius: 0,
                    endRadius: haloRadius
                )
            )
        }

        // Occasional delicate 6-ray star crystal on larger near flakes.
        if item.depthLayer == 2 && item.variant == 0 {
            let angle = elapsed * item.spinSpeed + item.phase
            var star = Path()
            let arm = r * 1.15
            for k in 0..<3 {
                let theta = angle + Double(k) * (.pi / 3.0)
                let dx = CGFloat(cos(theta)) * arm
                let dy = CGFloat(sin(theta)) * arm
                star.move(to: CGPoint(x: center.x - dx, y: center.y - dy))
                star.addLine(to: CGPoint(x: center.x + dx, y: center.y + dy))
            }
            let strokeColor = isDark
                ? Color(red: 0.94, green: 0.97, blue: 1.0).opacity(alpha * 0.85)
                : Color(red: 0.42, green: 0.62, blue: 0.84).opacity(alpha * 0.72)
            context.stroke(star, with: .color(strokeColor), style: StrokeStyle(lineWidth: 0.8, lineCap: .round))
        } else {
            let dotRect = CGRect(x: center.x - r * 0.55, y: center.y - r * 0.55, width: r * 1.1, height: r * 1.1)
            let coreColor = isDark
                ? (item.variant == 1 ? Color(red: 0.86, green: 0.94, blue: 1.0) : Color.white)
                : (item.variant == 1 ? Color(red: 0.54, green: 0.72, blue: 0.90) : Color(red: 0.66, green: 0.80, blue: 0.94))
            context.fill(Path(ellipseIn: dotRect), with: .color(coreColor.opacity(alpha)))
        }
    }

    private func drawPetal(in context: inout GraphicsContext, at center: CGPoint, item: ChatSeasonalParticle,
                           elapsed: Double, alpha: Double, isDark: Bool) {
        let angle = elapsed * item.spinSpeed + item.phase
        let tilt = 0.55 + 0.45 * abs(cos(elapsed * 0.9 + item.phase))
        let s = item.size
        var path = Path()
        path.move(to: CGPoint(x: 0, y: -s))
        path.addCurve(to: CGPoint(x: 0, y: s * 0.85),
                      control1: CGPoint(x: s * 0.95, y: -s * 0.45),
                      control2: CGPoint(x: s * 0.7, y: s * 0.55))
        path.addCurve(to: CGPoint(x: 0, y: -s),
                      control1: CGPoint(x: -s * 0.7, y: s * 0.55),
                      control2: CGPoint(x: -s * 0.95, y: -s * 0.45))
        path.closeSubpath()

        let palette: [Color] = isDark
            ? [Color(red: 1.0, green: 0.76, blue: 0.84), Color(red: 1.0, green: 0.86, blue: 0.91), Color(red: 0.96, green: 0.64, blue: 0.76)]
            : [Color(red: 0.93, green: 0.54, blue: 0.68), Color(red: 0.96, green: 0.67, blue: 0.77), Color(red: 0.87, green: 0.45, blue: 0.60)]
        var layer = context
        layer.translateBy(x: center.x, y: center.y)
        layer.rotate(by: .radians(angle))
        layer.scaleBy(x: 1, y: CGFloat(tilt))
        layer.fill(path, with: .color(palette[item.variant % palette.count].opacity(alpha * 0.82)))
    }

    private func drawFirefly(in context: inout GraphicsContext, at center: CGPoint, item: ChatSeasonalParticle,
                             alpha: Double, isDark: Bool) {
        let haloR = item.size * 3.4
        let haloRect = CGRect(x: center.x - haloR, y: center.y - haloR, width: haloR * 2, height: haloR * 2)
        let warm = isDark
            ? [Color(red: 1.0, green: 0.89, blue: 0.48), Color(red: 1.0, green: 0.75, blue: 0.34), Color(red: 0.98, green: 0.95, blue: 0.66)][item.variant % 3]
            : [Color(red: 0.90, green: 0.66, blue: 0.14), Color(red: 0.88, green: 0.55, blue: 0.12), Color(red: 0.84, green: 0.68, blue: 0.22)][item.variant % 3]
        context.fill(
            Path(ellipseIn: haloRect),
            with: .radialGradient(
                Gradient(colors: [warm.opacity(alpha * (isDark ? 0.55 : 0.42)), warm.opacity(0)]),
                center: center, startRadius: 0, endRadius: haloR
            )
        )
        let coreR = item.size * 0.48
        let coreRect = CGRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2)
        context.fill(Path(ellipseIn: coreRect), with: .color((isDark ? Color(red: 1.0, green: 0.98, blue: 0.84) : warm).opacity(alpha)))
    }

    private func drawLeaf(in context: inout GraphicsContext, at center: CGPoint, item: ChatSeasonalParticle,
                          elapsed: Double, alpha: Double, isDark: Bool) {
        let angle = elapsed * item.spinSpeed + item.phase
        let tumble = 0.48 + 0.52 * abs(sin(elapsed * 0.8 + item.phase))
        let s = item.size
        var leaf = Path()
        leaf.move(to: CGPoint(x: 0, y: -s))
        leaf.addQuadCurve(to: CGPoint(x: 0, y: s), control: CGPoint(x: s * 0.95, y: 0))
        leaf.addQuadCurve(to: CGPoint(x: 0, y: -s), control: CGPoint(x: -s * 0.95, y: 0))
        leaf.closeSubpath()

        let palette: [Color] = isDark
            ? [Color(red: 0.92, green: 0.47, blue: 0.22), Color(red: 0.94, green: 0.69, blue: 0.24),
               Color(red: 0.84, green: 0.32, blue: 0.24), Color(red: 0.87, green: 0.55, blue: 0.24)]
            : [Color(red: 0.80, green: 0.36, blue: 0.14), Color(red: 0.82, green: 0.56, blue: 0.12),
               Color(red: 0.72, green: 0.22, blue: 0.18), Color(red: 0.76, green: 0.44, blue: 0.16)]
        var layer = context
        layer.translateBy(x: center.x, y: center.y)
        layer.rotate(by: .radians(angle))
        layer.scaleBy(x: 1, y: CGFloat(tumble))
        layer.fill(leaf, with: .color(palette[item.variant % palette.count].opacity(alpha * 0.86)))
    }
}

// MARK: - Composer Frost Surface Overlay

/// Frost crystals, rime speckles and corner mist painted inside the composer
/// shell (clipped to the composer's rounded surface, behind text and buttons).
/// Gently softens while the composer has keyboard focus so typing feels warm
/// and unobstructed.
struct ChatSeasonalComposerFrost: View {
    var focused: Bool = false
    @Environment(\.chatSeasonal) private var seasonal
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let season = seasonal.activeSeason {
            Canvas { context, size in
                guard size.width > 60, size.height > 30 else { return }
                let isDark = colorScheme == .dark
                switch season {
                case .winter:
                    drawWinterFrost(in: &context, size: size, isDark: isDark)
                case .spring:
                    drawSpringCorners(in: &context, size: size, isDark: isDark)
                case .summer:
                    drawSummerGlow(in: &context, size: size, isDark: isDark)
                case .autumn:
                    drawAutumnCorners(in: &context, size: size, isDark: isDark)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: HubTheme.Radius.composer, style: .continuous))
            .opacity(focused ? 0.78 : 1.0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: focused)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
        }
    }

    private func drawWinterFrost(in context: inout GraphicsContext, size: CGSize, isDark: Bool) {
        let w = size.width
        let h = size.height
        let frostTint = isDark
            ? Color(red: 0.82, green: 0.91, blue: 1.0)
            : Color(red: 0.46, green: 0.70, blue: 0.94)
        let crystalTint = isDark
            ? Color(red: 0.90, green: 0.96, blue: 1.0)
            : Color(red: 0.34, green: 0.58, blue: 0.86)

        // 1. Window-sill frost: a hazy band creeping up from the bottom edge,
        // climbing higher at both lower corners and in a couple of loose
        // tongues, the way frost gathers on the cold bottom of a pane.
        let sillSteps = max(40, min(160, Int(w / 7)))
        var sill = Path()
        sill.move(to: CGPoint(x: -12, y: h + 12))
        sill.addLine(to: CGPoint(x: -12, y: h * 0.35))
        for i in 0...sillSteps {
            let u = CGFloat(i) / CGFloat(sillSteps)
            let corners = pow(1 - u, 6) * 0.48 + pow(u, 5) * 0.40
            let tongues = exp(-pow((u - 0.27) / 0.05, 2)) * 0.16 + exp(-pow((u - 0.71) / 0.07, 2)) * 0.12
            let ripple = sin(u * .pi * 11.0 + 0.8) * 0.035 + sin(u * .pi * 23.0 + 2.2) * 0.02
            let reach = min(h * 0.92, h * (0.20 + corners + tongues + ripple))
            sill.addLine(to: CGPoint(x: u * w, y: h - max(4, reach)))
        }
        sill.addLine(to: CGPoint(x: w + 12, y: h * 0.42))
        sill.addLine(to: CGPoint(x: w + 12, y: h + 12))
        sill.closeSubpath()
        context.drawLayer { layer in
            // Blurred so the band has no edge of its own, only a drift of haze.
            layer.addFilter(.blur(radius: 9))
            layer.fill(
                sill,
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: frostTint.opacity(isDark ? 0.16 : 0.22), location: 0.0),
                        .init(color: frostTint.opacity(isDark ? 0.06 : 0.09), location: 0.5),
                        .init(color: frostTint.opacity(0.0), location: 1.0),
                    ]),
                    startPoint: CGPoint(x: w / 2, y: h),
                    endPoint: CGPoint(x: w / 2, y: max(0, h - h * 0.9))
                )
            )
        }

        // A lighter breath of frost under the fir that peeks over the top right.
        let breathCenter = CGPoint(x: w - 58, y: 0)
        let breathRadius = min(w * 0.17, 96)
        context.fill(
            Path(ellipseIn: CGRect(x: breathCenter.x - breathRadius, y: breathCenter.y - breathRadius,
                                   width: breathRadius * 2, height: breathRadius * 2)),
            with: .radialGradient(
                Gradient(colors: [frostTint.opacity(isDark ? 0.10 : 0.15), frostTint.opacity(0)]),
                center: breathCenter, startRadius: 0, endRadius: breathRadius
            )
        )

        // 2. Curling feather fronds growing up off the sill and in from the
        // sides: each spine bends as it grows, needles longer on the outside
        // of the curve.
        var rng = ChatSeasonalRNG(seed: 0xC0_11ED_F205_7EA7)
        let fronds: [(origin: CGPoint, angle: CGFloat, length: CGFloat, curl: CGFloat, alpha: Double)] = [
            // Bottom-left corner: the fullest cluster.
            (CGPoint(x: 4, y: h), -.pi * 0.36, min(h * 0.78, 58), 0.95, 0.38),
            (CGPoint(x: 26, y: h), -.pi * 0.47, min(h * 0.54, 40), -0.70, 0.28),
            (CGPoint(x: 0, y: max(h - 22, 16)), -.pi * 0.10, min(w * 0.09, 44), 0.80, 0.26),
            // A few small sprigs strung along the sill.
            (CGPoint(x: w * 0.27, y: h), -.pi * 0.55, min(h * 0.34, 24), -0.85, 0.17),
            (CGPoint(x: w * 0.30, y: h), -.pi * 0.42, min(h * 0.24, 17), 0.70, 0.13),
            (CGPoint(x: w * 0.71, y: h), -.pi * 0.50, min(h * 0.30, 21), 0.90, 0.15),
            // Bottom-right corner.
            (CGPoint(x: w - 6, y: h), -.pi * 0.66, min(h * 0.68, 50), -0.90, 0.34),
            (CGPoint(x: w - 32, y: h), -.pi * 0.54, min(h * 0.42, 30), 0.75, 0.22),
            (CGPoint(x: w, y: max(h - 20, 16)), -.pi * 0.90, min(w * 0.08, 38), -0.70, 0.24),
            // Top-right: one shy frond reaching down beneath the tree.
            (CGPoint(x: w - 30, y: 0), .pi * 0.62, min(h * 0.48, 34), 0.80, 0.22),
        ]
        for frond in fronds {
            drawFrond(in: &context, origin: frond.origin, angle: frond.angle, length: frond.length,
                      curl: frond.curl, baseAlpha: frond.alpha * (isDark ? 1.0 : 0.92), color: crystalTint, rng: &rng)
        }

        // 3. A handful of tiny six-armed crystals etched into the glass, the
        // way single flakes stick to a cold window.
        let crystals: [(x: CGFloat, y: CGFloat, r: CGFloat, turn: CGFloat, alpha: Double)] = [
            (w * 0.115, h * 0.70, 3.4, 0.20, 0.30),
            (w * 0.41, h * 0.86, 2.4, 0.55, 0.20),
            (w * 0.58, h * 0.80, 2.9, 0.05, 0.22),
            (w * 0.83, h * 0.66, 3.2, 0.40, 0.26),
            (w - 70, h * 0.22, 2.6, 0.30, 0.20),
        ]
        for c in crystals {
            drawCrystal(in: &context, center: CGPoint(x: c.x, y: c.y), radius: c.r, turn: c.turn,
                        alpha: c.alpha * (isDark ? 1.0 : 0.9), color: crystalTint)
        }

        // 4. Rime dust: sparse, scattered along the sill rather than packed
        // into corners.
        var rimeRNG = ChatSeasonalRNG(seed: 0x5249_4D45_5349_4C4C)
        let sparkleColor = isDark ? Color(red: 0.94, green: 0.98, blue: 1.0) : Color(red: 0.42, green: 0.66, blue: 0.90)
        for _ in 0..<Int(min(140, w / 6)) {
            let u = CGFloat(rimeRNG.unit())
            let lift = CGFloat(pow(rimeRNG.unit(), 2.2))
            let corners = pow(1 - u, 6) * 0.48 + pow(u, 5) * 0.40
            let reach = h * (0.18 + corners)
            let px = u * w
            let py = h - 1 - lift * reach
            let radius = rimeRNG.cgRange(0.4, 1.1)
            let dotAlpha = rimeRNG.range(0.12, 0.48) * Double(1 - lift * 0.8)
            guard dotAlpha > 0.03 else { continue }
            let rect = CGRect(x: px - radius, y: py - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: rect), with: .color(sparkleColor.opacity(dotAlpha)))
        }

        // 5. Frosted inner rim, brightest along the bottom where the frost sits.
        let rimRect = CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 0.75)
        let rimPath = Path(roundedRect: rimRect, cornerRadius: max(HubTheme.Radius.composer - 0.75, 4), style: .continuous)
        context.stroke(
            rimPath,
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: frostTint.opacity(isDark ? 0.10 : 0.14), location: 0.0),
                    .init(color: frostTint.opacity(isDark ? 0.04 : 0.06), location: 0.5),
                    .init(color: frostTint.opacity(isDark ? 0.26 : 0.32), location: 1.0),
                ]),
                startPoint: CGPoint(x: w * 0.4, y: 0),
                endPoint: CGPoint(x: w * 0.6, y: h)
            ),
            lineWidth: 1.0
        )
    }

    /// One curling frost frond: a spine that bends by `curl` radians over its
    /// length, with softly bowed needles, longer on the outside of the curve.
    private func drawFrond(in context: inout GraphicsContext, origin: CGPoint, angle: CGFloat, length: CGFloat,
                           curl: CGFloat, baseAlpha: Double, color: Color, rng: inout ChatSeasonalRNG) {
        let segments = 12
        let step = length / CGFloat(segments)
        var points = [origin]
        var headings = [angle]
        var heading = angle
        var point = origin
        for i in 1...segments {
            // The curl tightens toward the tip, like a fern unrolling.
            let f = CGFloat(i) / CGFloat(segments)
            heading += curl / CGFloat(segments) * (0.4 + 1.2 * f)
            point = CGPoint(x: point.x + cos(heading) * step, y: point.y + sin(heading) * step)
            points.append(point)
            headings.append(heading)
        }
        var spine = Path()
        spine.addLines(points)
        context.stroke(spine, with: .color(color.opacity(baseAlpha)),
                       style: StrokeStyle(lineWidth: 0.8, lineCap: .round, lineJoin: .round))

        let curlSign: CGFloat = curl >= 0 ? 1 : -1
        for i in stride(from: 2, to: segments, by: 1) {
            let f = CGFloat(i) / CGFloat(segments)
            let taper = 1.0 - f * 0.72
            let base = points[i]
            for side in [-1.0 as CGFloat, 1.0 as CGFloat] {
                let outside = side != curlSign
                let needle = length * (outside ? 0.27 : 0.15) * taper * rng.cgRange(0.80, 1.18)
                guard needle > 1.2 else { continue }
                let needleAngle = headings[i] + side * (.pi / 3.3 + rng.cgRange(-0.12, 0.12))
                let end = CGPoint(x: base.x + cos(needleAngle) * needle, y: base.y + sin(needleAngle) * needle)
                // Bow each needle slightly toward the tip.
                let mid = CGPoint(x: (base.x + end.x) / 2 + cos(headings[i]) * needle * 0.22,
                                  y: (base.y + end.y) / 2 + sin(headings[i]) * needle * 0.22)
                var path = Path()
                path.move(to: base)
                path.addQuadCurve(to: end, control: mid)
                context.stroke(path, with: .color(color.opacity(baseAlpha * Double(0.70 * taper))),
                               style: StrokeStyle(lineWidth: 0.5, lineCap: .round))
            }
        }
    }

    /// A tiny six-armed ice crystal with a pair of barbs on each arm.
    private func drawCrystal(in context: inout GraphicsContext, center: CGPoint, radius: CGFloat, turn: CGFloat,
                             alpha: Double, color: Color) {
        var path = Path()
        for arm in 0..<6 {
            let a = turn + CGFloat(arm) * .pi / 3
            let tip = CGPoint(x: center.x + cos(a) * radius, y: center.y + sin(a) * radius)
            path.move(to: center)
            path.addLine(to: tip)
            let barbBase = CGPoint(x: center.x + cos(a) * radius * 0.58, y: center.y + sin(a) * radius * 0.58)
            for side in [-1.0 as CGFloat, 1.0 as CGFloat] {
                let b = a + side * .pi / 4
                path.move(to: barbBase)
                path.addLine(to: CGPoint(x: barbBase.x + cos(b) * radius * 0.34, y: barbBase.y + sin(b) * radius * 0.34))
            }
        }
        context.stroke(path, with: .color(color.opacity(alpha)), style: StrokeStyle(lineWidth: 0.55, lineCap: .round))
        let dot = CGRect(x: center.x - 0.6, y: center.y - 0.6, width: 1.2, height: 1.2)
        context.fill(Path(ellipseIn: dot), with: .color(color.opacity(alpha)))
    }

    private func drawSpringCorners(in context: inout GraphicsContext, size: CGSize, isDark: Bool) {
        let w = size.width, h = size.height
        let blush = isDark ? Color(red: 1.0, green: 0.72, blue: 0.82) : Color(red: 0.94, green: 0.56, blue: 0.70)
        for (center, radius, peak) in [(CGPoint(x: w - 8, y: 8), min(w * 0.24, 140), isDark ? 0.14 : 0.15),
                                       (CGPoint(x: 10, y: h - 6), min(w * 0.14, 84), isDark ? 0.10 : 0.11)] {
            let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: rect), with: .radialGradient(
                Gradient(colors: [blush.opacity(peak), blush.opacity(0)]),
                center: center, startRadius: 0, endRadius: radius))
        }
    }

    private func drawSummerGlow(in context: inout GraphicsContext, size: CGSize, isDark: Bool) {
        let w = size.width, h = size.height
        let gold = isDark ? Color(red: 1.0, green: 0.84, blue: 0.46) : Color(red: 0.95, green: 0.72, blue: 0.22)
        let radius = min(w * 0.32, 190)
        let center = CGPoint(x: w - 18, y: 4)
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.fill(Path(ellipseIn: rect), with: .radialGradient(
            Gradient(colors: [gold.opacity(isDark ? 0.14 : 0.15), gold.opacity(0)]),
            center: center, startRadius: 0, endRadius: radius))
        let rimRect = CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 0.75)
        context.stroke(Path(roundedRect: rimRect, cornerRadius: max(HubTheme.Radius.composer - 0.75, 4), style: .continuous),
                       with: .linearGradient(Gradient(colors: [gold.opacity(0.02), gold.opacity(isDark ? 0.22 : 0.28)]),
                                             startPoint: CGPoint(x: 0, y: h), endPoint: CGPoint(x: w, y: 0)),
                       lineWidth: 0.9)
    }

    private func drawAutumnCorners(in context: inout GraphicsContext, size: CGSize, isDark: Bool) {
        let w = size.width, h = size.height
        let amber = isDark ? Color(red: 0.94, green: 0.56, blue: 0.24) : Color(red: 0.86, green: 0.45, blue: 0.16)
        for (center, radius, peak) in [(CGPoint(x: w - 8, y: 8), min(w * 0.25, 148), isDark ? 0.15 : 0.14),
                                       (CGPoint(x: 10, y: h - 6), min(w * 0.14, 86), isDark ? 0.11 : 0.11)] {
            let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: rect), with: .radialGradient(
                Gradient(colors: [amber.opacity(peak), amber.opacity(0)]),
                center: center, startRadius: 0, endRadius: radius))
        }
    }
}

// MARK: - Settled Bed of Snow (and Seasonal Accents) on Top of Composer Shell

/// Rests cleanly along the upper contour of the composer shell without shifting
/// layout or intercepting pointer events. In Winter it paints a plush, organic
/// settled snowdrift bed with dimensional shading and gentle crest sparkle.
struct ChatSeasonalComposerCap: View {
    @Environment(\.chatSeasonal) private var seasonal
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatAnimationsActive) private var animationsActive

    private static let canvasHeight: CGFloat = 25
    private static let rimY: CGFloat = 11

    var body: some View {
        if let season = seasonal.activeSeason {
            let animateShimmer = season == .winter && !reduceMotion && animationsActive
            TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !animateShimmer)) { timeline in
                let t = reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate
                Canvas { context, size in
                    guard size.width > 48 else { return }
                    let isDark = colorScheme == .dark
                    switch season {
                    case .winter:
                        drawSnowBed(in: &context, size: size, t: t, isDark: isDark)
                    case .spring:
                        drawSettledPetals(in: &context, size: size, isDark: isDark)
                    case .summer:
                        drawSunlitRim(in: &context, size: size, isDark: isDark)
                    case .autumn:
                        drawSettledLeaves(in: &context, size: size, isDark: isDark)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.canvasHeight)
            .offset(y: -Self.rimY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
        }
    }

    private func drawSnowBed(in context: inout GraphicsContext, size: CGSize, t: Double, isDark: Bool) {
        let w = size.width
        let radius = HubTheme.Radius.composer
        let inset: CGFloat = min(8.0, w * 0.06)
        let span = max(w - inset * 2, 1)
        let steps = max(48, min(140, Int(span / 6)))
        let rimY = Self.rimY

        func drop(_ x: CGFloat) -> CGFloat {
            ChatSeasonalSnowGeometry.cornerDrop(x: x, width: w, radius: radius)
        }

        // 1. Secondary rear drift ridge for soft dimensional layering.
        var backPath = Path()
        let backStartX = inset + span * 0.02
        backPath.move(to: CGPoint(x: backStartX, y: rimY + drop(backStartX) + 1.0))
        for i in 0...steps {
            let u = CGFloat(i) / CGFloat(steps)
            let x = inset + u * span
            let y = rimY + drop(x) - ChatSeasonalSnowGeometry.backCrestHeight(u: u)
            backPath.addLine(to: CGPoint(x: x, y: y))
        }
        let backEndX = inset + span * 0.98
        backPath.addLine(to: CGPoint(x: backEndX, y: rimY + drop(backEndX) + 1.0))
        backPath.closeSubpath()
        context.fill(
            backPath,
            with: .linearGradient(
                Gradient(colors: isDark
                    ? [Color(red: 0.84, green: 0.91, blue: 0.99).opacity(0.68), Color(red: 0.66, green: 0.78, blue: 0.94).opacity(0.45)]
                    : [Color(red: 0.86, green: 0.92, blue: 0.99).opacity(0.85), Color(red: 0.72, green: 0.83, blue: 0.95).opacity(0.68)]),
                startPoint: CGPoint(x: w / 2, y: 2),
                endPoint: CGPoint(x: w / 2, y: rimY + 2)
            )
        )

        // 2. Soft ambient shadow cast downward by the snow bed onto the composer rim.
        var shadowPath = Path()
        for i in 0...steps {
            let u = CGFloat(i) / CGFloat(steps)
            let x = inset + u * span
            let y = rimY + drop(x) + ChatSeasonalSnowGeometry.rimOverlap(u: u) - 0.5
            if i == 0 { shadowPath.move(to: CGPoint(x: x, y: y)) } else { shadowPath.addLine(to: CGPoint(x: x, y: y)) }
        }
        for i in stride(from: steps, through: 0, by: -1) {
            let u = CGFloat(i) / CGFloat(steps)
            let x = inset + u * span
            let taper = ChatSeasonalSnowGeometry.smoothstep(0.0, 0.06, u) * ChatSeasonalSnowGeometry.smoothstep(1.0, 0.94, u)
            let y = rimY + drop(x) + ChatSeasonalSnowGeometry.rimOverlap(u: u) + 3.8 * taper
            shadowPath.addLine(to: CGPoint(x: x, y: y))
        }
        shadowPath.closeSubpath()
        context.fill(
            shadowPath,
            with: .linearGradient(
                Gradient(colors: [
                    (isDark ? Color(red: 0.0, green: 0.04, blue: 0.14) : Color(red: 0.24, green: 0.40, blue: 0.64)).opacity(isDark ? 0.42 : 0.18),
                    Color.clear,
                ]),
                startPoint: CGPoint(x: w / 2, y: rimY + 1),
                endPoint: CGPoint(x: w / 2, y: rimY + 6.5)
            )
        )

        // 3. Main plush settled snow bed path + top crest specular stroke.
        var snowPath = Path()
        var crestPath = Path()
        for i in 0...steps {
            let u = CGFloat(i) / CGFloat(steps)
            let x = inset + u * span
            let d = drop(x)
            let y = rimY + d - ChatSeasonalSnowGeometry.frontCrestHeight(u: u)
            let pt = CGPoint(x: x, y: y)
            if i == 0 {
                snowPath.move(to: CGPoint(x: x, y: rimY + d + 0.4))
                snowPath.addLine(to: pt)
                crestPath.move(to: pt)
            } else {
                snowPath.addLine(to: pt)
                crestPath.addLine(to: pt)
            }
        }
        for i in stride(from: steps, through: 0, by: -1) {
            let u = CGFloat(i) / CGFloat(steps)
            let x = inset + u * span
            let y = rimY + drop(x) + ChatSeasonalSnowGeometry.rimOverlap(u: u)
            snowPath.addLine(to: CGPoint(x: x, y: y))
        }
        snowPath.closeSubpath()

        context.fill(
            snowPath,
            with: .linearGradient(
                Gradient(stops: isDark ? [
                    .init(color: Color.white, location: 0.0),
                    .init(color: Color(red: 0.94, green: 0.97, blue: 1.0), location: 0.46),
                    .init(color: Color(red: 0.82, green: 0.89, blue: 0.98), location: 0.82),
                    .init(color: Color(red: 0.70, green: 0.81, blue: 0.95), location: 1.0),
                ] : [
                    .init(color: Color.white, location: 0.0),
                    .init(color: Color(red: 0.95, green: 0.98, blue: 1.0), location: 0.48),
                    .init(color: Color(red: 0.83, green: 0.90, blue: 0.98), location: 0.84),
                    .init(color: Color(red: 0.72, green: 0.83, blue: 0.95), location: 1.0),
                ]),
                startPoint: CGPoint(x: w / 2, y: 3),
                endPoint: CGPoint(x: w / 2, y: rimY + 3.2)
            )
        )

        // Crisp ice-blue contour on Light mode so white snow reads cleanly on light paper.
        if !isDark {
            context.stroke(snowPath, with: .color(Color(red: 0.54, green: 0.70, blue: 0.88).opacity(0.48)), lineWidth: 0.65)
        }

        // Bright specular snow crest highlight.
        context.stroke(crestPath, with: .color(Color.white.opacity(isDark ? 0.88 : 0.95)),
                       style: StrokeStyle(lineWidth: 0.8, lineCap: .round, lineJoin: .round))

        // 4. A few icicles hanging off the lip, clustered rather than evenly spaced.
        let icicles: [(u: CGFloat, length: CGFloat, width: CGFloat, lean: CGFloat)] = [
            (0.305, 10.0, 4.2, 0.5), (0.319, 5.4, 3.0, -0.2), (0.333, 7.6, 3.5, 0.3),
            (0.555, 6.2, 3.2, -0.4),
            (0.742, 11.0, 4.4, 0.4), (0.758, 6.6, 3.1, 0.6), (0.771, 4.0, 2.4, 0.1),
        ]
        let iceFill = isDark
            ? [Color.white.opacity(0.92), Color(red: 0.74, green: 0.86, blue: 1.0).opacity(0.55)]
            : [Color.white, Color(red: 0.66, green: 0.82, blue: 0.97).opacity(0.85)]
        for (idx, icicle) in icicles.enumerated() {
            let x = inset + icicle.u * span
            let top = rimY + drop(x) + ChatSeasonalSnowGeometry.rimOverlap(u: icicle.u) - 0.6
            let tipY = min(size.height - 0.5, top + icicle.length)
            let tip = CGPoint(x: x + icicle.lean, y: tipY)
            var spike = Path()
            spike.move(to: CGPoint(x: x - icicle.width / 2, y: top))
            spike.addQuadCurve(to: tip, control: CGPoint(x: x - icicle.width * 0.28, y: top + icicle.length * 0.55))
            spike.addQuadCurve(to: CGPoint(x: x + icicle.width / 2, y: top),
                               control: CGPoint(x: x + icicle.width * 0.30, y: top + icicle.length * 0.5))
            spike.closeSubpath()
            context.fill(spike, with: .linearGradient(Gradient(colors: iceFill),
                                                      startPoint: CGPoint(x: x, y: top), endPoint: tip))
            if !isDark {
                context.stroke(spike, with: .color(Color(red: 0.54, green: 0.70, blue: 0.88).opacity(0.45)), lineWidth: 0.5)
            }
            // A slow drip of light at the tip.
            let drip = pow(0.5 + 0.5 * sin(t * (0.7 + Double(idx) * 0.19) + Double(idx) * 2.3), 6)
            let dr: CGFloat = 0.8
            context.fill(Path(ellipseIn: CGRect(x: tip.x - dr, y: tip.y - dr - 0.4, width: dr * 2, height: dr * 2)),
                         with: .color(Color.white.opacity(0.15 + 0.6 * drip)))
        }

        // 5. Subtle ice-crystal glints twinkling gently along the settled snow ridge.
        let glintPositions: [CGFloat] = [0.09, 0.18, 0.40, 0.61, 0.70, 0.86]
        for (idx, u) in glintPositions.enumerated() {
            let pulse = 0.25 + 0.75 * pow(0.5 + 0.5 * sin(t * (1.1 + Double(idx) * 0.27) + Double(idx) * 1.9), 2.4)
            let gx = inset + u * span
            let gy = rimY + drop(gx) - ChatSeasonalSnowGeometry.frontCrestHeight(u: u) + 1.6
            let gr: CGFloat = 1.15
            let rect = CGRect(x: gx - gr, y: gy - gr, width: gr * 2, height: gr * 2)
            let glintColor = isDark ? Color.white : Color(red: 0.46, green: 0.72, blue: 0.96)
            context.fill(Path(ellipseIn: rect), with: .color(glintColor.opacity(pulse * (isDark ? 0.75 : 0.55))))
        }
    }

    private func drawSettledPetals(in context: inout GraphicsContext, size: CGSize, isDark: Bool) {
        let w = size.width
        let rimY = Self.rimY
        let spots: [(u: CGFloat, angle: Double, scale: CGFloat, tone: Int)] = [
            (0.08, -0.35, 4.4, 0), (0.12, 0.42, 3.6, 1),
            (0.36, -0.18, 4.0, 2), (0.64, 0.28, 4.3, 0),
            (0.84, -0.45, 4.6, 1), (0.89, 0.32, 3.9, 2), (0.93, -0.12, 3.4, 0),
        ]
        let palette: [Color] = isDark
            ? [Color(red: 1.0, green: 0.76, blue: 0.84), Color(red: 1.0, green: 0.87, blue: 0.92), Color(red: 0.96, green: 0.64, blue: 0.76)]
            : [Color(red: 0.94, green: 0.54, blue: 0.68), Color(red: 0.97, green: 0.69, blue: 0.79), Color(red: 0.88, green: 0.44, blue: 0.60)]
        for spot in spots {
            let x = 14 + spot.u * max(w - 28, 1)
            let s = spot.scale
            var p = Path()
            p.move(to: CGPoint(x: 0, y: -s))
            p.addCurve(to: CGPoint(x: 0, y: s * 0.85), control1: CGPoint(x: s * 0.9, y: -s * 0.4), control2: CGPoint(x: s * 0.65, y: s * 0.5))
            p.addCurve(to: CGPoint(x: 0, y: -s), control1: CGPoint(x: -s * 0.65, y: s * 0.5), control2: CGPoint(x: -s * 0.9, y: -s * 0.4))
            p.closeSubpath()
            var layer = context
            layer.translateBy(x: x, y: rimY - 1.2)
            layer.rotate(by: .radians(spot.angle))
            layer.scaleBy(x: 1.15, y: 0.58)
            layer.fill(p, with: .color(palette[spot.tone].opacity(0.92)))
        }
    }

    private func drawSunlitRim(in context: inout GraphicsContext, size: CGSize, isDark: Bool) {
        let w = size.width
        let rimY = Self.rimY
        var line = Path()
        line.move(to: CGPoint(x: 18, y: rimY))
        line.addLine(to: CGPoint(x: max(w - 18, 19), y: rimY))
        let gold = isDark ? Color(red: 1.0, green: 0.88, blue: 0.54) : Color(red: 0.94, green: 0.72, blue: 0.22)
        context.stroke(
            line,
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: gold.opacity(0), location: 0),
                    .init(color: gold.opacity(isDark ? 0.55 : 0.62), location: 0.55),
                    .init(color: gold.opacity(isDark ? 0.72 : 0.75), location: 0.82),
                    .init(color: gold.opacity(0), location: 1),
                ]),
                startPoint: CGPoint(x: 18, y: rimY),
                endPoint: CGPoint(x: w - 18, y: rimY)
            ),
            style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
        )
    }

    private func drawSettledLeaves(in context: inout GraphicsContext, size: CGSize, isDark: Bool) {
        let w = size.width
        let rimY = Self.rimY
        let spots: [(u: CGFloat, angle: Double, scale: CGFloat, tone: Int)] = [
            (0.07, -0.32, 5.2, 0), (0.11, 0.36, 4.3, 1),
            (0.48, -0.22, 4.6, 2), (0.83, 0.26, 5.0, 3),
            (0.88, -0.40, 4.8, 0), (0.93, 0.18, 4.0, 1),
        ]
        let palette: [Color] = isDark
            ? [Color(red: 0.92, green: 0.47, blue: 0.22), Color(red: 0.95, green: 0.71, blue: 0.24),
               Color(red: 0.85, green: 0.32, blue: 0.24), Color(red: 0.88, green: 0.56, blue: 0.24)]
            : [Color(red: 0.82, green: 0.36, blue: 0.14), Color(red: 0.84, green: 0.58, blue: 0.14),
               Color(red: 0.74, green: 0.24, blue: 0.18), Color(red: 0.78, green: 0.46, blue: 0.16)]
        for spot in spots {
            let x = 14 + spot.u * max(w - 28, 1)
            let s = spot.scale
            var leaf = Path()
            leaf.move(to: CGPoint(x: 0, y: -s))
            leaf.addQuadCurve(to: CGPoint(x: 0, y: s), control: CGPoint(x: s * 0.95, y: 0))
            leaf.addQuadCurve(to: CGPoint(x: 0, y: -s), control: CGPoint(x: -s * 0.95, y: 0))
            leaf.closeSubpath()
            var layer = context
            layer.translateBy(x: x, y: rimY - 1.4)
            layer.rotate(by: .radians(spot.angle))
            layer.scaleBy(x: 1.25, y: 0.56)
            layer.fill(leaf, with: .color(palette[spot.tone].opacity(0.92)))
        }
    }
}

// MARK: - Snowy Fir Peeking Over the Composer (Winter)

/// A little cartoon fir standing in the deep end of the snow bed at the
/// composer's top right. It sits beneath the snow cap in z-order so the drift
/// buries its trunk. Static: it has no clock of its own.
struct ChatSeasonalComposerTree: View {
    @Environment(\.chatSeasonal) private var seasonal
    @Environment(\.colorScheme) private var colorScheme

    /// Drawn on a 44 x 48 grid and scaled up to `size`.
    private static let grid = CGSize(width: 44, height: 48)
    static let size = CGSize(width: 50, height: 55)
    /// How far the canvas bottom sits below the composer's top edge; the
    /// drift covers the trunk and the bottom scallops.
    static let sink: CGFloat = 2
    static let trailingInset: CGFloat = 24

    var body: some View {
        if seasonal.activeSeason == .winter {
            Canvas { context, size in
                drawFir(in: &context, size: size, isDark: colorScheme == .dark)
            }
            .frame(width: Self.size.width, height: Self.size.height)
            .padding(.trailing, Self.trailingInset)
            .offset(y: -(Self.size.height - Self.sink))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
        }
    }

    private func drawFir(in context: inout GraphicsContext, size: CGSize, isDark: Bool) {
        context.scaleBy(x: size.width / Self.grid.width, y: size.height / Self.grid.height)
        let cx = Self.grid.width / 2
        let base = Self.grid.height
        // A slight lean for a hand-drawn feel.
        context.translateBy(x: cx, y: base)
        context.rotate(by: .radians(-0.05))
        context.translateBy(x: -cx, y: -base)

        let outline = isDark ? Color(red: 0.05, green: 0.17, blue: 0.12) : Color(red: 0.09, green: 0.27, blue: 0.18)
        let needlesLight = isDark ? Color(red: 0.30, green: 0.66, blue: 0.45) : Color(red: 0.28, green: 0.62, blue: 0.40)
        let needlesMid = isDark ? Color(red: 0.18, green: 0.50, blue: 0.34) : Color(red: 0.17, green: 0.48, blue: 0.31)
        let needlesDeep = isDark ? Color(red: 0.11, green: 0.36, blue: 0.25) : Color(red: 0.11, green: 0.36, blue: 0.23)
        let snowEdge = isDark ? Color(red: 0.70, green: 0.80, blue: 0.94) : Color(red: 0.58, green: 0.72, blue: 0.88)

        // Trunk, mostly buried in the drift.
        let trunk = Path(roundedRect: CGRect(x: cx - 2.4, y: base - 8, width: 4.8, height: 8), cornerRadius: 1.2)
        context.fill(trunk, with: .color(isDark ? Color(red: 0.44, green: 0.29, blue: 0.19) : Color(red: 0.48, green: 0.31, blue: 0.19)))
        context.stroke(trunk, with: .color(outline), lineWidth: 0.9)

        func tier(top: CGFloat, bottom: CGFloat, halfWidth: CGFloat, scallops: Int) -> Path {
            var p = Path()
            let shelf = bottom - 1.5
            p.move(to: CGPoint(x: cx, y: top))
            p.addQuadCurve(to: CGPoint(x: cx + halfWidth, y: shelf),
                           control: CGPoint(x: cx + halfWidth * 0.36, y: top + (bottom - top) * 0.64))
            let step = 2 * halfWidth / CGFloat(scallops)
            for i in 0..<scallops {
                let x0 = cx + halfWidth - CGFloat(i) * step
                let x1 = x0 - step
                p.addQuadCurve(to: CGPoint(x: x1, y: shelf), control: CGPoint(x: (x0 + x1) / 2, y: bottom + 2.2))
            }
            p.addQuadCurve(to: CGPoint(x: cx, y: top),
                           control: CGPoint(x: cx - halfWidth * 0.36, y: top + (bottom - top) * 0.64))
            p.closeSubpath()
            return p
        }

        func drape(top: CGFloat, drapeY: CGFloat, halfWidth: CGFloat) -> Path {
            var p = Path()
            let left = cx - halfWidth - 2, right = cx + halfWidth + 2
            p.move(to: CGPoint(x: left, y: top - 3))
            p.addLine(to: CGPoint(x: right, y: top - 3))
            p.addLine(to: CGPoint(x: right, y: drapeY - 0.8))
            // Lumpy drips along the bottom edge, alternating long and short.
            let drips = 5
            let step = (right - left) / CGFloat(drips)
            for i in 0..<drips {
                let x0 = right - CGFloat(i) * step
                let x1 = x0 - step
                let depth: CGFloat = i % 2 == 0 ? 2.6 : 1.4
                p.addQuadCurve(to: CGPoint(x: x1, y: drapeY - 0.8), control: CGPoint(x: (x0 + x1) / 2, y: drapeY + depth))
            }
            p.closeSubpath()
            return p
        }

        // Bottom tier up, so each tier's scallops rest on the snow of the one below.
        let tiers: [(top: CGFloat, bottom: CGFloat, halfWidth: CGFloat, scallops: Int, drapeY: CGFloat)] = [
            (21, base - 6, 15.5, 4, 37.2),
            (12, 34, 12.0, 3, 27.2),
            (4, 24, 8.5, 3, 13.0),
        ]
        for t in tiers {
            let body = tier(top: t.top, bottom: t.bottom, halfWidth: t.halfWidth, scallops: t.scallops)
            context.fill(body, with: .linearGradient(
                Gradient(colors: [needlesLight, needlesMid, needlesDeep]),
                startPoint: CGPoint(x: cx - t.halfWidth, y: t.top),
                endPoint: CGPoint(x: cx + t.halfWidth, y: t.bottom)
            ))
            context.drawLayer { layer in
                layer.clip(to: body)
                let snow = drape(top: t.top, drapeY: t.drapeY, halfWidth: t.halfWidth)
                layer.fill(snow, with: .linearGradient(
                    Gradient(colors: [Color.white, isDark ? Color(red: 0.86, green: 0.92, blue: 1.0) : Color(red: 0.90, green: 0.95, blue: 1.0)]),
                    startPoint: CGPoint(x: cx, y: t.top), endPoint: CGPoint(x: cx, y: t.drapeY + 2)
                ))
                layer.stroke(snow, with: .color(snowEdge.opacity(0.9)), lineWidth: 0.7)
            }
            context.stroke(body, with: .color(outline), style: StrokeStyle(lineWidth: 1.0, lineJoin: .round))
        }

        // A mound of snow the tree stands in; the snow cap's drift runs into it.
        var mound = Path()
        mound.move(to: CGPoint(x: cx - 21, y: base + 1))
        mound.addCurve(to: CGPoint(x: cx + 2, y: base - 10),
                       control1: CGPoint(x: cx - 14, y: base - 4), control2: CGPoint(x: cx - 9, y: base - 10))
        mound.addCurve(to: CGPoint(x: cx + 21, y: base + 1),
                       control1: CGPoint(x: cx + 10, y: base - 10), control2: CGPoint(x: cx + 15, y: base - 4))
        mound.closeSubpath()
        context.fill(mound, with: .linearGradient(
            Gradient(colors: [Color.white, isDark ? Color(red: 0.82, green: 0.89, blue: 0.98) : Color(red: 0.86, green: 0.92, blue: 0.99)]),
            startPoint: CGPoint(x: cx, y: base - 10), endPoint: CGPoint(x: cx, y: base)
        ))
        if !isDark {
            context.stroke(mound, with: .color(Color(red: 0.54, green: 0.70, blue: 0.88).opacity(0.48)), lineWidth: 0.65)
        }

        // A puff of snow on the very top, and one glint.
        let puff = Path(ellipseIn: CGRect(x: cx - 2.6, y: 2.4, width: 5.2, height: 4.2))
        context.fill(puff, with: .color(.white))
        context.stroke(puff, with: .color(outline.opacity(0.85)), lineWidth: 0.8)
        context.fill(Path(ellipseIn: CGRect(x: cx - 5.2, y: 16.2, width: 1.6, height: 1.6)), with: .color(.white.opacity(0.95)))
    }
}

// MARK: - Quick Dismiss Pill ("Hide snow ×")

/// Subtle corner capsule to dismiss seasonal touches in one click. Re-enabling
/// lives in Settings → Appearance → Seasonal touches.
struct ChatSeasonalHidePill: View {
    var visible: Bool = true
    @AppStorage(ChatSeasonal.enabledKey) private var enabled = ChatSeasonal.defaultEnabled
    @Environment(\.chatSeasonal) private var seasonal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        if visible, let season = seasonal.activeSeason {
            Button {
                if reduceMotion {
                    enabled = false
                } else {
                    withAnimation(.easeOut(duration: 0.2)) { enabled = false }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(season.hideLabel)
                        .font(.system(size: 11, weight: .medium))
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .opacity(0.75)
                }
                .foregroundStyle(hovering ? HubTheme.Semantic.ink : HubTheme.Semantic.secondaryInk)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(HubTheme.Semantic.composerFill.opacity(hovering ? 0.92 : 0.72))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(hovering ? HubTheme.Semantic.composerRimFocused : HubTheme.Semantic.composerRim, lineWidth: 0.65)
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1.0 : 0.76)
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
            .padding(.top, 10)
            .padding(.trailing, 14)
            .help("Hide seasonal touches (re-enable anytime in Settings → Appearance)")
            .accessibilityLabel(season.hideLabel)
            .transition(.opacity)
        }
    }
}
