import AppKit
import ProviderHubRemoteCore

/// Colours, type and measures for the whole app. The values are the Mac app's
/// HubTheme.Semantic. Its translucent tints are composited over the surface
/// once here, so the transcript blends nothing: the Mac it is for has no GPU
/// worth blending on. The chrome can be glass (GlassSurface.swift): then the
/// panes are clear over a glass backdrop and take the tints themselves
/// (Theme.Pane), and the transcript becomes the Mac's opaque paper.
enum Theme {
    typealias Pair = (light: NSColor, dark: NSColor)

    static func rgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
    static func dynamic(_ pair: Pair) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? pair.dark : pair.light }
    }
    /// A tint as it looks on a base, as one opaque colour per appearance.
    private static func over(_ tint: Pair, _ base: Pair) -> NSColor {
        dynamic((blend(tint.light, base.light), blend(tint.dark, base.dark)))
    }
    /// A tint for a pane: on glass the tint itself, since composited onto
    /// glass it would be a solid patch; otherwise composited on the surface.
    /// Drawn over (NSRect.paint), never copied.
    private static func glassy(_ tint: Pair) -> NSColor {
        let solid: Pair = (blend(tint.light, surfacePair.light), blend(tint.dark, surfacePair.dark))
        return NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return Glass.isOn ? (dark ? tint.dark : tint.light) : (dark ? solid.dark : solid.light)
        }
    }
    /// A tint for the transcript and its dock: opaque either way, composited
    /// on the paper as it is now (a chosen background, glass's paper or the
    /// surface), so chips and cards sit right on a custom colour too.
    private static func onPaper(_ tint: Pair) -> NSColor {
        let made = (light: Composite(), dark: Composite())
        return NSColor(name: nil) { appearance in
            let dark = isDark(appearance), cache = dark ? made.dark : made.light
            let key = paperKey(dark: dark)
            if cache.key != key { cache.key = key; cache.colour = blend(dark ? tint.dark : tint.light, paperBase(dark: dark)) }
            return cache.colour
        }
    }
    /// One composited colour, kept until the paper under it changes.
    private final class Composite { var key = ""; var colour = NSColor.clear }

    static func isDark(_ appearance: NSAppearance) -> Bool { appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    /// What the paper is now, so composites made on another are made again.
    private static func paperKey(dark: Bool) -> String {
        (Hues.current.transcript?.stored ?? (Glass.isOn ? "glass" : "solid")) + (dark ? "|dark" : "|light")
    }
    /// The transcript's paper in one appearance: a chosen background is
    /// opaque in both window styles (the Mac's ChatHues.transcriptFill);
    /// otherwise glass's paper, or the surface while glass is off.
    private static func paperBase(dark: Bool) -> NSColor {
        if let hue = Hues.current.transcript { return chosen(.transcript, hue, dark: dark) }
        let pair = Glass.isOn ? paperPair : surfacePair
        return dark ? pair.dark : pair.light
    }
    /// A chosen surface colour, made once per choice and appearance.
    private static var chosenColours: [String: NSColor] = [:]
    private static func chosen(_ surface: ChatHueSurface, _ hue: ChatHue, dark: Bool) -> NSColor {
        let key = surface.rawValue + "|" + hue.stored + (dark ? "|dark" : "|light")
        if let made = chosenColours[key] { return made }
        if chosenColours.count > 64 { chosenColours.removeAll() }
        let made = surface.color(hue, dark: dark)
        chosenColours[key] = made
        return made
    }
    /// One colour while glass is on, another while it is off.
    private static func glass(_ on: Pair, off: Pair) -> NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let pair = Glass.isOn ? on : off
            return dark ? pair.dark : pair.light
        }
    }
    private static func blend(_ top: NSColor, _ bottom: NSColor) -> NSColor {
        let alpha = top.alphaComponent
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a * alpha + b * (1 - alpha) }
        return rgb(mix(top.redComponent, bottom.redComponent), mix(top.greenComponent, bottom.greenComponent),
                   mix(top.blueComponent, bottom.blueComponent))
    }

    private static let black = rgb(0, 0, 0), white = rgb(1, 1, 1)
    private static let surfacePair: Pair = (rgb(0.965, 0.965, 0.97), rgb(0.095, 0.098, 0.102))
    private static let paperPair: Pair = (rgb(244 / 255, 244 / 255, 246 / 255), rgb(18 / 255, 18 / 255, 18 / 255))
    private static let raisedTint: Pair = (black.withAlphaComponent(0.045), white.withAlphaComponent(0.045))
    private static let cardTint: Pair = (black.withAlphaComponent(0.065), black.withAlphaComponent(0.12))
    private static let selectionTint: Pair = (black.withAlphaComponent(0.09), white.withAlphaComponent(0.09))
    private static let hairlineTint: Pair = (black.withAlphaComponent(0.09), white.withAlphaComponent(0.07))
    private static let rimTint: Pair = (black.withAlphaComponent(0.14), white.withAlphaComponent(0.12))
    private static let composerPair: Pair = (white, rgb(37 / 255, 38 / 255, 41 / 255))
    private static let inkPair: Pair = (rgb(0.11, 0.11, 0.11), rgb(0.93, 0.93, 0.93))

    /// The window, and every pane while glass is off.
    static let surface = dynamic(surfacePair)
    /// The sidebar, header, inspector, popovers and sheets: clear on glass,
    /// where the glass backdrop under them shows, and the surface otherwise.
    static let pane = glass((rgb(0, 0, 0, 0), rgb(0, 0, 0, 0)), off: surfacePair)
    /// The transcript and the composer's dock. On glass it is paper, as the
    /// Mac's Glass style makes it (HubTheme.Glass.transcript): opaque #121212
    /// on dark, #F4F4F6 on light. A chosen background replaces either.
    static let paper = NSColor(name: nil) { paperBase(dark: isDark($0)) }
    /// Hover, chips and quiet wells.
    static let raised = onPaper(raisedTint)
    /// Code wells and cards.
    static let card = onPaper(cardTint)
    /// The selected row and the user's bubble.
    static let selection = onPaper(selectionTint)
    static let hairline = onPaper(hairlineTint)
    /// A firmer rule for the rim of a card that sits on the surface.
    static let rim = onPaper(rimTint)

    /// The same five on a pane (sidebar, header, inspector, popover, sheet).
    enum Pane {
        static let raised = glassy(raisedTint)
        static let card = glassy(cardTint)
        static let selection = glassy(selectionTint)
        static let hairline = glassy(hairlineTint)
        static let rim = glassy(rimTint)
    }
    static let composerFill = dynamic(composerPair)
    /// The composer's own card: a chosen composer colour, or the fill.
    static let composerSurface = NSColor(name: nil) { appearance in
        let dark = isDark(appearance)
        if let hue = Hues.current.composer { return chosen(.composer, hue, dark: dark) }
        return dark ? composerPair.dark : composerPair.light
    }
    /// The transcript's prose, and your words in your bubble: a chosen text
    /// colour, or the ink. Tool rows, notices and chrome keep the ink.
    static let prose = NSColor(name: nil) { appearance in
        let dark = isDark(appearance)
        if let hue = Hues.current.text { return chosen(.text, hue, dark: dark) }
        return dark ? inkPair.dark : inkPair.light
    }
    /// Today's colours in one appearance, before any choice: what Custom
    /// Colours previews and measures contrast against (ChatHueSettings.base).
    static func hueBase(dark: Bool, glass: Bool) -> ChatHueBase {
        let paper = glass ? paperPair : surfacePair
        return ChatHueBase(transcript: dark ? paper.dark : paper.light, text: dark ? inkPair.dark : inkPair.light,
                           bubble: dark ? selectionTint.dark : selectionTint.light, composer: dark ? composerPair.dark : composerPair.light)
    }

    /// Your message bubble: a chosen colour, or the selection tint on the paper.
    static let bubble = NSColor(name: nil) { appearance in
        let dark = isDark(appearance)
        if let hue = Hues.current.bubble { return chosen(.bubble, hue, dark: dark) }
        return blend(dark ? selectionTint.dark : selectionTint.light, paperBase(dark: dark))
    }
    static let composerRim = over((black.withAlphaComponent(0.12), white.withAlphaComponent(0.14)), composerPair)
    /// The same edge while the draft has the keyboard: a step brighter, still neutral.
    static let composerRimFocused = over((black.withAlphaComponent(0.26), white.withAlphaComponent(0.30)), composerPair)
    static let ink = dynamic(inkPair)
    static let secondaryInk = dynamic((inkPair.light.withAlphaComponent(0.6), inkPair.dark.withAlphaComponent(0.6)))
    static let tertiaryInk = dynamic((inkPair.light.withAlphaComponent(0.4), inkPair.dark.withAlphaComponent(0.4)))
    static let brand = dynamic((rgb(0.87, 0.34, 0.1), rgb(1.0, 0.43, 0.18)))
    static let approvalManual = dynamic((rgb(0.0, 0.45, 0.9), rgb(0.44, 0.71, 1.0)))
    static let failure = dynamic((rgb(0.86, 0.15, 0.15), rgb(0.93, 0.35, 0.35)))
    static let contextWarn = dynamic((rgb(0.80, 0.50, 0.0), rgb(0.94, 0.66, 0.25)))
    static let added = dynamic((rgb(0.07, 0.39, 0.16), rgb(0.49, 0.91, 0.53)))
    static let removed = dynamic((rgb(0.75, 0.13, 0.16), rgb(1.0, 0.63, 0.6)))
    static let link = dynamic((rgb(0.0, 0.4, 0.85), rgb(0.35, 0.65, 1.0)))
    /// The header's Git line, in the Mac's colours (ChatGitIndicator).
    static let gitAdded = NSColor.systemGreen
    static let gitRemoved = NSColor.systemRed
    static let gitAhead = dynamic((rgb(0.64, 0.43, 0.04), rgb(1, 0.77, 0.28)))
    static let gitBehind = NSColor.systemBlue
    /// The rim of a card that is waiting on the user, on the composer's fill.
    static let approvalRim = over((rgb(0.0, 0.45, 0.9, 0.45), rgb(0.44, 0.71, 1.0, 0.45)), composerPair)

    static func approvalColor(_ mode: String) -> NSColor {
        switch mode { case "accept_edits": return secondaryInk; case "yolo": return failure; default: return approvalManual }
    }
    static func approvalLabel(_ mode: String) -> String {
        switch mode { case "accept_edits": return "Accept Edits"; case "yolo": return "YOLO"; default: return "Manual" }
    }

    /// A provider accent from the branding catalogue, "#RRGGBB".
    static func accent(_ hex: String) -> NSColor {
        guard hex.count == 7, hex.hasPrefix("#"), let value = UInt32(hex.dropFirst(), radix: 16) else { return secondaryInk }
        return color(value)
    }
    static func color(_ value: UInt32) -> NSColor {
        rgb(CGFloat(value >> 16 & 255) / 255, CGFloat(value >> 8 & 255) / 255, CGFloat(value & 255) / 255)
    }

    /// One syntax palette for every surface, resolved per appearance.
    static let syntax: [ChatCodeHighlight.Kind: NSColor] = {
        var colours: [ChatCodeHighlight.Kind: NSColor] = [:]
        for kind in ChatCodeHighlight.Kind.allCases {
            colours[kind] = dynamic((color(ChatCodeHighlight.colour(kind, dark: false)),
                                     color(ChatCodeHighlight.colour(kind, dark: true))))
        }
        return colours
    }()

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: size, weight: weight) }
    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .monospacedSystemFont(ofSize: size, weight: weight) }
    static func italic(_ font: NSFont) -> NSFont {
        let converted = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        return converted.fontDescriptor.symbolicTraits.contains(.italic) ? converted : font
    }

    enum Radius {
        static let chip: CGFloat = 6, row: CGFloat = 8, code: CGFloat = 10, card: CGFloat = 14, composer: CGFloat = 16
    }
    /// The reading column at 100% zoom, and the margin either side of it.
    static let column: CGFloat = 760
    static let margin: CGFloat = 20

    static var isDark: Bool { NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    static var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// "now", "5m", "1h", "3d", "2w", then "21 Nov".
    static func relativeTime(_ time: Double?, now: Date = Date()) -> String {
        guard let time, time.isFinite else { return "" }
        let seconds = max(0, now.timeIntervalSince1970 - time)
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86400: return "\(Int(seconds / 3600))h"
        case ..<(86400 * 7): return "\(Int(seconds / 86400))d"
        case ..<(86400 * 28): return "\(Int(seconds / (86400 * 7)))w"
        default:
            let format = DateFormatter()
            format.dateFormat = "d MMM"
            return format.string(from: Date(timeIntervalSince1970: time))
        }
    }

    static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
    static func grouped(_ value: Int) -> String {
        let format = NumberFormatter()
        format.numberStyle = .decimal
        return format.string(from: NSNumber(value: value)) ?? String(value)
    }
}

