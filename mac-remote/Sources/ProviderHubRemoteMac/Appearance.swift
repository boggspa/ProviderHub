import AppKit
import CoreText

// The Mac app's Settings ▸ Appearance switches that are this app's own:
// the theme pinned Light or Dark (HubTheme.Appearance), and the reading
// font and its size (ChatFonts, ChatTextStyle). Each keeps the Mac's key in
// this app's preferences, and says when it changes so the panes draw again.

/// Follow macOS, or pin Light or Dark.
enum Appearance {
    enum Mode: String, CaseIterable {
        case system, light, dark

        var title: String {
            switch self {
            case .system: return "System"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }
        var name: NSAppearance.Name? {
            switch self {
            case .system: return nil
            case .light: return .aqua
            case .dark: return .darkAqua
            }
        }
    }

    static let key = "hubAppearance"
    static let changed = Notification.Name("ProviderHubRemote.appearanceChanged")
    private static var preferences: UserDefaults = .standard

    static func start(preferences: UserDefaults) {
        self.preferences = preferences
        apply()
    }

    static var mode: Mode {
        get { Mode(rawValue: preferences.string(forKey: key) ?? "") ?? .system }
        set {
            preferences.set(newValue.rawValue, forKey: key)
            apply()
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// The app wears the pinned appearance, or the system's.
    static func apply() {
        NSApp?.appearance = mode.name.flatMap(NSAppearance.init(named:))
    }
}

/// The reading font: the transcript's prose and the draft, as the Mac's
/// Typography settings set them. Tool rows, headers and buttons keep the
/// system font; the zoom (⌘+, ⌘−) multiplies both.
enum Typography {
    struct Choice {
        let id: String
        let title: String
        let postScriptName: String?
        let resource: String?
    }
    /// The Mac's choices (ChatFonts.choices). The three open fonts ship in the
    /// app with their licences (build.sh copies Source/fonts).
    static let choices: [Choice] = [
        Choice(id: "system", title: "System", postScriptName: nil, resource: nil),
        Choice(id: "monospaced", title: "System Mono", postScriptName: nil, resource: nil),
        Choice(id: "inter", title: "Inter", postScriptName: "Inter-Regular", resource: "inter/Inter[opsz,wght].ttf"),
        Choice(id: "source-serif", title: "Source Serif 4", postScriptName: "SourceSerif4Roman-Regular", resource: "sourceserif4/SourceSerif4[opsz,wght].ttf"),
        Choice(id: "jetbrains-mono", title: "JetBrains Mono", postScriptName: "JetBrainsMono-Regular", resource: "jetbrainsmono/JetBrainsMono[wght].ttf"),
    ]
    static let sizeRange = 10.0...32.0
    static let sizeStep = 0.5
    static let defaultSize = 13.0

    static func readingSize(_ value: Double) -> Double {
        guard value.isFinite else { return defaultSize }
        return min(sizeRange.upperBound, max(sizeRange.lowerBound, (value / sizeStep).rounded() * sizeStep))
    }

    static let choiceKey = "chatFontChoice", customKey = "chatCustomFontName", sizeKey = "chatTextSize"
    static let changed = Notification.Name("ProviderHubRemote.typographyChanged")
    private static var preferences: UserDefaults = .standard
    private static var registered = false

    static func start(preferences: UserDefaults) {
        self.preferences = preferences
        registerFonts()
    }

    /// The open fonts, for this process only, once; a font that is not in the
    /// app reads as System.
    static func registerFonts(in directory: URL? = Bundle.main.resourceURL?.appendingPathComponent("fonts")) {
        guard !registered, let directory, FileManager.default.fileExists(atPath: directory.path) else { return }
        registered = true
        for choice in choices {
            guard let resource = choice.resource else { continue }
            let url = directory.appendingPathComponent(resource)
            if FileManager.default.fileExists(atPath: url.path) { CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) }
        }
    }

    /// "system", a choice's ID, or "custom" for a font picked in the font panel.
    static var selection: String {
        get {
            let stored = preferences.string(forKey: choiceKey) ?? ""
            return stored == "custom" || choices.contains { $0.id == stored } ? stored : "system"
        }
        set { preferences.set(newValue, forKey: choiceKey); post() }
    }
    static var customName: String {
        get { preferences.string(forKey: customKey) ?? "" }
        set { preferences.set(newValue, forKey: customKey); post() }
    }
    /// The reading size in points, 10 to 32, 13 by default.
    static var size: CGFloat {
        get {
            let stored = preferences.object(forKey: sizeKey) as? Double ?? defaultSize
            return CGFloat(readingSize(stored))
        }
        set { preferences.set(readingSize(Double(newValue)), forKey: sizeKey); post() }
    }

    /// What the fonts are made from, so a font set made for one is not used for another.
    static var signature: String { selection + "|" + customName + "|" + String(Double(size)) }

    /// The reading font at `points` (already zoomed), in `weight`.
    static func font(_ points: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        let selection = self.selection
        if selection == "monospaced" { return .monospacedSystemFont(ofSize: points, weight: weight) }
        let name = selection == "custom" ? customName : choices.first { $0.id == selection }?.postScriptName ?? ""
        guard !name.isEmpty, let regular = NSFont(name: name, size: points) else { return Theme.font(points, weight) }
        guard weight != .regular else { return regular }
        // A variable font (the three open ones) moves along its weight axis.
        if let varied = varied(regular, weight, points) { return varied }
        // A family with a face of that weight; bold, for a heavy weight, where it has one.
        let descriptor = regular.fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: weight]])
        if let weighted = NSFont(descriptor: descriptor, size: points), weighted.familyName == regular.familyName,
           weighted.fontName != regular.fontName { return weighted }
        guard weight >= .semibold else { return regular }
        let heavy = NSFontManager.shared.convert(regular, toHaveTrait: .boldFontMask)
        return heavy.fontDescriptor.symbolicTraits.contains(.bold) ? heavy : Theme.font(points, weight)
    }

    /// The 'wght' axis's tag, and where each weight sits on it (the CSS scale).
    private static let weightAxis = 0x7767_6874
    private static func axisValue(_ weight: NSFont.Weight) -> Double {
        let scale: [(NSFont.Weight, Double)] = [(.ultraLight, 100), (.thin, 200), (.light, 300), (.regular, 400), (.medium, 500),
                                                 (.semibold, 600), (.bold, 700), (.heavy, 800), (.black, 900)]
        return scale.min { abs($0.0.rawValue - weight.rawValue) < abs($1.0.rawValue - weight.rawValue) }?.1 ?? 400
    }
    /// `font` at `weight` along its own weight axis, or nil when it has none.
    private static func varied(_ font: NSFont, _ weight: NSFont.Weight, _ points: CGFloat) -> NSFont? {
        guard let axes = CTFontCopyVariationAxes(font as CTFont) as? [[String: Any]] else { return nil }
        guard let axis = axes.first(where: { ($0[kCTFontVariationAxisIdentifierKey as String] as? NSNumber)?.intValue == weightAxis })
        else { return nil }
        let lowest = (axis[kCTFontVariationAxisMinimumValueKey as String] as? NSNumber)?.doubleValue ?? 100
        let highest = (axis[kCTFontVariationAxisMaximumValueKey as String] as? NSNumber)?.doubleValue ?? 900
        let value = min(max(axisValue(weight), lowest), highest)
        let attribute = NSFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String)
        return NSFont(descriptor: font.fontDescriptor.addingAttributes([attribute: [weightAxis: value]]), size: points)
    }

    /// The choice's name, for the settings: a custom font's own name.
    static var customTitle: String {
        guard !customName.isEmpty else { return "Custom…" }
        return "Custom: " + (NSFont(name: customName, size: 13)?.displayName ?? customName) + "…"
    }

    private static func post() {
        TranscriptFonts.reset()
        NotificationCenter.default.post(name: changed, object: nil)
    }
}

/// The font panel, aimed at the reading font alone, as the Mac's
/// ChatFontPanelController does: a pick sets Custom and the size.
final class FontPanelController: NSObject, NSFontChanging {
    static let shared = FontPanelController()
    private var selected = NSFont.systemFont(ofSize: 13)

    func show() {
        selected = Typography.font(Typography.size)
        let manager = NSFontManager.shared
        manager.target = self
        manager.action = #selector(changeFont(_:))
        manager.setSelectedFont(selected, isMultiple: false)
        manager.orderFrontFontPanel(nil)
    }

    @objc func changeFont(_ sender: NSFontManager?) {
        let manager = sender ?? .shared
        selected = manager.convert(selected)
        Typography.customName = selected.fontName
        Typography.size = min(max(selected.pointSize, 10), 32)
        Typography.selection = "custom"
    }

    func validModesForFontPanel(_ fontPanel: NSFontPanel) -> NSFontPanel.ModeMask { [.collection, .face, .size] }
}
