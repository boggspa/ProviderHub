import AppKit
import CoreText
import XCTest
@testable import ProviderHubRemoteMac

/// Settings ▸ Appearance as the Mac has it: the theme pinned Light or Dark,
/// the reading font and its size, and Custom Colours, each kept under the
/// Mac's own key and in the Mac's own form.
final class AppearanceTests: RemoteTestCase {
    private var preferences: UserDefaults!

    override func setUp() {
        super.setUp()
        preferences = defaults()
        _ = NSApplication.shared
        // The open fonts from the repository, as build.sh copies them into the app.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        Typography.registerFonts(in: root.appendingPathComponent("Source/fonts"))
        Appearance.start(preferences: preferences)
        Typography.start(preferences: preferences)
        Hues.start(preferences: preferences)
        TranscriptFonts.reset()
    }

    override func tearDown() {
        // Back to what every other test draws with.
        let clean = defaults()
        Appearance.start(preferences: clean)
        Typography.start(preferences: clean)
        Hues.start(preferences: clean)
        TranscriptFonts.reset()
        super.tearDown()
    }

    private func same(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let x = a.usingColorSpace(.sRGB), let y = b.usingColorSpace(.sRGB) else { return false }
        return abs(x.redComponent - y.redComponent) < 0.002 && abs(x.greenComponent - y.greenComponent) < 0.002
            && abs(x.blueComponent - y.blueComponent) < 0.002 && abs(x.alphaComponent - y.alphaComponent) < 0.002
    }

