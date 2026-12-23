"""Verify the New Thread sky: astronomy math, scene palettes/arcs against
TaskWraith's computeSkyScene reference values, moon path, starfield, wiring."""
from pathlib import Path
import json
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest


SOURCE = Path(__file__).parent


CASES = r'''
import AppKit
import SwiftUI

@main struct SkyCases {
    @MainActor static func main() {
        func check(_ condition: Bool, _ message: String) {
            if !condition { fatalError(message) }
        }
        func approx(_ a: Double, _ b: Double, _ tol: Double, _ message: String) {
            if abs(a - b) > tol { fatalError("\(message): \(a) vs \(b)") }
        }
        func rgb(_ c: ChatSkyRGB, _ r: Int, _ g: Int, _ b: Int, _ message: String) {
            check(Int(c.r.rounded()) == r && Int(c.g.rounded()) == g && Int(c.b.rounded()) == b,
                  "\(message): rgb(\(c.r),\(c.g),\(c.b)) expected rgb(\(r),\(g),\(b))")
        }

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        func at(_ ms: Double) -> Date { Date(timeIntervalSince1970: ms / 1000) }

        // --- Solar position (NOAA), reference values from TaskWraith's skyAstronomy.ts ---
        let summer = ChatSkyAstronomy.solarPosition(atMs: Date.UTC(2026, 6, 21, 12), latitudeDeg: 51.48, longitudeDeg: -0.13)
        approx(summer.elevationDeg, 61.963, 0.001, "London summer solstice noon elevation")
        approx(summer.azimuthDeg, 178.856, 0.01, "London summer solstice noon azimuth")
        let winter = ChatSkyAstronomy.solarPosition(atMs: Date.UTC(2026, 12, 21, 12), latitudeDeg: 51.48, longitudeDeg: -0.13)
        approx(winter.elevationDeg, 15.141, 0.001, "London winter solstice noon elevation")
        let equinoxNoon = ChatSkyAstronomy.solarPosition(atMs: Date.UTC(2000, 3, 20, 12), latitudeDeg: 0, longitudeDeg: 0)
        approx(equinoxNoon.elevationDeg, 88.158, 0.001, "Equinox noon at the equator should be near zenith")
        let equinoxMidnight = ChatSkyAstronomy.solarPosition(atMs: Date.UTC(2000, 3, 20, 0), latitudeDeg: 0, longitudeDeg: 0)
        approx(equinoxMidnight.elevationDeg, -88.118, 0.001, "Equinox midnight at the equator should be near nadir")

        // --- Lunar phase (Meeus elongation), reference values from TaskWraith ---
        let newMoon = ChatSkyAstronomy.moonPhase(atMs: Date.UTC(2000, 1, 6, 18, 14))
        approx(newMoon.phase, 0.0, 0.001, "2000-01-06 18:14 UTC was a new moon")
        check(newMoon.illumination < 0.001, "New moon illumination should be ~0")
        let fullMoon = ChatSkyAstronomy.moonPhase(atMs: Date.UTC(2000, 1, 21, 4, 40))
        approx(fullMoon.phase, 0.5, 0.001, "2000-01-21 04:40 UTC was a full moon")
        check(fullMoon.illumination > 0.999, "Full moon illumination should be ~1")

        // --- Synthetic elevation (coordinate-free fallback) ---
        check(ChatSkyAstronomy.syntheticElevation(hour: 12) > 50, "Local noon should be high sun")
        check(ChatSkyAstronomy.syntheticElevation(hour: 0) <= -28, "Local midnight should be clamped night")
        approx(ChatSkyAstronomy.syntheticElevation(hour: 6.5), 0, 0.001, "06:30 should be sunrise")

        // --- Scene at fixed instants, reference values from TaskWraith's computeSkyScene(null, ms) run under TZ=UTC ---
        // 2026-06-21 12:00 UTC: full day.
        let day = ChatSkyScene.compute(at: at(1782043200000), calendar: utc)
        check(day.phase == .day && day.edge == nil && day.isSunUp, "Noon scene should be day")
        approx(day.elevationDeg, 54.5295, 0.001, "Noon synthetic elevation")
        rgb(day.top, 36, 104, 206, "Noon top")
        rgb(day.horizon, 202, 231, 253, "Noon horizon")
        approx(day.sunX, 42.037, 0.01, "Noon sunX")
        approx(day.sunY, 14.633, 0.01, "Noon sunY")
        approx(day.sunOpacity, 1, 0.001, "Noon sunOpacity")
        approx(day.sunScale, 1, 0.001, "Noon sunScale")
        check(!day.moonVisible && day.starOpacity == 0, "Day scene hides moon and stars")
        approx(day.cloudOpacity, 0.44, 0.001, "No-weather cloud opacity")
        rgb(day.cloudLit, 255, 255, 255, "Day cloud tint")

        // 2026-12-21 00:30 UTC: deep night.
        let night = ChatSkyScene.compute(at: at(1797813000000), calendar: utc)
        check(night.phase == .night && !night.isSunUp && night.moonVisible, "Midnight scene should be night with moon")
        approx(night.elevationDeg, -28, 0.001, "Midnight synthetic elevation clamps at -28")
        rgb(night.top, 2, 6, 20, "Night top")
        rgb(night.horizon, 17, 34, 66, "Night horizon")
        check(night.sunOpacity == 0, "Night sun hidden")
        approx(night.sunScale, 1.22, 0.001, "Low sun magnified")
        approx(night.moonX, 44, 0.01, "Night moonX")
        approx(night.moonY, 23.454, 0.01, "Night moonY")
        approx(night.moonPhase, 0.38197, 0.0001, "Night moon phase")
        approx(night.moonIllumination, 0.8687, 0.001, "Night moon illumination")
        approx(night.moonBright, 0.7886, 0.001, "Night moon brightness")
        approx(night.starOpacity, 0.82, 0.001, "Night star opacity")
        approx(night.cloudOpacity, 0.3608, 0.001, "Night cloud opacity")
        rgb(night.cloudLit, 108, 124, 163, "Night cloud tint is moonlit silver")

        // 2026-06-21 18:30 UTC: dusk, sun at the horizon, warm glow.
        let dusk = ChatSkyScene.compute(at: at(1782066600000), calendar: utc)
        check(dusk.phase == .sunrise && dusk.edge == .dusk && dusk.isSunUp, "18:30 should be a dusk sunrise-phase")
        approx(dusk.elevationDeg, 0, 0.001, "18:30 synthetic elevation")
        approx(dusk.sunX, 83.444, 0.01, "Dusk sunX")
        approx(dusk.sunY, 88, 0.01, "Dusk sunY at the horizon")
        approx(dusk.sunOpacity, 0.6667, 0.001, "Dusk sunOpacity")
        rgb(dusk.sunCore, 255, 240, 215, "Dusk sun core")
        rgb(dusk.sunEdge, 255, 120, 50, "Dusk sun edge")
        approx(dusk.glowX, 83.44, 0.01, "Dusk glow tracks the sun")
        approx(dusk.glowOpacity, 0.774, 0.001, "Dusk glow opacity")
        rgb(dusk.glowColor, 255, 148, 72, "Dusk glow colour")
        rgb(dusk.top, 35, 73, 131, "Dusk top")
        rgb(dusk.mid, 187, 143, 143, "Dusk mid")
        rgb(dusk.horizon, 255, 177, 107, "Dusk horizon")
        rgb(dusk.cloudLit, 255, 190, 140, "Dusk cloud lit")
        rgb(dusk.cloudShade, 178, 120, 152, "Dusk cloud shade")
        check(dusk.starOpacity == 0 && !dusk.moonVisible, "Dusk still hides stars and moon")

        // 2026-06-21 06:30 UTC: dawn — cooler/pinker nudge than dusk.
        let dawn = ChatSkyScene.compute(at: at(1782023400000), calendar: utc)
        check(dawn.edge == .dawn, "06:30 should be a dawn")
        approx(dawn.glowX, 7, 0.01, "Dawn glow at the rise side")
        rgb(dawn.horizon, 255, 177, 125, "Dawn horizon is pinker than dusk")
        rgb(dawn.mid, 187, 144, 149, "Dawn mid nudged")

        // Match the rendered sun across both horizon crossings, to the minute.
        for (hour, minute, light) in [(6, 26, false), (6, 27, true), (18, 33, true), (18, 34, false)] {
            let scene = ChatSkyScene.compute(at: at(Date.UTC(2026, 6, 21, hour, minute)), calendar: utc)
            check(scene.isSunUp == light, "Unexpected horizon crossing")
            check(HubTheme.Appearance.Mode.dynamic.appearanceName(sunIsUp: scene.isSunUp) == (light ? .aqua : .darkAqua),
                  "Dynamic theme must follow the visible sun")
        }
        check(HubTheme.Appearance.Mode.dynamic.appearanceName(sunIsUp: nil) == nil, "Sky off follows macOS")
        check(HubTheme.Appearance.Mode.dark.appearanceName(sunIsUp: true) == .darkAqua, "Manual dark survives daylight")
        check(HubTheme.Appearance.Mode.light.appearanceName(sunIsUp: false) == .aqua, "Manual light survives night")
        check(HubTheme.Appearance.Mode.system.appearanceName(sunIsUp: true) == nil, "System follows macOS")

        // --- Dynamic's hour: thirty minutes either side of the turn ---
        func clock(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
            at(Date.UTC(2026, 6, 21, hour, minute) + Double(second) * 1000)
        }
        func reading(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Double? {
            HubDaylight.reading(at: clock(hour, minute, second), calendar: utc)
        }
        for (hour, minute) in [(0, 0), (5, 57), (6, 57), (12, 0), (18, 4), (19, 4), (23, 59)] {
            check(reading(hour, minute) == nil, "\(hour):\(minute) is outside the hour")
        }
        approx(reading(6, 27)!, 0.5, 1e-9, "Dawn's middle is the turn")
        approx(reading(18, 34)!, 0.5, 1e-9, "Dusk's middle is the turn")
        check(reading(5, 58)! < 0.01 && reading(6, 56)! > 0.99, "Dawn runs from night to day")
        check(reading(18, 5)! > 0.99 && reading(19, 3)! < 0.01, "Dusk runs from day to night")
        var steepest = 0.0
        for second in stride(from: 15, to: 3600, by: 15) {
            let dawn = HubDaylight.reading(at: clock(5, 57, second), calendar: utc)!
            let before = second == 15 ? 0 : HubDaylight.reading(at: clock(5, 57, second - 15), calendar: utc)!
            check(dawn > before, "Dawn only brightens")
            steepest = max(steepest, dawn - before)
            // The text changes at the same moment as the middle of the fade.
            check((dawn >= 0.5) == ChatSkyScene.compute(at: clock(5, 57, second), calendar: utc).isSunUp, "The turn is halfway")
        }
        check(steepest * 255 < 1.7, "A step moves a surface by under two of 255 levels")

        // --- Every surface reads through the whole hour ---
        let day2 = NSAppearance(named: .aqua)!, night2 = NSAppearance(named: .darkAqua)!
        func shown(_ color: NSColor, _ dark: Bool) -> NSColor {
            var own = color
            (dark ? night2 : day2).performAsCurrentDrawingAppearance { own = color.usingColorSpace(.sRGB)! }
            return own
        }
        func over(_ top: NSColor, _ bottom: NSColor) -> NSColor {
            HubDaylight.mix(bottom, top.withAlphaComponent(1), Double(top.alphaComponent))
        }
        let papers: [(String, HubSurface)] = [
            ("paper", HubTheme.Glass.paper), ("composer", HubTheme.Semantic.composer),
            ("window", HubSurface(light: .windowBackgroundColor, dark: .windowBackgroundColor))]
        let secondary = HubTheme.Semantic.firming(HubTheme.Semantic.stillInk.withAlphaComponent(0.6))
        // What each mark looks like the rest of the day, by day and by night.
        _ = HubDaylight.shared.set(nil)
        var marks: [(String, Color)] = [
            ("green", .green), ("red", .red), ("orange", .orange), ("blue", .blue),
            ("the accent", HubTheme.Semantic.accentOnSurface), ("context", HubTheme.Semantic.contextWarn),
            ("Manual", HubTheme.Semantic.approvalManual), ("YOLO", HubTheme.Semantic.approvalYolo)]
        // Every provider's accent, and the orange and red a meter fills into.
        let providers: [(String, Int)] = [("a filling meter", 0xF59E0B), ("a full meter", 0xDC2626), PROVIDER_ACCENTS]
        for (name, hex) in providers {
            marks.append((name, HubTheme.Semantic.mark(Color(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255))))
        }
        var usual: [(name: String, colour: NSColor, day: HubTone, night: HubTone)] = []
        for (name, mark) in marks {
            let colour = NSColor(mark)
            usual.append((name, colour, HubTone(shown(colour, false)), HubTone(shown(colour, true))))
        }
        for step in 0...240 {
            let t = Double(step) / 240, daylight = t * t * (3 - 2 * t), dark = daylight < 0.5
            _ = HubDaylight.shared.set(daylight)
            for (name, surface) in papers {
                let paper = HubDaylight.surface(light: surface.light, dark: surface.dark, daylight: daylight)
                let ink = HubDaylight.contrast(shown(HubTheme.Semantic.nsInk, dark), paper)
                let quiet = HubDaylight.contrast(over(shown(secondary, dark), paper), paper)
                check(ink >= 4.5, "Text on \(name) falls to \(ink) at \(daylight)")
                check(quiet >= 3.8, "Quiet text on \(name) falls to \(quiet) at \(daylight)")
                check(quiet < ink, "Quiet text stays quieter on \(name)")
            }
            let paper = HubDaylight.surface(light: HubTheme.Glass.lightPaper, dark: HubTheme.Glass.darkPaper, daylight: daylight)
            // A mark never sinks into the grey, and never turns black, white
            // or pastel to stay off it: it keeps its hue and most of its colour.
            for (name, colour, day, night) in usual {
                let seen = shown(colour, dark), tone = HubTone(seen), before = dark ? night : day
                let ratio = HubDaylight.contrast(seen, paper)
                // A grey one has only contrast to be seen by.
                let least = before.colourfulness < 0.01 ? 2.95 : before.colourfulness < 0.05 ? 2.2 : 1.33
                check(ratio >= least, "\(name) falls to \(ratio) at \(daylight)")
                guard before.colourfulness > 0.05 else { continue }
                check(tone.colourfulness >= 0.6 * before.colourfulness, "\(name) keeps \(tone.colourfulness / before.colourfulness) of its colour at \(daylight)")
                let turned = abs(atan2(tone.b, tone.a) - atan2(before.b, before.a)) * 180 / .pi
                check(min(turned, 360 - turned) < 2, "\(name) turns by \(turned) degrees at \(daylight)")
            }
        }
        // Text the user coloured is read, so it asks for more and gets it.
        for (daylight, dark) in [(0.4999, true), (0.5, false), (0.3, true), (0.7, false)] {
            let paper = HubDaylight.surface(light: HubTheme.Glass.lightPaper, dark: HubTheme.Glass.darkPaper, daylight: daylight)
            let text = HubDaylight.tint(dark ? .systemTeal : .systemIndigo, dark: dark, level: HubDaylight.level(for: daylight), standing: 3.5)
            check(HubDaylight.contrast(text, paper) >= 3.45, "Coloured text falls to \(HubDaylight.contrast(text, paper)) at \(daylight)")
        }
        // Outside the hour nothing is different from the tokens themselves.
        _ = HubDaylight.shared.set(nil)
        check(HubDaylight.shared.level == 0 && !HubDaylight.shared.firming, "The hour ends")
        for dark in [false, true] {
            check(shown(HubTheme.Semantic.nsInk, dark) == shown(HubTheme.Semantic.stillInk, dark), "Text returns to its own ink")
            check(shown(NSColor(HubTheme.Glass.transcript), dark) == shown(dark ? HubTheme.Glass.darkPaper : HubTheme.Glass.lightPaper, dark), "Paper returns")
            let own = shown(dark ? HubTheme.Glass.darkPaper : HubTheme.Glass.lightPaper, dark)
            let ends = HubDaylight.surface(light: HubTheme.Glass.lightPaper, dark: HubTheme.Glass.darkPaper, daylight: dark ? 0 : 1)
            check(HubDaylight.contrast(own, ends) < 1.001, "The fade starts and ends on the tokens")
        }

        // --- Moon lit path ---
        check(ChatSkyMoon.litPath(phase: 0) == nil, "New moon has no lit path")
        let full = ChatSkyMoon.litPath(phase: 0.5)
        check(full != nil && abs(full!.boundingRect.minX - 4) < 0.01 && abs(full!.boundingRect.maxX - 92) < 0.01,
              "Full moon lit path is the whole disc")
        let firstQuarter = ChatSkyMoon.litPath(phase: 0.25)
        check(firstQuarter != nil && abs(firstQuarter!.boundingRect.minX - 48) < 0.01,
              "First quarter lights the right half (northern view)")
        let lastQuarter = ChatSkyMoon.litPath(phase: 0.75)
        check(lastQuarter != nil && abs(lastQuarter!.boundingRect.maxX - 48) < 0.01,
              "Last quarter lights the left half")
        let crescent = ChatSkyMoon.litPath(phase: 0.1)
        check(crescent != nil && crescent!.boundingRect.minX > 40, "Waxing crescent is a thin right sliver")

        // --- Starfield PRNG and dust, bit-for-bit with TaskWraith's mulberry32(0x5eb0) ---
        let rand = ChatSkyStarfield.mulberry32(0x5eb0)
        approx(rand(), 0.7770599373616278, 1e-12, "mulberry32 first value")
        approx(rand(), 0.27521697245538235, 1e-12, "mulberry32 second value")
        approx(rand(), 0.9216373555827886, 1e-12, "mulberry32 third value")
        let stars = ChatSkyStarfield.make()
        check(stars.count == 64, "Dust field has 64 stars")
        check(stars == ChatSkyStarfield.make(), "Starfield is deterministic")
        for star in stars {
            check(star.x >= 1 && star.x <= 99 && star.y >= 2 && star.y <= 92, "Star in bounds")
            check([1.5, 2.5, 3.5].contains(star.size), "Star size from the CSS buckets")
            check(star.durationSec >= 5 && star.durationSec <= 9.5, "Twinkle duration in range")
        }
        // Each star rolls size first, then x — so star 0's x uses the second value.
        approx(stars[0].x, 1 + 0.27521697245538235 * 98, 1e-9, "First star x from the seeded roll")
        check(stars[0].size == 2.5, "First star size bucket from the first roll")

        // --- Sky effects preference: carries Seasonal touches over once ---
        let suite = "chat-sky-tests-\(ProcessInfo.processInfo.processIdentifier)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: ChatSeasonal.enabledKey)
        ChatSkySettings.migrateDefaults(defaults)
        check(defaults.bool(forKey: ChatSkySettings.enabledKey), "Sky inherits Seasonal touches on first launch")
        defaults.set(false, forKey: ChatSkySettings.enabledKey)
        ChatSkySettings.migrateDefaults(defaults)
        check(!defaults.bool(forKey: ChatSkySettings.enabledKey), "Migration never overrides a saved Sky choice")
        defaults.removePersistentDomain(forName: suite)
        let fresh = UserDefaults(suiteName: suite + "-fresh")!
        ChatSkySettings.migrateDefaults(fresh)
        check(fresh.object(forKey: ChatSkySettings.enabledKey) as? Bool == false, "Fresh installs start with the sky off")
        fresh.removePersistentDomain(forName: suite + "-fresh")
        check(ChatSkySettings.enabledKey == "chatSkyEffects", "Unexpected sky key")
        check(ChatSkySettings.settingsSubtitle(enabled: true) != ChatSkySettings.settingsSubtitle(enabled: false), "Subtitle reflects the toggle")

        // --- Painter: the fade mask eases monotonically to clear ---
        let mask = ChatSkyPainter.fadeMask.stops
        check(mask.first!.location == 0 && mask.last!.location == 1, "Mask spans the band")
        print("Sky astronomy, scene and starfield checks passed")
    }
}

extension Date {
    /// UTC epoch ms for the given UTC calendar components, for fixed instants.
    static func UTC(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Double {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let d = cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        return d.timeIntervalSince1970 * 1000
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Native sky tests need macOS")
class ChatSkyNativeTests(unittest.TestCase):
    def test_astronomy_scene_and_starfield_match_taskwraith(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            # Every provider the hub can colour, so a new one is checked too.
            accents = json.loads((SOURCE / "provider_branding.json").read_text(encoding="utf-8"))["accents"]
            self.assertIn("claude", accents)
            (root / "Cases.swift").write_text(CASES.replace(
                "PROVIDER_ACCENTS", ", ".join(f'("{name}", 0x{value[1:]})' for name, value in sorted(accents.items()))))
            binary = root / "sky-tests"
            compiled = subprocess.run([
                "xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0",
                "-module-cache-path", str(root / "cache"),
                str(SOURCE / "HubTheme.swift"),
                str(SOURCE / "ChatTranscriptLayout.swift"), str(SOURCE / "ChatToolGlyph.swift"),
                str(SOURCE / "ChatSharedActivity.swift"),
                str(SOURCE / "ChatSeasonal.swift"),
                str(SOURCE / "ChatSky.swift"),
                str(root / "Cases.swift"),
                "-framework", "AppKit", "-framework", "SwiftUI",
                "-o", str(binary),
            ], capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(ran.returncode, 0, ran.stderr)
            self.assertIn("Sky astronomy, scene and starfield checks passed", ran.stdout)


class ChatSkyWiringTests(unittest.TestCase):
    def test_chat_window_mounts_one_sky_for_welcome_and_conversations(self):
        window = (SOURCE / "ChatWindow.swift").read_text()
        pane = window.split("struct ChatPane: View", 1)[1].split("private var composerColumnWidth", 1)[0]
        self.assertRegex(pane, r"\.background \{\s*ChatSkyBackdrop\(\)\s*\.opacity\(model.isNewThread \? 1 : 0\.24\)")
        # The sky sits behind the seasonal particles in the pane background.
        self.assertLess(pane.index("ChatSkyBackdrop()"), pane.index("ChatSeasonalBackdrop()"))

    def test_only_the_clocks_own_turn_sweeps(self):
        sky = (SOURCE / "ChatSky.swift").read_text()
        apply = sky.split("@MainActor static func apply(", 1)[1].split("@MainActor private static func repaint", 1)[0]
        self.assertIn("ticking ? HubDaylightSweep.capture() : []", apply)
        self.assertEqual(sky.count("apply(ticking: true)"), 1)
        for name in ("MistralBridge.swift", "ChatSettings.swift"):
            self.assertNotIn("ticking", (SOURCE / name).read_text())
        sweep = sky.split("final class HubDaylightSweep", 1)[1].split("ChatSkyEnabledKey", 1)[0]
        self.assertIn("accessibilityDisplayShouldReduceMotion", sweep)
        self.assertIn("hitTest(_ point: NSPoint) -> NSView? { nil }", sweep)

    def test_every_window_part_stands_on_the_fading_backdrop(self):
        for name in ("ChatWindow.swift", "ChatLanesPart.swift", "HubWindow.swift", "ChatTasksBoard.swift"):
            text = (SOURCE / name).read_text()
            self.assertEqual(text.count(".hubWindowBackdrop(windowStyle)"), 1, name)
            self.assertNotIn("windowBackgroundColor", text, name)

    def test_sky_backdrop_has_its_own_toggle_and_pauses(self):
        sky = (SOURCE / "ChatSky.swift").read_text()
        backdrop = sky.split("struct ChatSkyBackdrop: View", 1)[1].split("enum ChatSkyPainter", 1)[0]
        self.assertIn("@Environment(\\.chatSkyEnabled)", backdrop)
        self.assertIn("if skyEnabled", backdrop)
        self.assertNotIn("chatSeasonal", backdrop)
        self.assertIn("TimelineView(.animation", backdrop)
        self.assertIn("minimumInterval: 1.0 / 24.0, paused: !animationsActive", backdrop)
        self.assertIn("TimelineView(.everyMinute)", backdrop)
        self.assertIn("sky(at: frame.date, elapsed: 0)", backdrop)
        self.assertIn("@Environment(\\.chatAnimationsActive)", backdrop)
        self.assertIn("if reduceMotion && animationsActive", backdrop)
        self.assertIn(".allowsHitTesting(false)", backdrop)
        self.assertIn(".accessibilityHidden(true)", backdrop)

    def test_sky_toggle_is_injected_migrated_and_in_appearance_settings(self):
        seasonal = (SOURCE / "ChatSeasonal.swift").read_text()
        environment = seasonal.split("struct ChatSeasonalEnvironment: ViewModifier", 1)[1].split("extension View", 1)[0]
        self.assertIn("@AppStorage(ChatSkySettings.enabledKey)", environment)
        self.assertIn(".environment(\\.chatSkyEnabled, skyEnabled)", environment)
        launch = (SOURCE / "MistralBridge.swift").read_text().split("func applicationDidFinishLaunching", 1)[1][:600]
        self.assertIn("ChatSkySettings.migrateDefaults()", launch)
        settings = (SOURCE / "ChatSettings.swift").read_text()
        appearance = settings.split("struct ChatAppearanceSettingsView: View", 1)[1]
        self.assertIn("@AppStorage(ChatSkySettings.enabledKey) private var skyEffects", appearance)
        self.assertIn('Toggle("Sky effects", isOn: $skyEffects)', appearance)
        # The Sky row follows the closed `if seasonalTouches` block (same
        # indent as the Seasonal row), so it stays reachable with it off.
        self.assertIn(
            ".frame(width: 295)\n                    }\n                }\n\n"
            "                Rectangle().fill(HubTheme.Semantic.hairline).frame(height: 1)\n"
            "                HStack(alignment: .center, spacing: 12) {\n"
            "                    VStack(alignment: .leading, spacing: 2) {\n"
            '                        Text("Sky effects")', appearance)

    def test_sky_fades_through_one_mask_with_no_rimmed_halos(self):
        sky = (SOURCE / "ChatSky.swift").read_text()
        painter = sky.split("enum ChatSkyPainter", 1)[1]
        self.assertIn("context.drawLayer", painter)
        self.assertIn("blendMode = .destinationIn", painter)
        # No stroked rays: soft streaks only.
        self.assertNotIn("context.stroke(", painter)

    def test_build_script_compiles_chat_sky(self):
        build = (SOURCE / "build.sh").read_text()
        sources = build.split("SWIFT_SOURCES=(", 1)[1].split("\n)", 1)[0]
        self.assertIn('"$SOURCE_DIR/ChatSky.swift"', sources)


if __name__ == "__main__":
    unittest.main()
