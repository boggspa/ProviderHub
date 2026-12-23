import AppKit
import Observation
import os
import SwiftUI

/// Short, selectable explanations shared by the inspector and Settings.
struct HubInfoButton: View {
    let title: String
    let text: String
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Image(systemName: "info.circle").font(.system(size: 12))
                .frame(width: 18, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(HubTheme.Semantic.secondaryInk)
        .help(title).accessibilityLabel(title)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                Text(text).font(.system(size: 12)).textSelection(.enabled)
            }
            .foregroundStyle(HubTheme.Semantic.ink)
            .fixedSize(horizontal: false, vertical: true)
            .padding(14).frame(width: 300, alignment: .leading)
        }
    }
}

/// Dynamic's hour at dawn and at dusk. The surfaces fade the whole way; the
/// text cannot, because light text darkening on dark paper turning light meets
/// it halfway, at 1:1. So the text changes once, at the turn, and until then
/// firms up toward plain black or white, which keeps it readable on the grey.
@Observable final class HubDaylight {
    static let shared = HubDaylight()

    /// 0 paints night's surfaces and 1 day's; nil outside the hour. Only the
    /// views that paint a surface read it, so a step redraws those alone.
    private(set) var daylight: Double?
    /// Whether the greys are close enough that system text needs firming too.
    private(set) var firming = false
    /// How firm, from 0 to 3. A colour is asked for it wherever it resolves,
    /// which need not be the main thread.
    @ObservationIgnored private let firmness = OSAllocatedUnfairLock(initialState: 0)
    var level: Int { firmness.withLock { $0 } }

    /// Moves to a moment of the hour. True when the text's firmness changed,
    /// which every colour already on screen has to be resolved again for.
    func set(_ value: Double?) -> Bool {
        if daylight != value { daylight = value }
        let next = value.map(Self.level(for:)) ?? 0
        guard next != level else { return false }
        firmness.withLock { $0 = next }
        if firming != (next > 1) { firming = next > 1 }
        return true
    }

    /// How near the turn each level starts, where 0 is the hour's ends.
    private static let starts = [0.1, 0.35, 0.65]
    static func level(for daylight: Double) -> Int {
        let nearness = 1 - abs(2 * daylight - 1)
        return starts.filter { nearness >= $0 }.count
    }

    /// The luminance black and white text read equally well on, 4.58:1 each.
    /// Every opaque surface passes through it at the turn.
    static let turnLuminance = 0.179

    static func surface(light: NSColor, dark: NSColor, daylight: Double) -> NSColor {
        let night = resolved(dark, dark: true), day = resolved(light, dark: false)
        var low = 0.0, high = 1.0
        for _ in 0..<14 {
            let middle = (low + high) / 2
            if luminance(mix(night, day, middle)) < turnLuminance { low = middle } else { high = middle }
        }
        let turn = mix(night, day, low)
        return daylight < 0.5 ? mix(night, turn, daylight * 2) : mix(turn, day, daylight * 2 - 1)
    }

    /// Plain text at a level: toward black or white, and a quieter ink toward
    /// 85%, so the two still differ at the turn.
    static func ink(_ color: NSColor, dark: Bool, level: Int) -> NSColor {
        guard level > 0 else { return color }
        let share = Double(level) / Double(starts.count)
        let own = resolved(color, dark: dark), alpha = own.alphaComponent
        let firm = mix(own.withAlphaComponent(1), dark ? .white : .black, share)
        return firm.withAlphaComponent(alpha + max(0, 0.85 - alpha) * share * (alpha < 1 ? 1 : 0))
    }

    /// How far a coloured mark stands off the paper, at the least. Even white
    /// has only 4.58:1 against the grey of the turn, so a mark that asked for
    /// much more than this would end white or black: its colour comes first,
    /// except for someone who asked macOS for more contrast.
    static var standing: Double { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 3 : 1.6 }