/// SF Symbols with a fallback. Big Sur ships the SF Symbols 2 set and takes a
/// point size and weight only, so nothing here asks for palette or
/// hierarchical colour, and a name that is missing draws its text stand-in.
enum Symbols {
    private static let standIns: [String: String] = [
        "sidebar.left": "◧", "sidebar.right": "◨", "square.and.pencil": "✎", "magnifyingglass": "⌕", "paperclip": "⊕",
        "arrow.up": "↑", "arrow.down": "↓", "stop.fill": "■", "hand.raised.fill": "!", "exclamationmark.triangle.fill": "▲",
        "terminal": ">_", "doc.text": "≡", "filemenu.and.selection": "≡", "pencil": "✎", "globe": "◍", "person.2": "☺", "checkmark.circle.fill": "✓",
        "circle": "○", "chevron.right": "›", "chevron.down": "⌄", "gearshape": "⚙︎", "arrow.clockwise": "↻", "xmark": "✕",
        "plus": "+", "folder": "▭", "bubble.left.and.bubble.right": "❝", "pin": "⊙", "plusminus": "±", "list.bullet": "☰",
        "play.fill": "▶", "checkmark": "✓", "link": "∞", "questionmark.circle": "?",
        "clock": "◷", "bolt.fill": "ϟ", "ellipsis": "…", "minus.circle": "⊖", "chevron.left": "‹", "arrow.uturn.forward": "↷",
        "play.circle": "▷", "stop.circle": "◻︎",
        "arrow.up.left.and.arrow.down.right": "⤢", "arrow.down.right.and.arrow.up.left": "⤡",
    ]

    /// A template image; tint it with the control's contentTintColor or `tinted`.
    static func image(_ name: String, size: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSImage {
        if let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight)) {
            symbol.isTemplate = true
            return symbol
        }
        let label = NSAttributedString(string: standIns[name] ?? "•",
                                       attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: NSColor.black])
        let bounds = label.size()
        let image = NSImage(size: NSSize(width: ceil(bounds.width), height: ceil(bounds.height)), flipped: false) { _ in
            label.draw(at: .zero); return true
        }
        image.isTemplate = true
        return image
    }

    /// The symbol in one colour. The colour is resolved when it is drawn, so a
    /// dynamic colour follows the appearance.
    static func tinted(_ name: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor) -> NSImage {
        let base = image(name, size: size, weight: weight)
        return NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
}