    /// A dynamic colour as one appearance draws it.
    private func resolved(_ color: NSColor, dark: Bool) -> NSColor {
        var out = color
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            out = color.usingColorSpace(.sRGB) ?? color
        }
        return out
    }

    // MARK: Custom Colours

    func testCustomColoursKeepTheMacsMathsAndKeys() {
        XCTAssertEqual(ChatHue(stored: "205,0.70"), ChatHue(hue: 205, intensity: 0.7))
        XCTAssertEqual(ChatHue(hue: -10, intensity: 1.5).stored, "350,1.00", "round the wheel, and no further than vivid")
        XCTAssertNil(ChatHue(stored: ""), "the reset's empty string is Default")
        XCTAssertNil(ChatHue(stored: "red"))
        for preset in ChatHue.presets { XCTAssertEqual(ChatHue(stored: preset.hue.stored), preset.hue, preset.name) }
        XCTAssertEqual(ChatHueSurface.allCases.map(\.defaultsKey), ["chatHueTranscript", "chatHueText", "chatHueComposer", "chatHueBubble"])
        // Ocean on Dark's transcript: brightness 0.11, saturation 0.60 × 0.7, by the Mac's hand-made HSB.
        let ocean = ChatHueSurface.transcript.color(ChatHue(hue: 205, intensity: 0.7), dark: true)
        XCTAssertEqual(Double(ocean.redComponent), 0.0638, accuracy: 0.0005)
        XCTAssertEqual(Double(ocean.greenComponent), 0.09075, accuracy: 0.0005)
        XCTAssertEqual(Double(ocean.blueComponent), 0.11, accuracy: 0.0005)
        XCTAssertEqual(ChatContrast.ratio(.white, .black), 21, accuracy: 0.01)
        // Every swatch reads on every surface, in Light and Dark, with glass or
        // without, with a tenth to spare, as the Mac's test_chat_hues holds it.
        for glass in [true, false] {
            for preset in ChatHue.presets {
                for surface in ChatHueSurface.allCases {
                    var hues = ChatHues()
                    hues[surface] = preset.hue
                    XCTAssertTrue(hues.contrastIssues { Theme.hueBase(dark: $0, glass: glass) }.isEmpty, "\(preset.name) on \(surface)")
                    for dark in [false, true] {
                        let colours = hues.resolved(dark: dark, base: Theme.hueBase(dark: dark, glass: glass))
                        let worst = min(ChatContrast.ratio(colours.text, colours.transcript), ChatContrast.ratio(colours.text, colours.bubble))
                        XCTAssertGreaterThanOrEqual(worst, ChatContrast.minimum * 1.1, "\(preset.name) on \(surface), dark \(dark), glass \(glass)")
                    }
                }
            }
        }
        // A pair that does not read is flagged, never fixed.
        let low = ChatHues(text: ChatHue(hue: 240, intensity: 1), bubble: ChatHue(hue: 240, intensity: 1))
        let issues = low.contrastIssues { Theme.hueBase(dark: $0, glass: false) }
        XCTAssertTrue(issues.contains { $0.pair == "Text in your bubble" && $0.dark }, "\(issues.map(\.message))")
        XCTAssertEqual(low.text, ChatHue(hue: 240, intensity: 1))
    }

    func testAChosenColourPaintsTheReadingSurfacesAndNotTheChrome() {
        let changed = expectation(forNotification: Hues.changed, object: nil)
        Hues.set(ChatHue(hue: 205, intensity: 0.7), for: .transcript)
        wait(for: [changed], timeout: 1)
        XCTAssertEqual(preferences.string(forKey: "chatHueTranscript"), "205,0.70", "the Mac's key, in the Mac's form")
        Hues.set(ChatHue(hue: 12, intensity: 0.6), for: .text)
        Hues.set(ChatHue(hue: 135, intensity: 0.45), for: .bubble)
        Hues.set(ChatHue(hue: 215, intensity: 0.3), for: .composer)
        for dark in [false, true] {
            XCTAssertTrue(same(resolved(Theme.paper, dark: dark), ChatHueSurface.transcript.color(ChatHue(hue: 205, intensity: 0.7), dark: dark)))
            XCTAssertTrue(same(resolved(Theme.prose, dark: dark), ChatHueSurface.text.color(ChatHue(hue: 12, intensity: 0.6), dark: dark)))
            XCTAssertTrue(same(resolved(Theme.bubble, dark: dark), ChatHueSurface.bubble.color(ChatHue(hue: 135, intensity: 0.45), dark: dark)))
            XCTAssertTrue(same(resolved(Theme.composerSurface, dark: dark),
                               ChatHueSurface.composer.color(ChatHue(hue: 215, intensity: 0.3), dark: dark)))
        }
        XCTAssertTrue(same(resolved(Theme.ink, dark: true), NSColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1)),
                      "tool rows and the window's chrome keep the ink")
        XCTAssertTrue(same(resolved(Theme.composerFill, dark: true), NSColor(srgbRed: 37 / 255, green: 38 / 255, blue: 41 / 255, alpha: 1)))
        // Chips and cards composite on the chosen paper, so they sit right on it.
        let paper = ChatHueSurface.transcript.color(ChatHue(hue: 205, intensity: 0.7), dark: true)
        XCTAssertTrue(same(resolved(Theme.raised, dark: true), ChatContrast.composite(NSColor.white.withAlphaComponent(0.045), over: paper)))
        // Default again: the key goes, as the Mac's reset removes it.
        Hues.set(nil, for: .transcript)
        XCTAssertNil(preferences.string(forKey: "chatHueTranscript"))
        Hues.resetAll()
        XCTAssertTrue(Hues.current.isDefault)
        XCTAssertNil(preferences.string(forKey: "chatHueText"))
        XCTAssertEqual(ChatHues(defaults: preferences), ChatHues())
    }

    func testTheColoursWindowEditsOneSurfaceAndFlagsLowContrast() {
        let window = ColoursWindowController.make()
        defer { window.window?.close() }
        XCTAssertEqual(window.cardsShown, ["Background: Default", "Text: Default", "Composer: Default", "Bubble: Default"])
        XCTAssertTrue(window.contrastShown.isEmpty)
        window.choose(.bubble)
        Hues.set(ChatHue.presets[1].hue, for: .bubble)
        XCTAssertEqual(window.cardsShown.last, "Bubble: Custom")
        XCTAssertEqual(window.contrastShown, ["Text contrast holds in Light and Dark."])
        Hues.set(ChatHue(hue: 240, intensity: 1), for: .text)
        Hues.set(ChatHue(hue: 240, intensity: 1), for: .bubble)
        XCTAssertTrue(window.contrastShown.contains { $0.contains("Text in your bubble is") && $0.contains("in Dark. Aim for 4.5:1.") },
                      "\(window.contrastShown)")
        Hues.resetAll()
        XCTAssertEqual(window.cardsShown.filter { $0.hasSuffix("Custom") }, [])
    }

    // MARK: Typography

    func testTheReadingFontAndSizeAreTheMacsTypography() throws {
        XCTAssertEqual(Typography.selection, "system")
        XCTAssertEqual(Typography.size, 13)
        XCTAssertEqual(TranscriptFonts.at(1).body.pointSize, 13)
        let changed = expectation(forNotification: Typography.changed, object: nil)
        Typography.size = 15
        wait(for: [changed], timeout: 1)
        XCTAssertEqual(preferences.double(forKey: "chatTextSize"), 15, "the Mac's key")
        let large = TranscriptFonts.at(1.15)
        XCTAssertEqual(large.reading, 17.5, "Large at 115%, on the half-point grid")
        XCTAssertEqual(large.body.pointSize, 17.5)
        XCTAssertEqual(large.size, 15, "tool rows and labels keep the zoom's own size")
        Typography.size = 50
        XCTAssertEqual(Typography.size, 32, "kept to the Mac's range")
        Typography.size = 13

        Typography.selection = "monospaced"
        XCTAssertTrue(TranscriptFonts.at(1).body.isFixedPitch)
        // The open fonts ship in the app; bold moves along a variable font's weight axis.
        Typography.selection = "inter"
        XCTAssertEqual(preferences.string(forKey: "chatFontChoice"), "inter")
        XCTAssertEqual(Typography.font(13).familyName, "Inter")
        let bold = Typography.font(13, .bold)
        XCTAssertEqual(bold.familyName, "Inter")
        let variation = CTFontCopyVariation(bold as CTFont) as? [NSNumber: NSNumber]
        XCTAssertEqual(variation?[NSNumber(value: 0x7767_6874)]?.doubleValue, 700)
        XCTAssertEqual(TranscriptFonts.at(1).body.familyName, "Inter", "a new choice makes the transcript's fonts afresh")
        Typography.selection = "source-serif"
        XCTAssertEqual(Typography.font(13).familyName, "Source Serif 4")

        // A font from the font panel is Custom, by its PostScript name.
        Typography.customName = "Georgia"
        Typography.selection = "custom"
        XCTAssertEqual(Typography.font(13).familyName, "Georgia")
        XCTAssertTrue(Typography.font(13, .bold).fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertEqual(Typography.customTitle, "Custom: Georgia…")
        // A choice this app does not know reads as System.
        preferences.set("comic-sans", forKey: "chatFontChoice")
        XCTAssertEqual(Typography.selection, "system")
        XCTAssertEqual(Typography.font(13).familyName, NSFont.systemFont(ofSize: 13).familyName)
    }

    // MARK: Theme and Settings

    func testTheThemeFollowsMacOSOrIsPinnedLightOrDark() throws {
        XCTAssertEqual(Appearance.mode, .system)
        XCTAssertNil(NSApp.appearance)
        Appearance.mode = .dark
        XCTAssertEqual(preferences.string(forKey: "hubAppearance"), "dark", "the Mac's key and values")
        XCTAssertEqual(NSApp.appearance?.name, .darkAqua)
        Appearance.mode = .light
        XCTAssertEqual(NSApp.appearance?.name, .aqua)
        Appearance.mode = .system
        XCTAssertNil(NSApp.appearance)

        // View ▸ Appearance ticks the one in force and pins another.
        let (model, _) = make("chat")
        let controller = MainWindowController(model: model, preferences: defaults(), fixed: true)
        defer { controller.window?.close() }
        Appearance.mode = .dark
        let items: [NSMenuItem] = Appearance.Mode.allCases.indices.map { index in
            let item = NSMenuItem(title: "", action: #selector(MainWindowController.chooseAppearance(_:)), keyEquivalent: "")
            item.tag = index
            return item
        }
        items.forEach { _ = controller.validateMenuItem($0) }
        XCTAssertEqual(items.map(\.state), [.off, .off, .on])
        controller.chooseAppearance(items[1])
        XCTAssertEqual(Appearance.mode, .light)
        Appearance.mode = .system
    }

    func testSettingsShowEachPreferenceAndFollowAChange() {
        let settings = SettingsWindowController.make()
        defer { settings.window?.close() }
        XCTAssertEqual(settings.shown.theme, "System")
        XCTAssertEqual(settings.shown.font, "System")
        XCTAssertEqual(settings.shown.size, "13 pt")
        Appearance.mode = .dark
        Typography.selection = "jetbrains-mono"
        Typography.size = 15
        XCTAssertEqual(settings.shown.theme, "Dark")
        XCTAssertEqual(settings.shown.font, "JetBrains Mono")
        XCTAssertEqual(settings.shown.size, "15 pt")
        Typography.size = 14.4
        XCTAssertEqual(Typography.size, 14.5)
        XCTAssertEqual(preferences.double(forKey: "chatTextSize"), 14.5)
        XCTAssertEqual(Typography.readingSize(1), 10)
        XCTAssertEqual(Typography.readingSize(.nan), 13)
        XCTAssertEqual(Typography.readingSize(99), 32)
        Appearance.mode = .system
    }
}