    /// A coloured mark at a level: its own hue, and as much of its colour as
    /// the screen has. Only its lightness gives way, as far as it takes to
    /// stand off every grey the paper passes through before the next level.
    /// Kept, since every colour on screen asks again at each level.
    static func tint(_ color: NSColor, dark: Bool, level: Int, standing: Double = HubDaylight.standing) -> NSColor {
        guard level > 0 else { return color }
        let own = resolved(color, dark: dark)
        let asked = Tint(red: own.redComponent, green: own.greenComponent, blue: own.blueComponent, dark: dark, level: level, standing: standing)
        if let known = tints.withLockUnchecked({ $0[asked] }) { return known.withAlphaComponent(own.alphaComponent) }
        let made = toned(own, dark: dark, level: level, standing: standing)
        tints.withLockUnchecked {
            if $0.count > 512 { $0.removeAll() }
            $0[asked] = made
        }
        return made.withAlphaComponent(own.alphaComponent)
    }
    private struct Tint: Hashable { let red, green, blue: CGFloat, dark: Bool, level: Int, standing: Double }
    private static let tints = OSAllocatedUnfairLock<[Tint: NSColor]>(uncheckedState: [:])

    private static func toned(_ own: NSColor, dark: Bool, level: Int, standing: Double) -> NSColor {
        let greys = [starts[level - 1], level < starts.count ? starts[level] : 1].map { nearness in
            luminance(surface(light: HubTheme.Glass.lightPaper, dark: HubTheme.Glass.darkPaper,
                              daylight: dark ? nearness / 2 : 1 - nearness / 2))
        }
        // A grey mark has no colour to be seen by, or to lose: it asks for 3:1.
        let tone = HubTone(own), asked = standing + max(0, 3 - standing) * max(0, 1 - tone.colourfulness / 0.1)
        let wanted = min(contrast(own, dark ? HubTheme.Glass.darkPaper : HubTheme.Glass.lightPaper), asked)
        // The text's side of the grey is the darker one by day and the lighter
        // by night. A mark across from it gains as the turn nears, so there a
        // little less will do, but crossing counts double below: only what is
        // bright by itself does, and a deep colour never turns pastel.
        let across = max(1, wanted * 0.85)
        let above = (max(greys[0], greys[1]) + 0.05) * (dark ? wanted : across) - 0.05
        let below = (min(greys[0], greys[1]) + 0.05) / (dark ? across : wanted) - 0.05
        guard tone.luminance < above, tone.luminance > below else { return own }
        /// The least change of lightness toward one end that gets there, and
        /// how far that is from the usual look, where lost colour counts double.
        func moved(to end: Double, reaching goal: Double) -> (tone: HubTone, cost: Double)? {
            guard (0...1).contains(goal) else { return nil }
            var near = 0.0, far = 1.0
            for _ in 0..<12 {
                let middle = (near + far) / 2
                let luminance = tone.at(tone.lightness + (end - tone.lightness) * middle).luminance
                if end == 1 ? luminance >= goal : luminance <= goal { far = middle } else { near = middle }
            }
            let made = tone.at(tone.lightness + (end - tone.lightness) * far)
            return (made, hypot((made.lightness - tone.lightness) * ((end == 1) == dark ? 1 : 2), 2 * (made.colourfulness - tone.colourfulness)))
        }
        return [moved(to: 1, reaching: above), moved(to: 0, reaching: below)].compactMap { $0 }
            .min { $0.cost < $1.cost }?.tone.color ?? own
    }

    static func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    static func luminance(_ color: NSColor) -> Double {
        let rgb = color.usingColorSpace(.sRGB) ?? .gray
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }
    static func linear(_ c: CGFloat) -> Double { c <= 0.04045 ? Double(c) / 12.92 : pow((Double(c) + 0.055) / 1.055, 2.4) }

    static func mix(_ a: NSColor, _ b: NSColor, _ share: Double) -> NSColor {
        guard let a = a.usingColorSpace(.sRGB), let b = b.usingColorSpace(.sRGB) else { return a }
        func at(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * CGFloat(share) }
        return NSColor(srgbRed: at(a.redComponent, b.redComponent), green: at(a.greenComponent, b.greenComponent),
                       blue: at(a.blueComponent, b.blueComponent), alpha: at(a.alphaComponent, b.alphaComponent))
    }

    /// A system colour as one appearance shows it.
    static func resolved(_ color: NSColor, dark: Bool) -> NSColor {
        var own = color
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            own = color.usingColorSpace(.sRGB) ?? color
        }
        return own
    }
}

