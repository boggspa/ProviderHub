"""Verify seasonal theme resolution, snowdrift/particle math, and UI wiring."""
from pathlib import Path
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

// Control window visibility without covering the test runner's desktop.
final class TestWindow: NSWindow {
    var shown = true, minimized = false, covered = false
    override var isVisible: Bool { shown }
    override var isMiniaturized: Bool { minimized }
    override var occlusionState: NSWindow.OcclusionState { covered ? [] : [.visible] }
}

@main struct SeasonalCases {
    @MainActor static func main() {
        func check(_ condition: Bool, _ message: String) {
            if !condition { fatalError(message) }
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        func date(year: Int, month: Int, day: Int) -> Date {
            cal.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
        }

        // Defaults and UserDefaults keys stay flat (no dots for @AppStorage).
        check(ChatSeasonal.enabledKey == "chatSeasonalTouches", "Unexpected enabledKey")
        check(ChatSeasonal.choiceKey == "chatSeasonalTheme", "Unexpected choiceKey")
        check(!ChatSeasonal.enabledKey.contains("."), "enabledKey contains a dot")
        check(!ChatSeasonal.choiceKey.contains("."), "choiceKey contains a dot")
        check(ChatSeasonal.defaultEnabled == false, "Seasonal touches should default off")

        // Calendar month -> meteorological season for all 12 months.
        let expected: [(Int, ChatSeason)] = [
            (1, .winter), (2, .winter),
            (3, .spring), (4, .spring), (5, .spring),
            (6, .summer), (7, .summer), (8, .summer),
            (9, .autumn), (10, .autumn), (11, .autumn),
            (12, .winter),
        ]
        for (month, season) in expected {
            let actual = ChatSeasonal.season(for: date(year: 2026, month: month, day: 15), calendar: cal)
            check(actual == season, "Month \(month) resolved to \(actual), expected \(season)")
        }

        // Disabled always suppresses the active season regardless of choice.
        let dec6 = date(year: 2026, month: 12, day: 6)
        let jul15 = date(year: 2026, month: 7, day: 15)
        for choice in ChatSeasonChoice.allCases {
            check(ChatSeasonal.resolve(enabled: false, choice: choice, date: dec6, calendar: cal) == nil,
                  "Disabled seasonal should return nil for \(choice)")
        }

        // Auto follows date; pinned choices override calendar date.
        check(ChatSeasonal.resolve(enabled: true, choice: .auto, date: dec6, calendar: cal) == .winter, "Dec 6 auto != winter")
        check(ChatSeasonal.resolve(enabled: true, choice: .auto, date: jul15, calendar: cal) == .summer, "Jul 15 auto != summer")
        check(ChatSeasonal.resolve(enabled: true, choice: .winter, date: jul15, calendar: cal) == .winter, "Pinned winter failed")
        check(ChatSeasonal.resolve(enabled: true, choice: .spring, date: dec6, calendar: cal) == .spring, "Pinned spring failed")
        check(ChatSeasonal.resolve(enabled: true, choice: .autumn, date: jul15, calendar: cal) == .autumn, "Pinned autumn failed")
        check(ChatSeasonal.resolve(enabled: true, choiceRaw: "unknown-value", date: dec6, calendar: cal) == .winter,
              "Unknown raw choice should fall back to auto")

        // Dismiss pill labels and settings captions stay clean and descriptive.
        check(ChatSeason.winter.hideLabel == "Hide snow", "Winter hide pill should say Hide snow")
        let offSub = ChatSeasonal.settingsSubtitle(enabled: false, choice: .auto, date: dec6, calendar: cal)
        let autoSub = ChatSeasonal.settingsSubtitle(enabled: true, choice: .auto, date: dec6, calendar: cal)
        let pinSub = ChatSeasonal.settingsSubtitle(enabled: true, choice: .winter, date: jul15, calendar: cal)
        check(!offSub.isEmpty && !autoSub.isEmpty && !pinSub.isEmpty, "Settings subtitles must be non-empty")
        check(autoSub.contains("Winter") && autoSub.contains("Auto"), "Auto winter subtitle missing context: \(autoSub)")
        check(!offSub.localizedCaseInsensitiveContains("snow") && !offSub.localizedCaseInsensitiveContains("frost"),
              "Off subtitle should be season-neutral: \(offSub)")
        for choice in ChatSeasonChoice.allCases {
            check((choice == .auto) == (choice.pinnedSeason == nil), "pinnedSeason mismatch for \(choice)")
        }

        // Snowdrift contour math tapers cleanly at edges and stays bounded across the span.
        check(abs(ChatSeasonalSnowGeometry.frontCrestHeight(u: 0)) < 0.001, "Left front crest did not taper to 0")
        check(abs(ChatSeasonalSnowGeometry.frontCrestHeight(u: 1)) < 0.001, "Right front crest did not taper to 0")
        check(abs(ChatSeasonalSnowGeometry.rimOverlap(u: 0)) < 0.001, "Left rim overlap did not taper to 0")
        check(abs(ChatSeasonalSnowGeometry.rimOverlap(u: 1)) < 0.001, "Right rim overlap did not taper to 0")
        for step in 1...9 {
            let u = CGFloat(step) / 10.0
            let front = ChatSeasonalSnowGeometry.frontCrestHeight(u: u)
            let back = ChatSeasonalSnowGeometry.backCrestHeight(u: u)
            let lip = ChatSeasonalSnowGeometry.rimOverlap(u: u)
            check(front > 2.5 && front < 11.0, "Front crest out of range at u=\(u): \(front)")
            check(back > 2.5 && back < 11.5, "Back crest out of range at u=\(u): \(back)")
            check(lip > 0.8 && lip < 3.5, "Rim overlap out of range at u=\(u): \(lip)")
        }

        // Corner drop follows the composer rounded rectangle symmetrically.
        let width: CGFloat = 760
        let radius = HubTheme.Radius.composer
        check(ChatSeasonalSnowGeometry.cornerDrop(x: radius, width: width, radius: radius) == 0, "Flat edge start should have 0 drop")
        check(ChatSeasonalSnowGeometry.cornerDrop(x: width / 2, width: width, radius: radius) == 0, "Center should have 0 drop")
        let leftDrop = ChatSeasonalSnowGeometry.cornerDrop(x: 8, width: width, radius: radius)
        let rightDrop = ChatSeasonalSnowGeometry.cornerDrop(x: width - 8, width: width, radius: radius)
        check(leftDrop > 1.5 && leftDrop < 3.0, "Shoulder corner drop unexpected: \(leftDrop)")
        check(abs(leftDrop - rightDrop) < 0.0001, "Corner drop is not symmetric")
        check(ChatSeasonalSnowGeometry.cornerDrop(x: 0, width: width, radius: radius) == radius,
              "Leftmost point should drop the full radius")
        check(ChatSeasonalSnowGeometry.cornerDrop(x: width, width: width, radius: radius) == radius,
              "Rightmost point should drop the full radius")

        // Deterministic particle kinematics stay finite and bounded for every season.
        let pane = CGSize(width: 780, height: 600)
        for season in ChatSeason.allCases {
            let particles = ChatSeasonalParticles.particles(for: season)
            check(particles.count >= 20, "Too few particles for \(season)")
            for t in [0.0, 1.5, 42.0, 1234.5] {
                for p in particles {
                    let pos = ChatSeasonalParticles.position(of: p, at: t, in: pane, season: season)
                    check(pos.x.isFinite && pos.y.isFinite && pos.alphaEnvelope.isFinite, "Non-finite particle state")
                    check(pos.x >= -15 && pos.x <= pane.width + 15, "Particle x out of bounds: \(pos.x)")
                    check(pos.y >= -15 && pos.y <= pane.height + 15, "Particle y out of bounds: \(pos.y)")
                    check(pos.alphaEnvelope >= 0 && pos.alphaEnvelope <= 1.0001, "Alpha envelope out of bounds: \(pos.alphaEnvelope)")
                }
            }
        }

        // Winter snow falls downward; summer fireflies drift upward.
        let flake = ChatSeasonalParticle(xSeed: 0.5, ySeed: 0.3, speed: 30, size: 2, swayAmplitude: 0,
                                         swayFrequency: 1, phase: 0, opacity: 0.7, spinSpeed: 0, depthLayer: 1, variant: 0)
        let w0 = ChatSeasonalParticles.position(of: flake, at: 0, in: pane, season: .winter)
        let w1 = ChatSeasonalParticles.position(of: flake, at: 1, in: pane, season: .winter)
        check(w1.y > w0.y, "Winter flake should fall downward")
        let s0 = ChatSeasonalParticles.position(of: flake, at: 0, in: pane, season: .summer)
        let s1 = ChatSeasonalParticles.position(of: flake, at: 1, in: pane, season: .summer)
        check(s1.y < s0.y, "Summer firefly should drift upward")
        // Position is a pure function of time: identical inputs give identical output.
        let d0 = ChatSeasonalParticles.position(of: flake, at: 7.25, in: pane, season: .winter)
        let d1 = ChatSeasonalParticles.position(of: flake, at: 7.25, in: pane, season: .winter)
        check(d0.x == d1.x && d0.y == d1.y && d0.alphaEnvelope == d1.alphaEnvelope,
              "Particle position is not deterministic")
        // Side fade: a flake carried to the left/right wrap edge fades out, never pops.
        var sawLeft = false, sawRight = false
        for t in stride(from: 0.0, through: 120.0, by: 0.01) {
            let p = ChatSeasonalParticles.position(of: flake, at: t, in: pane, season: .spring)
            if p.x <= -13.5 {
                sawLeft = true
                check(p.alphaEnvelope < 0.05, "Left-edge flake not faded: \(p.alphaEnvelope) at x=\(p.x)")
            }
            if p.x >= pane.width + 13.5 {
                sawRight = true
                check(p.alphaEnvelope < 0.05, "Right-edge flake not faded: \(p.alphaEnvelope) at x=\(p.x)")
            }
        }
        check(sawLeft && sawRight, "The spring breeze never carried the flake to a side edge")

        _ = NSApplication.shared
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 60),
                                styleMask: [.borderless], backing: .buffered, defer: false)
        let tab = NSView()
        let probe = ChatAnimationVisibility.VisibilityView()
        var visible: Bool?
        probe.onChange = { visible = $0 }
        func expect(_ expected: Bool, _ reason: String, _ notification: Notification.Name? = nil) {
            if let notification { NotificationCenter.default.post(name: notification, object: window) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            check(visible == expected, reason)
        }
        tab.addSubview(probe)
        window.contentView = tab
        expect(true, "A visible host must animate")
        tab.isHidden = true
        expect(false, "An inactive tab must pause")
        window.covered = true
        tab.isHidden = false
        expect(false, "A tab uncovered inside a covered window must stay paused")
        window.covered = false
        expect(true, "Uncovering must resume", NSWindow.didChangeOcclusionStateNotification)
        window.minimized = true
        expect(false, "Minimizing must pause", NSWindow.didMiniaturizeNotification)
        window.minimized = false
        expect(true, "Restoring must resume", NSWindow.didDeminiaturizeNotification)
        window.shown = false
        expect(false, "Ordering out must pause", NSWindow.didChangeOcclusionStateNotification)
        window.shown = true
        expect(true, "Ordering in must resume", NSWindow.didChangeOcclusionStateNotification)
        probe.removeFromSuperview()
        expect(false, "Detached split panes must pause")
        tab.addSubview(probe)
        expect(true, "Reattaching a pane must resume")

        print("Seasonal logic and geometry checks passed")
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Native seasonal tests need macOS")
class ChatSeasonalNativeTests(unittest.TestCase):
    def test_seasonal_resolution_snowdrift_and_particle_math(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Cases.swift").write_text(CASES)
            binary = root / "seasonal-tests"
            compiled = subprocess.run([
                "xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0",
                "-module-cache-path", str(root / "cache"),
                str(SOURCE / "HubTheme.swift"),
                str(SOURCE / "ChatTranscriptLayout.swift"), str(SOURCE / "ChatToolGlyph.swift"),
                str(SOURCE / "ChatSharedActivity.swift"),
                str(SOURCE / "ChatSeasonal.swift"),
                # The seasonal environment also injects the Sky effects switch.
                str(SOURCE / "ChatSky.swift"),
                str(root / "Cases.swift"),
                "-framework", "AppKit", "-framework", "SwiftUI",
                "-o", str(binary),
            ], capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(ran.returncode, 0, ran.stderr)
            self.assertIn("Seasonal logic and geometry checks passed", ran.stdout)


class ChatSeasonalWiringTests(unittest.TestCase):
    def test_chat_window_injects_seasonal_environment_and_composer_layers(self):
        window = (SOURCE / "ChatWindow.swift").read_text()
        chat_window = window.split("struct ChatWindow: View", 1)[1].split("private var titleBar", 1)[0]
        self.assertEqual(chat_window.count(".chatSeasonal()"), 1)

        pane = window.split("struct ChatPane: View", 1)[1].split("// MARK: - Header", 1)[0]
        self.assertIn("ChatSeasonalBackdrop()", pane)
        self.assertIn("ChatSeasonalHidePill(", pane)
        # Backdrop and pill sit on the transcript pane before its background paper fill.
        self.assertLess(pane.index("ChatSeasonalBackdrop()"), pane.index(".hubGlassPane(.transcript)"))
        self.assertLess(pane.index("ChatSeasonalHidePill("), pane.index(".hubGlassPane(.transcript)"))

        composer = window.split("private struct ChatComposer: View", 1)[1].split("private var editable: Bool", 1)[0]
        self.assertIn("ChatSeasonalComposerCap()", composer)
        self.assertIn("ChatSeasonalComposerFrost(focused: focused)", composer)
        # The fir is drawn before the snow cap, so the drift sits over its trunk.
        self.assertIn("ChatSeasonalComposerTree()", composer)
        self.assertLess(composer.index("ChatSeasonalComposerTree()"), composer.index("ChatSeasonalComposerCap()"))
        # Snow cap sits beneath the @ mention menu so the popup always floats on top.
        self.assertLess(composer.index("ChatSeasonalComposerCap()"), composer.index("ChatMentionList("))

    def test_appearance_settings_exposes_seasonal_toggle_and_season_picker(self):
        settings = (SOURCE / "ChatSettings.swift").read_text()
        appearance = settings.split("struct ChatAppearanceSettingsView: View", 1)[1].split("struct ChatGitIndicator: View", 1)[0]
        self.assertIn("@AppStorage(ChatSeasonal.enabledKey)", appearance)
        self.assertIn("@AppStorage(ChatSeasonal.choiceKey)", appearance)
        self.assertIn('Text("Seasonal touches")', appearance)
        self.assertIn('Toggle("Seasonal touches", isOn: $seasonalTouches)', appearance)
        self.assertIn('Picker("Season"', appearance)
        self.assertIn("ChatSeasonChoice.allCases", appearance)

    def test_seasonal_motion_respects_reduce_motion_and_app_activity(self):
        seasonal = (SOURCE / "ChatSeasonal.swift").read_text()
        self.assertIn(".modifier(ChatAnimationVisibility())", seasonal)
        self.assertIn(".modifier(ChatAnimationVisibility())", (SOURCE / "ChatWindow.swift").read_text())
        self.assertIn(".environment(\\.chatAnimationsActive, visible && appActive)", seasonal)
        self.assertIn("reduceMotion || !animationsActive", seasonal)
        self.assertIn("season == .winter && !reduceMotion && animationsActive", seasonal)
        self.assertIn("@Environment(\\.accessibilityReduceMotion)", seasonal)
        self.assertIn("NSApplication.didBecomeActiveNotification", seasonal)
        self.assertIn("NSApplication.didResignActiveNotification", seasonal)
        self.assertIn(".allowsHitTesting(false)", seasonal)

    def test_reduce_motion_freezes_the_backdrop_clock(self):
        seasonal = (SOURCE / "ChatSeasonal.swift").read_text()
        self.assertIn("paused: paused", seasonal)
        self.assertIn("reduceMotion ? 12.0 :", seasonal)

    def test_frost_clips_itself_to_the_composer_shape(self):
        seasonal = (SOURCE / "ChatSeasonal.swift").read_text()
        frost = seasonal.split("struct ChatSeasonalComposerFrost: View", 1)[1].split("// MARK: - Settled Bed", 1)[0]
        self.assertIn(".clipShape(", frost)

    def test_hide_pill_persists_the_disable(self):
        seasonal = (SOURCE / "ChatSeasonal.swift").read_text()
        pill = seasonal.split("struct ChatSeasonalHidePill: View", 1)[1]
        self.assertIn("@AppStorage(ChatSeasonal.enabledKey)", pill)
        self.assertIn("enabled = false", pill)

    def test_build_script_compiles_chat_seasonal(self):
        build = (SOURCE / "build.sh").read_text()
        sources = build.split("SWIFT_SOURCES=(", 1)[1].split("\n)", 1)[0]
        self.assertIn('"$SOURCE_DIR/ChatSeasonal.swift"', sources)


if __name__ == "__main__":
    unittest.main()
