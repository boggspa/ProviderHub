import AppKit
import ProviderHubRemoteCore

/// Colours, type and measures for the whole app. The values are the Mac app's
/// HubTheme.Semantic. Its translucent tints are composited over the surface
/// once here, because every view in this app is opaque: the Mac it is for has
/// no GPU worth blending on.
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
    private static func blend(_ top: NSColor, _ bottom: NSColor) -> NSColor {
        let alpha = top.alphaComponent
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a * alpha + b * (1 - alpha) }
        return rgb(mix(top.redComponent, bottom.redComponent), mix(top.greenComponent, bottom.greenComponent),
                   mix(top.blueComponent, bottom.blueComponent))
    }

    private static let black = rgb(0, 0, 0), white = rgb(1, 1, 1)
    private static let surfacePair: Pair = (rgb(0.965, 0.965, 0.97), rgb(0.095, 0.098, 0.102))
    private static let composerPair: Pair = (white, rgb(37 / 255, 38 / 255, 41 / 255))
    private static let inkPair: Pair = (rgb(0.11, 0.11, 0.11), rgb(0.93, 0.93, 0.93))

    /// The window and every pane.
    static let surface = dynamic(surfacePair)
    /// Hover, chips and quiet wells.
    static let raised = over((black.withAlphaComponent(0.045), white.withAlphaComponent(0.045)), surfacePair)
    /// Code wells and cards.
    static let card = over((black.withAlphaComponent(0.065), black.withAlphaComponent(0.12)), surfacePair)
    /// The selected row and the user's bubble.
    static let selection = over((black.withAlphaComponent(0.09), white.withAlphaComponent(0.09)), surfacePair)
    static let hairline = over((black.withAlphaComponent(0.09), white.withAlphaComponent(0.07)), surfacePair)
    /// A firmer rule for the rim of a card that sits on the surface.
    static let rim = over((black.withAlphaComponent(0.14), white.withAlphaComponent(0.12)), surfacePair)
    static let composerFill = dynamic(composerPair)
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
        "terminal": ">_", "doc.text": "≡", "pencil": "✎", "globe": "◍", "person.2": "☺", "checkmark.circle.fill": "✓",
        "circle": "○", "chevron.right": "›", "chevron.down": "⌄", "gearshape": "⚙︎", "arrow.clockwise": "↻", "xmark": "✕",
        "plus": "+", "folder": "▭", "bubble.left.and.bubble.right": "❝", "pin": "⊙", "plusminus": "±", "list.bullet": "☰",
        "play.fill": "▶", "checkmark": "✓", "link": "∞", "questionmark.circle": "?",
        "clock": "◷", "bolt.fill": "ϟ", "ellipsis": "…", "minus.circle": "⊖", "chevron.left": "‹", "arrow.uturn.forward": "↷",
        "play.circle": "▷", "stop.circle": "◻︎",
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