/// A colour by how it looks (OKLab): a lightness, and colour on two axes. Its
/// lightness can move with the hue held, where mixing with white or black
/// turns red pink and washes the rest out.
struct HubTone {
    var lightness: Double, a: Double, b: Double
    var colourfulness: Double { hypot(a, b) }
    var luminance: Double { let c = linear; return 0.2126 * c.red + 0.7152 * c.green + 0.0722 * c.blue }

    init(_ color: NSColor) {
        let rgb = color.usingColorSpace(.sRGB) ?? .gray
        let red = HubDaylight.linear(rgb.redComponent), green = HubDaylight.linear(rgb.greenComponent), blue = HubDaylight.linear(rgb.blueComponent)
        let l = cbrt(0.4122214708 * red + 0.5363325363 * green + 0.0514459929 * blue)
        let m = cbrt(0.2119034982 * red + 0.6806995451 * green + 0.1073969566 * blue)
        let s = cbrt(0.0883024619 * red + 0.2817188376 * green + 0.6299787005 * blue)
        lightness = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
    }

    private var linear: (red: Double, green: Double, blue: Double) {
        let l = pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3)
        return (4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    }
    private var fits: Bool { let c = linear, range = -0.0001...1.0001; return range.contains(c.red) && range.contains(c.green) && range.contains(c.blue) }

    /// The same hue at another lightness, with as much of the colour as the
    /// screen can show there.
    func at(_ lightness: Double) -> HubTone {
        func with(_ share: Double) -> HubTone { var tone = self; tone.lightness = lightness; tone.a *= share; tone.b *= share; return tone }
        guard !with(1).fits else { return with(1) }
        var low = 0.0, high = 1.0
        for _ in 0..<12 {
            let middle = (low + high) / 2
            if with(middle).fits { low = middle } else { high = middle }
        }
        return with(low)
    }

    var color: NSColor {
        func coded(_ c: Double) -> CGFloat { let v = min(max(c, 0), 1); return CGFloat(v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055) }
        let c = linear
        return NSColor(srgbRed: coded(c.red), green: coded(c.green), blue: coded(c.blue), alpha: 1)
    }
}

/// An opaque surface: its light and dark colours, and the fade between them.
struct HubSurface {
    let light: NSColor
    let dark: NSColor
    /// One appearance's own colour whatever the hour, for previews and for
    /// measuring contrast.
    let still: NSColor

    init(light: NSColor, dark: NSColor) {
        self.light = light; self.dark = dark
        still = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
    }

    /// What to paint now. Read it from a view's body, which then follows the
    /// hour's steps.
    var color: Color {
        guard let daylight = HubDaylight.shared.daylight else { return Color(nsColor: still) }
        return Color(nsColor: HubDaylight.surface(light: light, dark: dark, daylight: daylight))
    }
}

/// A snapshot of existing UI values, with filled-button label ink applied,
/// plus the appearance preference and the semantic colours that follow it.
enum HubTheme {
    /// The app-wide preference applied to every window through NSApp.appearance.
    enum Appearance {
        enum Mode: String, CaseIterable {
            case system, light, dark, dynamic

            var title: String {
                switch self {
                case .system: return "System"
                case .light: return "Light"
                case .dark: return "Dark"
                case .dynamic: return "Dynamic"
                }
            }

            func appearanceName(sunIsUp: Bool?) -> NSAppearance.Name? {
                switch self {
                case .system: return nil
                case .light: return .aqua
                case .dark: return .darkAqua
                case .dynamic: return sunIsUp.map { $0 ? .aqua : .darkAqua }
                }
            }
        }

        static let defaultsKey = "hubAppearance"

