"""Tests for the unified Settings sidebar/main pane and Model Usage view."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SOURCE = Path(__file__).parent


class SettingsSidebarStructureTests(unittest.TestCase):
    def test_chat_settings_replaces_popover_menu_and_modal_sheets(self):
        settings = (SOURCE / "ChatSettings.swift").read_text()
        # The Settings row now sits at the foot of the sidebar Code and Tasks share.
        self.assertNotIn("struct ChatSettingsMenu", settings)
        menu = (SOURCE / "HubSidebar.swift").read_text().split("struct HubSidebarSettingsButton: View {", 1)[1]
        self.assertIn("@Environment(\\.chatOpenSettings) private var openSettings", menu)
        self.assertIn("if let openSettings { openSettings(nil) } else { hubWindow?.openSettings() }", menu)
        self.assertNotIn(".sheet(isPresented:", menu)
        self.assertNotIn("Menu {", menu)
        # Existing chat notification setting remains in ChatSettings.swift.
        self.assertIn('Toggle("Notify when a chat finishes or needs you", isOn: $notifications)', settings)
        self.assertIn('Toggle("Allow web search"', settings)

    def test_settings_disclosures_keep_actions_and_warnings_outside_help(self):
        theme = (SOURCE / "HubTheme.swift").read_text()
        self.assertIn(".accessibilityLabel(title)", theme)
        self.assertIn(".popover(isPresented: $showing", theme)
        for surface in ("ChatTeam.swift", "ProviderViews.swift", "HubProviderCards.swift"):
            self.assertIn("HubInfoButton(", (SOURCE / surface).read_text())
        cards = (SOURCE / "HubProviderCards.swift").read_text()
        catalogue = cards.split("private struct CodexCatalogue:", 1)[1].split("private struct CodexPreferences:", 1)[0]
        defaults, priorities = catalogue.split("DisclosureGroup {", 1)
        self.assertIn("$0.isEmpty ? nil : $0", defaults)
        self.assertIn("ForEach(1...5", priorities)
        self.assertIn("codex_subagent_rank?.count", priorities.split("} label: {", 1)[1])
        self.assertIn("chat_both_sources = $0 ? nil : false", cards)
        self.assertNotIn('code: "curated(auto)"', cards)
        devices = (SOURCE / "ChatDevices.swift").read_text()
        access, pairing = devices.split("private var pairingControls:", 1)
        controls, help_text = access.split('DisclosureGroup("Connection help")', 1)
        self.assertIn("model.startRemote(", controls)
        self.assertIn("!row.present", controls)
        self.assertIn("TCP port 8765", help_text)
        self.assertIn("Codes match · Pair", pairing)
        self.assertIn('Button("Reject")', pairing)

    def test_settings_workspace_embeds_all_sections_inline(self):
        workspace = (SOURCE / "HubSettingsView.swift").read_text()
        for expected in (
            "ChatGeneralSettingsView(model: chatModel)",
            "ChatAppearanceSettingsView(chatModel: chatModel)",
            "ChatHueSettings(embedded: true)",
            "ChatCapabilitiesSettings(model: chatModel, embedded: true)",
            "ChatDevicesSettings(model: chatModel, embedded: true)",
            "HubModelUsageView(",
            "HubProvidersSettingsView(model: bridgeModel, focus: providerFocus, chatModel: chatModel)",
            "HubDesktopAppsSettingsView(model: bridgeModel, jump: revealRoute)",
            "HubGatewaySettingsView(model: bridgeModel)",
        ):
            self.assertIn(expected, workspace)
        self.assertNotIn(".sheet(isPresented:", workspace)

    def test_settings_part_hosts_the_workspace_with_providers_first(self):
        part = (SOURCE / "HubWindow.swift").read_text().split("struct HubSettingsPart: View {", 1)[1].split("\n}\n", 1)[0]
        self.assertIn("HubSettingsWorkspace(", part)
        self.assertIn("section: $navigation.section", part)
        self.assertIn('backLabel: "Back to " + tabs.previous.title', part)
        cards = (SOURCE / "HubProviderCards.swift").read_text()
        for expected in ("struct HubProvidersSettingsView: View", "struct HubDesktopAppsSettingsView: View",
                         "struct HubGatewaySettingsView: View", "private struct ExpandableCard<", "private struct CardGroup<"):
            self.assertIn(expected, cards)
        self.assertFalse((SOURCE / "CompactShell.swift").exists(), "the rail-and-panes shell is retired")
        workspace = (SOURCE / "HubSettingsView.swift").read_text()
        hub = workspace.split('id: "hub"', 1)[1].split("))", 1)[0]
        self.assertIn("sections: [.providers, .desktopApps, .gateway]", hub)
        self.assertLess(workspace.index('id: "hub"'), workspace.index('id: "chat"'))

    def test_chat_window_routes_settings_to_the_window_part(self):
        window = (SOURCE / "ChatWindow.swift").read_text()
        self.assertIn("HubSettingsWorkspace(", window)
        self.assertIn(".environment(\\.chatOpenSettings,", window)
        self.assertIn("if let hubWindow { hubWindow.openSettings(target); return }", window)

    def test_model_usage_view_observes_store_and_renders_tally_and_quotas(self):
        usage_view = (SOURCE / "HubModelUsageView.swift").read_text()
        self.assertIn("@StateObject private var usage = HubModelUsageStore()", usage_view)
        self.assertIn("await usage.observe(root: hubRoot, limits: true)", usage_view)
        self.assertIn("Usage by provider & model", usage_view)
        self.assertIn("Plan Limits & Quotas", usage_view)
        self.assertIn("Token / cost total", usage_view)
        self.assertIn("estimated, not billed", usage_view)
        self.assertIn("drawTaskWraithTile(", usage_view)
        self.assertIn("HubModelUsageFormatting.logIntensity(", usage_view)
        self.assertIn("active days", usage_view)

    def test_build_script_compiles_settings_and_usage_views(self):
        build = (SOURCE / "build.sh").read_text()
        sources = build.split("SWIFT_SOURCES=(", 1)[1].split("\n)", 1)[0]
        self.assertIn('"$SOURCE_DIR/HubSettingsView.swift"', sources)
        self.assertIn('"$SOURCE_DIR/HubModelUsageView.swift"', sources)


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Swift tests require macOS")
class SettingsAndUsageSwiftLogicTests(unittest.TestCase):
    def test_usage_formatting_grouping_and_settings_section_routing(self):
        stubs = r'''
import AppKit
import SwiftUI

let hubVersion = "0.5.75"
enum Chroma {
    static let one = Color.blue; static let two = Color.purple; static let three = Color.cyan
    static let claude = Color.orange; static let codex = Color.indigo; static let vibe = Color.orange
    static let antigravity = Color.blue; static let ok = Color.green; static let warn = Color.yellow; static let bad = Color.red
}
struct ProviderPresentation: Decodable {
    var runtimeProvider: String = ""
    var displayProvider: String = ""
    var hueKey: String = ""
    var accent: String = "#888888"
    var shortCode: String = ""
    var color: Color { .blue }
}
enum ChatUsageAccents { static let bundledPresentations: [String: ProviderPresentation] = [:] }
struct ProviderDefinition: Identifiable {
    var id: String
    var presentation: ProviderPresentation
}
struct ChatRoute {
    var connectionID: String
    var presentation: ProviderPresentation?
}
struct ProviderMark: View { var presentation: ProviderPresentation; var size: CGFloat = 14; var body: some View { EmptyView() } }
struct ChatHoverFill: ViewModifier { func body(content: Content) -> some View { content } }
final class HubWindowTabs: ObservableObject {}
struct HubModeSwitchBand: View { let tabs: HubWindowTabs; var body: some View { EmptyView() } }
@MainActor final class ChatModel: ObservableObject {
    var models: [ChatRoute] = []
    func refreshPlugins() {}
    func refreshDevices() {}
}
@MainActor final class BridgeModel: ObservableObject {
    let root = URL(fileURLWithPath: "/tmp")
    var providerDefinitions: [ProviderDefinition] = []
    var changed = false
    var busy = false
    var settingsSaveBlocker: String? = nil
    func saveFromUI() async {}
}
struct ChatGeneralSettingsView: View { var model: ChatModel; var body: some View { EmptyView() } }
struct ChatAppearanceSettingsView: View { var chatModel: ChatModel?; var body: some View { EmptyView() } }
struct ChatHueSettings: View { var embedded: Bool = false; var body: some View { EmptyView() } }
struct ChatCapabilitiesSettings: View { var model: ChatModel; var embedded: Bool = false; var body: some View { EmptyView() } }
struct ChatDevicesSettings: View { var model: ChatModel; var embedded: Bool = false; var body: some View { EmptyView() } }
struct HubDesktopAppsSettingsView: View { var model: BridgeModel; var jump: (String) -> Void; var body: some View { EmptyView() } }
struct HubProvidersSettingsView: View { var model: BridgeModel; var focus: HubProviderFocus; var chatModel: ChatModel? = nil; var body: some View { EmptyView() } }
struct HubGatewaySettingsView: View { var model: BridgeModel; var body: some View { EmptyView() } }
actor HubModelUsageReader {
    static let shared = HubModelUsageReader()
    func snapshot(root: URL) async -> HubModelUsageSnapshot { HubModelUsageSnapshot() }
    static func accounts(root: URL, home: URL, now: Date = Date()) -> [HubPlanAccount] { [] }
}
'''
        driver = r'''
import Foundation

@main struct SettingsUsageChecks {
    static func main() {
        // Formatting checks
        precondition(HubModelUsageFormatting.tokens(0) == "—", "zero tokens")
        precondition(HubModelUsageFormatting.tokens(556_000_000, suffix: "tok") == "556M tok", "millions")
        precondition(HubModelUsageFormatting.tokens(3_310_000_000, suffix: "tok") == "3.31B tok", "billions")
        precondition(HubModelUsageFormatting.tokens(42_500, suffix: "tok") == "42.5K tok", "thousands")
        precondition(HubModelUsageFormatting.cost(nil) == "—", "nil cost")
        precondition(HubModelUsageFormatting.cost(0) == "—", "zero cost")
        precondition(HubModelUsageFormatting.cost(1825.69) == "~$1,825.69", "formatted cost")
        precondition(HubModelUsageFormatting.logIntensity(tokens: 0, peak: 1000) == 0, "empty tile intensity is 0")
        precondition(abs(HubModelUsageFormatting.logIntensity(tokens: 1, peak: 1_000_000_000) - 0.18) < 0.001, "minimum active tile intensity floors at 0.18")
        precondition(abs(HubModelUsageFormatting.logIntensity(tokens: 1_000_000, peak: 1_000_000) - 1.0) < 0.001, "peak tile intensity is 1.0")
        let midIntensity = HubModelUsageFormatting.logIntensity(tokens: 1_000, peak: 1_000_000)
        precondition(midIntensity > 0.45 && midIntensity < 0.55, "log10 scaling keeps mid-range usage visible")

        // A meter blends from the provider's colour at 60% used into orange by 90%, then into red.
        func stops(_ used: Double) -> [Double] { HubPlanSeverity.stops(used, .blue).map { ($0.location * used * 100).rounded() } }
        precondition(stops(0.4) == [0, 40] && stops(0.6) == [0, 60] && stops(0.75) == [0, 60, 75] && stops(0.9) == [0, 60, 90], "\(stops(0.75))")
        precondition(stops(0.95) == [0, 60, 90, 95] && stops(1) == [0, 60, 90, 100], "\(stops(0.95))")
        precondition(HubPlanSeverity.colour(0.6, .blue) == .blue && HubPlanSeverity.colour(0.61, .blue) == HubPlanSeverity.colour(0.9, .blue))
        precondition(HubPlanSeverity.stops(0.95, .blue).last?.color == HubPlanSeverity.colour(1, .blue) && HubPlanSeverity.colour(1, .blue) != .blue)

        let first = HubModelUsageQuota(providerID: "codex", account: "Work", label: "Weekly",
                                       usedPercent: 5, resetsAt: nil, fetchedAt: Date(), accountID: "work", windowID: "old-uuid")
        var refreshed = HubModelUsageQuota(providerID: "codex", account: "Renamed", label: "Weekly",
                                           usedPercent: 30, resetsAt: Date(), fetchedAt: Date(), accountID: "work", windowID: "new-uuid")
        let otherAccount = HubModelUsageQuota(providerID: "codex", account: "Personal", label: "Weekly",
                                              usedPercent: 15, resetsAt: nil, fetchedAt: Date(), accountID: "personal")
        var visibility = HubQuotaMeterVisibility(data: Data())
        precondition(visibility.includes(first) && visibility.includes(otherAccount), "meters start visible")
        visibility.setVisible(false, for: first)
        visibility = HubQuotaMeterVisibility(data: visibility.data)
        precondition(!visibility.includes(refreshed), "hiding survives a new reading UUID and an account rename")
        precondition(visibility.includes(otherAccount), "a similarly named meter on another account remains visible")
        refreshed.windowID = "balance/new-uuid"
        precondition(visibility.includes(refreshed), "a balance and limit can share a label")
        visibility.setVisible(true, for: first)
        precondition(HubQuotaMeterVisibility(data: visibility.data).includes(first), "showing a meter survives reload")
        precondition(HubQuotaMeterVisibility(data: Data("bad preference".utf8)).includes(first), "invalid preferences reset visibility")

        // Table grouping, sorting, grand totals & filtering
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let p1 = HubModelUsagePoint(
            at: now.addingTimeInterval(-600),
            providerID: "claude",
            model: "claude-opus-5-5",
            tokens: HubModelUsageTokens(input: 1_000_000, output: 200_000),
            requests: 4,
            estimatedUSD: 12.50,
            pricedTokens: 1_200_000
        )
        let p2 = HubModelUsagePoint(
            at: now.addingTimeInterval(-3 * 86_400),
            providerID: "codex",
            model: "gpt-6.2-sol",
            tokens: HubModelUsageTokens(input: 5_000_000, output: 1_000_000),
            requests: 10,
            estimatedUSD: 45.00,
            pricedTokens: 6_000_000
        )
        let p3 = HubModelUsagePoint(
            at: now.addingTimeInterval(-20 * 86_400),
            providerID: "codex",
            model: "gpt-6.1-terra",
            tokens: HubModelUsageTokens(input: 500_000, output: 100_000),
            requests: 2,
            estimatedUSD: nil,
            pricedTokens: 0
        )
        let snapshot = HubModelUsageSnapshot(points: [p1, p2, p3], source: "Test", now: now)
        precondition(HubModelUsageFormatting.activeBucketCount(snapshot.days, provider: nil) == 3, "3 active days across all providers")
        precondition(HubModelUsageFormatting.activeBucketCount(snapshot.days, provider: "codex") == 2, "2 active days for codex")
        precondition(abs(HubModelUsageFormatting.bucketTotal(snapshot.days, provider: "claude") - 1_200_000) < 1, "provider bucket total")
        let table = HubModelUsageTableData.build(rows: snapshot.rows, filter: "") { id in
            id == "claude" ? "Claude" : "Codex"
        }
        precondition(table.groups.count == 2, "two providers")
        precondition(table.groups[0].providerID == "codex", "highest 90d provider first")
        precondition(table.groups[0].rows.map(\.model) == ["gpt-6.2-sol", "gpt-6.1-terra"], "models sorted desc")
        precondition(table.totalRequests90d == 16, "90d requests sum")
        precondition(abs((table.grandTotals[.quarter]?.estimatedUSD ?? 0) - 57.50) < 0.001, "90d cost sum")
        precondition(abs(table.unpricedTokens90d - 600_000) < 1, "unpriced tokens tracked")
        precondition(table.grandTotals[.hour]?.requests == 4, "1h window only includes recent point")

        let filtered = HubModelUsageTableData.build(rows: snapshot.rows, filter: "terra") { $0 }
        precondition(filtered.groups.count == 1 && filtered.groups[0].rows.count == 1, "search filter narrows models")

        // Settings sidebar routing
        let fullSections = HubSettingsSection.available(hasChat: true, hasBridge: true)
        precondition(fullSections.first == .providers, "Providers leads Settings")
        precondition(fullSections.contains(.general) && fullSections.contains(.modelUsage) && fullSections.contains(.plugins) && fullSections.contains(.devices) && fullSections.contains(.colours) && fullSections.contains(.desktopApps) && fullSections.contains(.gateway), "all sections available in combined mode")
        let hubOnly = HubSettingsSection.available(hasChat: false, hasBridge: true)
        precondition(!hubOnly.contains(.plugins) && !hubOnly.contains(.devices) && hubOnly.contains(.modelUsage) && hubOnly.contains(.appearance) && hubOnly.contains(.desktopApps) && hubOnly.contains(.gateway), "hub-only sections")
        precondition(HubSettingsSection.defaultSection(hasChat: true, hasBridge: true) == .providers, "combined default")
        precondition(HubSettingsSection.defaultSection(hasChat: false, hasBridge: true) == .providers, "hub default")
        precondition(HubSettingsSection.defaultSection(hasChat: true, hasBridge: false) == .general, "chat-only default")
        precondition(HubSettingsSection.modelUsage.usesWideCanvas && !HubSettingsSection.general.usesWideCanvas, "wide canvas for usage")
    }
}
'''
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            (tmp / "Stubs.swift").write_text(stubs)
            (tmp / "Driver.swift").write_text(driver)
            binary = tmp / "settings_usage_checks"
            cmd = [
                "xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", "arm64-apple-macosx14.0",
                "-framework", "AppKit", "-framework", "SwiftUI",
                str(SOURCE / "HubTheme.swift"),
                str(SOURCE / "ChatHues.swift"),
                str(SOURCE / "HubGlass.swift"),
                str(SOURCE / "HubModelUsage.swift"),
                str(SOURCE / "HubPlanLimits.swift"),
                str(SOURCE / "HubModelUsageView.swift"),
                str(SOURCE / "HubSettingsView.swift"),
                str(tmp / "Stubs.swift"),
                str(tmp / "Driver.swift"),
                "-o", str(binary),
            ]
            compile = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(compile.returncode, 0, f"swiftc failed:\n{compile.stderr}")
            run = subprocess.run([str(binary)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, f"binary failed:\n{run.stderr}")


if __name__ == "__main__":
    unittest.main()
