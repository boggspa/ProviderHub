import AppKit

// The Mac app's Custom Colours (ChatHues.swift), without its SwiftUI: a hue
// and an intensity for each of the four reading surfaces (the transcript's
// background, its text, the composer and your message bubble). A choice is
// never a fixed colour: each surface keeps its own brightness per appearance
// and takes only the hue, so one choice is a deep tint on Dark and a pale
// wash on Light. The maths is the Mac's, kept to its values by EffectsTests.

/// One surface's choice: whole degrees round the wheel, and how far from grey.
struct ChatHue: Equatable, Hashable {
    var hue: Double
    var intensity: Double

    init(hue: Double, intensity: Double) {
        let wrapped = hue.isFinite ? hue.truncatingRemainder(dividingBy: 360) : 0
        let degrees = (wrapped < 0 ? wrapped + 360 : wrapped).rounded()
        self.hue = degrees >= 360 ? 0 : degrees
        self.intensity = ((intensity.isFinite ? min(max(intensity, 0), 1) : 0) * 100).rounded() / 100
    }

    /// The stored "hue,intensity"; anything else, the empty string included, is Default.
    init?(stored: String) {
        let parts = stored.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let hue = Double(parts[0].trimmingCharacters(in: .whitespaces)), hue.isFinite,
              let intensity = Double(parts[1].trimmingCharacters(in: .whitespaces)), intensity.isFinite else { return nil }
        self.init(hue: hue, intensity: intensity)
    }

    var stored: String {
        String(Int(hue)) + "," + String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), intensity)
    }

    /// The choice as one recognisable colour, for a swatch or a thumb.
    var vivid: NSColor { Self.color(hue: hue, saturation: 0.25 + intensity * 0.6, brightness: 0.88) }

    /// HSB to sRGB by hand, so every caller gets the same components.
    static func color(hue: Double, saturation: Double, brightness: Double, alpha: Double = 1) -> NSColor {
        let s = min(max(saturation, 0), 1), v = min(max(brightness, 0), 1)
        let sector = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let index = Int(sector.rounded(.down)) % 6, fraction = sector - sector.rounded(.down)
        let p = v * (1 - s), q = v * (1 - s * fraction), t = v * (1 - s * (1 - fraction))
        let (r, g, b): (Double, Double, Double)
        switch index {
        case 0: (r, g, b) = (v, t, p)
        case 1: (r, g, b) = (q, v, p)
        case 2: (r, g, b) = (p, v, t)
        case 3: (r, g, b) = (p, q, v)
        case 4: (r, g, b) = (t, p, v)
        default: (r, g, b) = (v, p, q)
        }
        return NSColor(srgbRed: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(alpha))
    }

    /// The picker's starting swatches, as the Mac's.
    static let presets: [(name: String, hue: ChatHue)] = [
        ("Slate", ChatHue(hue: 215, intensity: 0.3)), ("Ocean", ChatHue(hue: 205, intensity: 0.7)),
        ("Teal", ChatHue(hue: 175, intensity: 0.6)), ("Sage", ChatHue(hue: 135, intensity: 0.45)),
        ("Sand", ChatHue(hue: 38, intensity: 0.55)), ("Coral", ChatHue(hue: 12, intensity: 0.6)),
        ("Rose", ChatHue(hue: 340, intensity: 0.55)), ("Violet", ChatHue(hue: 265, intensity: 0.45)),
    ]
}

/// The four surfaces a hue can be chosen for.
enum ChatHueSurface: String, CaseIterable {
    case transcript, text, composer, bubble

    var title: String {
        switch self {
        case .transcript: return "Transcript background"
        case .text: return "Transcript text"
        case .composer: return "Composer fill"
        case .bubble: return "Your message bubble"
        }
    }
    var shortTitle: String {
        switch self {
        case .transcript: return "Background"
        case .text: return "Text"
        case .composer: return "Composer"
        case .bubble: return "Bubble"
        }
    }
    /// The Mac's keys, in this app's preferences.
    var defaultsKey: String {
        switch self {
        case .transcript: return "chatHueTranscript"
        case .text: return "chatHueText"
        case .composer: return "chatHueComposer"
        case .bubble: return "chatHueBubble"
        }
    }

    /// The brightness the surface sits at in each appearance, and the
    /// saturation a full intensity reaches there (ChatHueSurface.tone).
    func tone(dark: Bool) -> (brightness: Double, saturation: Double) {
        switch self {
        case .transcript: return dark ? (0.11, 0.60) : (0.965, 0.12)
        case .text: return dark ? (0.97, 0.60) : (0.26, 0.85)
        case .composer: return dark ? (0.19, 0.50) : (1.0, 0.08)
        case .bubble: return dark ? (0.28, 0.65) : (0.90, 0.30)
        }
    }

    /// The surface's colour for a choice in one appearance, opaque sRGB.
    func color(_ hue: ChatHue, dark: Bool) -> NSColor {
        let tone = tone(dark: dark)
        return ChatHue.color(hue: hue.hue, saturation: tone.saturation * hue.intensity, brightness: tone.brightness)
    }
}

/// Every surface's choice; nil is Default.
struct ChatHues: Equatable {
    var transcript: ChatHue?
    var text: ChatHue?
    var composer: ChatHue?
    var bubble: ChatHue?