        /// The default follows macOS: the compact shell and the classic pages
        /// both resolve their colours per appearance, so a user who never
        /// chooses gets the hub in whatever their Mac is wearing.
        static var mode: Mode {
            get { Mode(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .system }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
        }

        /// Whether the effective appearance is dark, for code that cannot use
        /// a dynamic colour (for example a view that paints its own material).
        @MainActor static var isDark: Bool {
            let effective = NSApp.effectiveAppearance
            return effective.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
    }

    /// The main window's surface, independent of its Light/Dark/System choice.
    /// Glass preserves the existing shell; Solid uses an opaque macOS neutral.
    enum WindowStyle {
        enum Mode: String, CaseIterable {
            case glass, solid

            var title: String { self == .glass ? "Glass" : "Solid" }
            var icon: String { self == .glass ? "square.on.square" : "square.fill" }
        }

        static let defaultsKey = "hubWindowStyle"
        static var mode: Mode {
            Mode(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .glass
        }
    }

    /// Pane fills that exist only in Glass mode, where the desktop shows through
    /// the window and nothing separates a pane from its neighbour. Solid mode
    /// paints an opaque window background already, so it keeps none of these.
    enum Glass {
        /// The sidebar and the inspector take one step off the glass: a lighter
        /// gray on dark, a deeper one on light, so the panes frame the centre.
        static let pane = Semantic.dynamic(light: NSColor.black.withAlphaComponent(0.06),
                                           dark: NSColor.white.withAlphaComponent(0.07))
        /// The transcript stops being glass and becomes paper: solid #121212 on
        /// dark, its light counterpart #F4F4F6 on light. Text keeps its
        /// contrast either way because both are opaque.
        static let lightPaper = NSColor(red: 244 / 255, green: 244 / 255, blue: 246 / 255, alpha: 1)
        static let darkPaper = NSColor(red: 18 / 255, green: 18 / 255, blue: 18 / 255, alpha: 1)
        static let paper = HubSurface(light: lightPaper, dark: darkPaper)
        static var transcript: Color { paper.color }
    }

    /// Colours that resolve per appearance. Each is a dynamic NSColor, so a
    /// SwiftUI view that uses it re-renders when the appearance changes
    /// without any state of its own. The dark values are today's constants;
    /// the light values are their counterparts on a light window. The opaque
    /// surfaces are read afresh instead: Dynamic fades them (HubDaylight).
    enum Semantic {
        /// The window or page background.
        static var surface: Color { page.color }
        private static let page = HubSurface(light: NSColor(red: 0.965, green: 0.965, blue: 0.97, alpha: 1),
                                             dark: NSColor(red: 0.095, green: 0.098, blue: 0.102, alpha: 1))
        /// The Solid window, as macOS paints it.
        static var window: Color { solid.color }
        private static let solid = HubSurface(light: .windowBackgroundColor, dark: .windowBackgroundColor)
        /// A card, row or panel lifted off the surface.
        static let raisedSurface = dynamic(light: NSColor.black.withAlphaComponent(0.045),
                                           dark: NSColor.white.withAlphaComponent(0.045))
        /// Container tint, kept separate from hover and control surfaces.
        /// Translucency retains the window's Glass/Solid character.
        static let cardFill = dynamic(light: NSColor.black.withAlphaComponent(0.065),
                                      dark: NSColor.black.withAlphaComponent(0.12))
        /// An opaque card on the paper: a lane, and what waits on the user
        /// above it. It stands on the sky, so nothing may show through.
        static var laneFill: Color { lane.color }
        private static let lane = HubSurface(light: NSColor(red: 252 / 255, green: 252 / 255, blue: 253 / 255, alpha: 1),
                                             dark: NSColor(red: 27 / 255, green: 27 / 255, blue: 29 / 255, alpha: 1))
        /// A restrained brand fallback for containers without a provider.
        static let cardRim = accentOnSurface.opacity(0.20)
        /// An opaque writing surface, lifted above the surrounding window.
        static var composerFill: Color { composer.color }
        static let composer = HubSurface(light: .white, dark: NSColor(red: 37 / 255, green: 38 / 255, blue: 41 / 255, alpha: 1))
        /// A neutral edge that stays consistent when the selected model changes.
        static let composerRim = dynamic(light: NSColor.black.withAlphaComponent(0.12),
                                         dark: NSColor.white.withAlphaComponent(0.14))
        /// The same edge while the composer has the keyboard: a step brighter,
        /// still neutral. Focus is never a coloured glow.
        static let composerRimFocused = dynamic(light: NSColor.black.withAlphaComponent(0.26),
                                                dark: NSColor.white.withAlphaComponent(0.30))
        /// A selected navigation row or an active control background.
        static let selection = dynamic(light: NSColor.black.withAlphaComponent(0.09),
                                       dark: NSColor.white.withAlphaComponent(0.09))
        /// The one-point rule between panes and rows.
        static let hairline = dynamic(light: NSColor.black.withAlphaComponent(0.09),
                                      dark: NSColor.white.withAlphaComponent(0.07))
        /// Primary text.
        static let ink = Color(nsColor: nsInk)
        /// Primary text for AppKit text views, such as Chat's selectable transcript.
        static let nsInk = firming(stillInk)
        /// The same text whatever the hour, for previews and contrast.
        static let stillInk = NSColor(name: nil) {
            NSColor(white: $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.93 : 0.11, alpha: 1)
        }
        /// Secondary text and glyphs.
        static let secondaryInk = Color(nsColor: firming(stillInk.withAlphaComponent(0.6)))
        /// The brand accent as it should sit on the surface of each appearance.
        static let accentOnSurface = dynamic(light: NSColor(red: 0.87, green: 0.34, blue: 0.1, alpha: 1),
                                             dark: NSColor(red: 1.0, green: 0.43, blue: 0.18, alpha: 1))
        /// Label ink for text drawn on `accentOnSurface`.
        static let inkOnAccent = Color.white
        /// Approval mode as state colour. Manual asks first (blue, the tint
        /// TaskWraith gives plan/read-only); Accept Edits is deliberately
        /// neutral; YOLO runs tools unprompted (red, its full-access tint).
        /// Light values are the AA-on-white allocations, dark their brighter
        /// counterparts on the dark surface.
        static let approvalManual = dynamic(light: NSColor(red: 0.0, green: 0.45, blue: 0.9, alpha: 1),
                                            dark: NSColor(red: 0.44, green: 0.71, blue: 1.0, alpha: 1))
        static let approvalAcceptEdits = secondaryInk
        static let approvalYolo = dynamic(light: NSColor(red: 0.86, green: 0.15, blue: 0.15, alpha: 1),
                                          dark: NSColor(red: 0.93, green: 0.35, blue: 0.35, alpha: 1))
        /// Context pressure, on TaskWraith's wheel thresholds: amber from 80%
        /// of the window, red from 95%. Below that the provider accent shows.
        static let contextWarn = dynamic(light: NSColor(red: 0.80, green: 0.50, blue: 0.0, alpha: 1),
                                         dark: NSColor(red: 0.94, green: 0.66, blue: 0.25, alpha: 1))
        static let contextCritical = approvalYolo
        /// A veil over Glass so text holds on a busy wallpaper: black on
        /// dark, white on light, at 75%. Solid is opaque and needs none.
        static var glassScrim: Color { scrim.color }
        private static let scrim = HubSurface(light: NSColor.white.withAlphaComponent(0.75),
                                              dark: NSColor.black.withAlphaComponent(0.75))

        static func dynamic(light: NSColor, dark: NSColor) -> Color {
            Color(nsColor: dynamicNS(light: light, dark: dark))
        }

        /// An opaque colour here is a mark on a surface, so near Dynamic's turn
        /// it is kept off the grey; a wash changes with the appearance.
        static func dynamicNS(light: NSColor, dark: NSColor) -> NSColor {
            NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let own = isDark ? dark : light
                let level = HubDaylight.shared.level
                return level == 0 || own.alphaComponent < 1 ? own : HubDaylight.tint(own, dark: isDark, level: level)
            }
        }

        /// A provider's or a status's own colour, the same in either appearance,
        /// kept off the grey near Dynamic's turn. Kept per colour: views compare the
        /// colours they are given, and a new instance never equals the last.
        static func mark(_ color: Color) -> Color {
            marks.withLock { known in
                if let mark = known[color] { return mark }
                if known.count > 256 { known.removeAll() }
                let own = NSColor(color)
                let mark = Color(nsColor: dynamicNS(light: own, dark: own))
                known[color] = mark
                return mark
            }
        }
        private static let marks = OSAllocatedUnfairLock<[Color: Color]>(initialState: [:])

        /// Plain text in `color`, firmed near Dynamic's turn.
        static func firming(_ color: NSColor) -> NSColor {
            NSColor(name: nil) { appearance in
                let level = HubDaylight.shared.level
                guard level > 0 else { return color }
                return HubDaylight.ink(color, dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua, level: level)
            }
        }
    }

    enum Surface {
        // MistralBridge.swift:1171.
        static let window = Color(red: 0.095, green: 0.098, blue: 0.102)
        // MistralBridge.swift:1148; preserve this tint until glass is approved.
        static let sidebarTint = Color.black.opacity(0.15)
        // MistralBridge.swift:1108; also used by catalogue rows and footer bars.
        static let raised = Color.white.opacity(0.045)
        // MistralBridge.swift:1139; applies only to the selected navigation row.
        static let navigationSelection = Color.white.opacity(0.09)
    }

    enum Accent {
        // MistralBridge.swift:5; the mark and prominent controls share one orange.
        static let brand = Color(red: 1.0, green: 0.43, blue: 0.18)
    }

    enum Material {
        /// Reserved by the design brief, not extracted from an existing view.
        /// Future use: one NSVisualEffectView behind the 200pt sidebar only.
        /// Declaring its material neither creates a view nor enables vibrancy.
        static let sidebar: NSVisualEffectView.Material = .sidebar
    }

    enum Separator {
        // MistralBridge.swift:1109,1149; do not replace native Divider() with it.
        static let subtle = Color.white.opacity(0.07)
        // MistralBridge.swift:1109,1149; one point, not a device-pixel hairline.
        static let width: CGFloat = 1
    }

    enum Radius {
        // HubLayout.swift:223; CodexHarness.swift:404; navigation also uses 8.
        static let row: CGFloat = 8
        // ProviderViews.swift:51-52.
        static let providerTile: CGFloat = 10
        // MistralBridge.swift:1236.
        static let metric: CGFloat = 12
        // MistralBridge.swift:1108-1109.
        static let panel: CGFloat = 14
        /// Chat's composer, the one surface rounder than a panel.
        static let composer: CGFloat = 16
    }

    /// The recurring subset of today's spacing scale. Other literals such as
    /// 5, 7, 10 and 11 remain distinct; never round them to a nearby token.
    enum Spacing {
        // HubLayout.swift:77; DevinAgentsView.swift:83,101.
        static let xs: CGFloat = 4
        // HubLayout.swift:131,208,210; CodexHarness.swift:295.
        static let sm: CGFloat = 8
        // HubLayout.swift:41,183; ProviderViews.swift:50,58.
        static let md: CGFloat = 12
        // MistralBridge.swift:1106; HubLayout.swift:21,51.
        static let lg: CGFloat = 18
        // MistralBridge.swift:1107,1152.
        static let xl: CGFloat = 22
        // MistralBridge.swift:1160.
        static let xxl: CGFloat = 30
    }

    enum Typography {
        // MistralBridge.swift:1196.
        static let pageTitle = Font.system(size: 27, weight: .semibold)
        // HubLayout.swift:78; ProviderViews.swift:61.
        static let paneTitle = Font.system(size: 18, weight: .semibold)
        // MistralBridge.swift:1197; not the 13pt medium preference label.
        static let body = Font.system(size: 13)
        // HubLayout.swift:212; ProviderViews.swift:150.
        // CodexHarness.swift:394 currently uses semibold and is not equivalent.
        static let rowTitle = Font.system(size: 12, weight: .medium)
        // HubLayout.swift:42,185; CodexHarness.swift:395.
        // Native .caption and monospaced 11pt fonts remain separate choices.
        static let detail = Font.system(size: 11)
    }

    enum Layout {
        // MistralBridge.swift:1148; includes the existing sidebar padding.
        static let sidebarWidth: CGFloat = 200
    }

    enum Control {
        // MistralBridge.swift:1187; HubLayout.swift:280; CodexHarness.swift:503.
        // The standard macOS style; control size remains a per-view decision.
        static let prominentButton = BorderedProminentButtonStyle()
        /// Label color for a filled prominent button on `Accent.brand`.
        static let ink = Color.white
    }
}

// The status colours, everywhere in the app: these take the place of SwiftUI's
// own `.green`, `.red`, `.orange` and `.blue`, which would sink into the grey
// at Dynamic's turn. Away from it each is exactly the system's.
extension Color {
    static let green = HubTheme.Semantic.mark(Color(nsColor: .systemGreen))
    static let red = HubTheme.Semantic.mark(Color(nsColor: .systemRed))
    static let orange = HubTheme.Semantic.mark(Color(nsColor: .systemOrange))
    static let blue = HubTheme.Semantic.mark(Color(nsColor: .systemBlue))
}

extension ShapeStyle where Self == Color {
    static var green: Color { Color.green }
    static var red: Color { Color.red }
    static var orange: Color { Color.orange }
    static var blue: Color { Color.blue }
}