    init(transcript: ChatHue? = nil, text: ChatHue? = nil, composer: ChatHue? = nil, bubble: ChatHue? = nil) {
        self.transcript = transcript; self.text = text; self.composer = composer; self.bubble = bubble
    }
    init(defaults: UserDefaults) {
        self.init(transcript: defaults.string(forKey: ChatHueSurface.transcript.defaultsKey).flatMap(ChatHue.init(stored:)),
                  text: defaults.string(forKey: ChatHueSurface.text.defaultsKey).flatMap(ChatHue.init(stored:)),
                  composer: defaults.string(forKey: ChatHueSurface.composer.defaultsKey).flatMap(ChatHue.init(stored:)),
                  bubble: defaults.string(forKey: ChatHueSurface.bubble.defaultsKey).flatMap(ChatHue.init(stored:)))
    }

    subscript(surface: ChatHueSurface) -> ChatHue? {
        get {
            switch surface {
            case .transcript: return transcript
            case .text: return text
            case .composer: return composer
            case .bubble: return bubble
            }
        }
        set {
            switch surface {
            case .transcript: transcript = newValue
            case .text: text = newValue
            case .composer: composer = newValue
            case .bubble: bubble = newValue
            }
        }
    }

    var isDefault: Bool { ChatHueSurface.allCases.allSatisfy { self[$0] == nil } }

    /// The opaque colours one appearance shows: the preview's and the contrast check's.
    struct Resolved {
        var transcript: NSColor
        var text: NSColor
        var bubble: NSColor
        var composer: NSColor
        /// The composer's own text, which keeps the default ink.
        var composerText: NSColor
    }

    func resolved(dark: Bool, base: ChatHueBase) -> Resolved {
        let background = transcript.map { ChatHueSurface.transcript.color($0, dark: dark) } ?? base.transcript
        return Resolved(transcript: background,
                        text: text.map { ChatHueSurface.text.color($0, dark: dark) } ?? base.text,
                        bubble: bubble.map { ChatHueSurface.bubble.color($0, dark: dark) } ?? ChatContrast.composite(base.bubble, over: background),
                        composer: composer.map { ChatHueSurface.composer.color($0, dark: dark) } ?? base.composer,
                        composerText: base.text)
    }

    /// Low-contrast pairs in either appearance, flagged, never fixed.
    func contrastIssues(base: (_ dark: Bool) -> ChatHueBase) -> [ChatContrastIssue] {
        guard !isDefault else { return [] }
        var issues: [ChatContrastIssue] = []
        for dark in [false, true] {
            let colours = resolved(dark: dark, base: base(dark))
            if text != nil || transcript != nil {
                let ratio = ChatContrast.ratio(colours.text, colours.transcript)
                if ratio < ChatContrast.minimum { issues.append(ChatContrastIssue(pair: "Text on the background", dark: dark, ratio: ratio)) }
            }
            if text != nil || bubble != nil || transcript != nil {
                let ratio = ChatContrast.ratio(colours.text, colours.bubble)
                if ratio < ChatContrast.minimum { issues.append(ChatContrastIssue(pair: "Text in your bubble", dark: dark, ratio: ratio)) }
            }
        }
        return issues
    }
}

/// Today's colours in one appearance, which the contrast check measures against.
struct ChatHueBase {
    var transcript: NSColor
    var text: NSColor
    var bubble: NSColor
    var composer: NSColor
}

struct ChatContrastIssue: Equatable {
    var pair: String
    var dark: Bool
    var ratio: Double
    var message: String {
        pair + " is " + String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), ratio) + ":1 in "
            + (dark ? "Dark" : "Light") + ". Aim for 4.5:1."
    }
}

enum ChatContrast {
    /// WCAG AA for body text.
    static let minimum = 4.5

    static func luminance(_ color: NSColor) -> Double {
        guard let rgb = color.usingColorSpace(.sRGB) else { return 0 }
        func linear(_ c: CGFloat) -> Double {
            let c = Double(c)
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }

    static func ratio(_ a: NSColor, _ b: NSColor) -> Double {
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// `top`, at its own alpha, over an opaque `bottom`.
    static func composite(_ top: NSColor, over bottom: NSColor) -> NSColor {
        guard let t = top.usingColorSpace(.sRGB), let b = bottom.usingColorSpace(.sRGB) else { return bottom }
        let a = Double(t.alphaComponent)
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { CGFloat(Double(x) * a + Double(y) * (1 - a)) }
        return NSColor(srgbRed: mix(t.redComponent, b.redComponent), green: mix(t.greenComponent, b.greenComponent),
                       blue: mix(t.blueComponent, b.blueComponent), alpha: 1)
    }
}

/// The choices this app paints with now. Colours read `current` when they
/// are drawn, so a change needs only a redraw, never a new layout.
enum Hues {
    static let changed = Notification.Name("ProviderHubRemote.huesChanged")
    private static var preferences: UserDefaults = .standard
    /// Read by colours at draw time, so it is stored, not looked up.
    private(set) static var current = ChatHues()

    static func start(preferences: UserDefaults) {
        self.preferences = preferences
        current = ChatHues(defaults: preferences)
    }

    /// One surface's choice, or nil for Default; only a change is written.
    static func set(_ hue: ChatHue?, for surface: ChatHueSurface) {
        guard current[surface] != hue else { return }
        if let hue { preferences.set(hue.stored, forKey: surface.defaultsKey) } else { preferences.removeObject(forKey: surface.defaultsKey) }
        current[surface] = hue
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static func resetAll() {
        guard !current.isDefault else { return }
        for surface in ChatHueSurface.allCases { preferences.removeObject(forKey: surface.defaultsKey) }
        current = ChatHues()
        NotificationCenter.default.post(name: changed, object: nil)
    }

    /// For snapshots and tests: choices without touching the preferences.
    static func show(_ hues: ChatHues) {
        current = hues
        NotificationCenter.default.post(name: changed, object: nil)
    }
}
