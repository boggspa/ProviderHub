"""The New Thread room's logic and usage elements, on their real sources.

ChatNewThread.swift's decisions are pure: when a thread counts as fresh, what
each usage element draws from a snapshot, how a provider filter narrows it,
and the accent a provider keeps. The views are compiled with the same file
against stubs of the app types it reads, so the figures are exercised on a
real hosting view rather than by re-stating their arithmetic.
"""
from pathlib import Path
import platform
import subprocess
import tempfile
import unittest


STUBS = r'''
import AppKit
import SwiftUI

// The app types ChatNewThread.swift reads, as small as they come.
enum HubTheme {
    enum Semantic {
        static let ink = Color.primary
        static let secondaryInk = Color.secondary
        static let raisedSurface = Color.gray.opacity(0.1)
        static let selection = Color.gray.opacity(0.15)
        static let hairline = Color.gray.opacity(0.2)
        static let composerFill = Color.black
    }
    enum Radius { static let row: CGFloat = 8; static let panel: CGFloat = 14 }
    enum Typography { static let rowTitle = Font.system(size: 12, weight: .medium); static let detail = Font.system(size: 11) }
}
struct BrandLogo: Codable, Equatable {
    var light: String
    var dark: String? = nil
    var scale: Double? = nil
    var leadingMarkAspectRatio: Double? = nil
    var trailingMarkAspectRatio: Double? = nil
    var template: Bool? = nil
    var tint: String? = nil
}
extension Color {
    init(hex: String) {
        let value = UInt64(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x986781
        self.init(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
    }
}
struct ProviderPresentation {
    var runtimeProvider: String = ""
    var displayProvider: String = ""
    var hueKey: String = ""
    var accent: String = "#986781"
    var shortCode: String = ""
    var modelLabel: String? = nil
    var logo: BrandLogo? = nil
    var overrideColor: Color? = nil
    var color: Color { overrideColor ?? Color(hex: accent) }

    init(color: Color) {
        overrideColor = color
    }

    init(runtimeProvider: String, displayProvider: String, hueKey: String, accent: String, shortCode: String, modelLabel: String?, logo: BrandLogo?) {
        self.runtimeProvider = runtimeProvider
        self.displayProvider = displayProvider
        self.hueKey = hueKey
        self.accent = accent
        self.shortCode = shortCode
        self.modelLabel = modelLabel
        self.logo = logo
    }
}
struct ChatRoute: Identifiable {
    var id: String; var route: String; var label: String; var account: String
    var presentation: ProviderPresentation?
    var connectionPresentation: ProviderPresentation? = nil
    var accent: Color { presentation?.color ?? .secondary }
    var connectionID: String { connectionPresentation?.runtimeProvider ?? String(route.split(separator: "/").first ?? "") }
    var connectionAccent: Color { connectionPresentation?.color ?? accent }
}
struct ChatProviderIcon: View {
    var presentation: ProviderPresentation?
    var size: CGFloat = 14
    var body: some View { Circle().fill(presentation?.color ?? .secondary).frame(width: size, height: size) }
}
struct ChatTeamMember: Identifiable {
    var id: String; var label: String; var choice: String; var route: String; var account: String
}
struct ChatTeamSnapshot { var enabled: Bool; var members: [ChatTeamMember] }
struct SelectedChat {
    var workspace: String
    var projectID: String? = nil
    var workspaceSelection: String { projectID ?? workspace }
}
@MainActor final class ChatModel: ObservableObject {
    @Published var selectedID: String?
    @Published var entries: [Int] = []
    @Published var busy = false
    @Published var branchBusy = false
    @Published var scheduled: [Int] = []
    @Published var connected = true
    @Published var models: [ChatRoute] = []
    @Published var recentFolders: [String] = []
    var pickerFolders: [String] { recentFolders }
    var namedProjects: [ChatProject] = []
    var team: ChatTeamSnapshot?
    var selected: SelectedChat? = nil
    var selectedRoute: ChatRoute? { models.first }
    func chooseFolder() {}
    func setFolder(_ path: String) {}
    func project(_ id: String?) -> ChatProject? { namedProjects.first { $0.id == id } }
    func createProject(_ name: String, _ folders: [String], finish: @escaping (String?) -> Void) {}
}
/// The real store calls the reader, which reads Limit Counter's archive and
/// the Hub's ledger from disk. The strip is exercised with no history, the
/// state of a fresh install, so the reader needs only to return that.
actor HubModelUsageReader {
    static let shared = HubModelUsageReader()
    private var next = HubModelUsageSnapshot()
    func setNext(_ snapshot: HubModelUsageSnapshot) { next = snapshot }
    func snapshot(root: URL, now: Date = Date()) -> HubModelUsageSnapshot { next }
}
'''


CASES = r'''
import AppKit
import SwiftUI

func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }

@MainActor func snapshot(now: Date) -> HubModelUsageSnapshot {
    // One Codex request every day for the last 365 days, and a Claude request
    // only in the last hour: enough to tell the two apart in every element.
    // Requests sit at UTC noon to match the chart buckets.
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: now)!
    var points: [HubModelUsagePoint] = []
    for offset in 0..<365 {
        let at = calendar.date(byAdding: .day, value: -offset, to: noon)!
        var tokens = HubModelUsageTokens()
        tokens.input = 1_000; tokens.output = 500
        points.append(HubModelUsagePoint(at: at, providerID: "codex", model: "gpt", tokens: tokens))
    }
    var claude = HubModelUsageTokens(); claude.output = 9_000
    // Claude's request is in the newest two-hour tile of today.
    let slot = floor(now.timeIntervalSince1970 / 7_200) * 7_200 + 60
    let claudeAt = Date(timeIntervalSince1970: slot)
    points.append(HubModelUsagePoint(at: claudeAt, providerID: "claude", model: "opus", tokens: claude))
    return HubModelUsageSnapshot(points: points, quotas: [], source: "test", now: now)
}

@main struct Cases {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        func settle(_ seconds: Double = 0.1) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        let now = ISO8601DateFormatter().date(from: "2026-12-03T14:30:00Z")!
        let snapshot = snapshot(now: now)

        // A thread is fresh until something of it exists.
        check(ChatNewThreadStage.stage(entries: 0, busy: false, scheduled: 0, connected: true) == .fresh, "an empty chat is not fresh")
        check(ChatNewThreadStage.stage(entries: 1, busy: false, scheduled: 0, connected: true) == .thread, "a chat with a turn stayed fresh")
        check(ChatNewThreadStage.stage(entries: 0, busy: true, scheduled: 0, connected: true) == .thread, "a running turn stayed fresh")
        check(ChatNewThreadStage.stage(entries: 0, busy: false, scheduled: 1, connected: true) == .thread, "a banked message stayed fresh")

        // The model's own stage follows its state, and no chat is never a new thread.
        let model = ChatModel()
        model.selectedID = "chat"; model.models = [ChatRoute(id: "a", route: "codex/x", label: "GPT", account: "", presentation: ProviderPresentation(color: .orange))]
        model.recentFolders = ["/Users/me/Projects/Mistral Bridge", "/Users/me/Other"]
        check(model.isNewThread, "an open chat with no turns is not a new thread")
        check(model.newThreadWorkspace == "/Users/me/Projects/Mistral Bridge", "the workspace did not come from the chat's record")
        model.busy = true
        check(!model.isNewThread, "a running turn still read as a new thread")
        model.busy = false; model.selectedID = nil
        check(!model.isNewThread, "no chat open read as a new thread")
        model.selectedID = "chat"; model.recentFolders = []
        check(model.newThreadWorkspace == NSHomeDirectory(), "without a folder the home directory was not used")

        // The greeting follows the calendar's local time, including the overnight shift.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = calendar.startOfDay(for: now)
        let greetings = [(0, "Working late?"), (5, "Good morning."), (11, "Good morning."),
                         (12, "Good afternoon."), (17, "Good evening."), (22, "Working late?")]
        for (hour, prefix) in greetings {
            let date = midnight.addingTimeInterval(Double(hour) * 3600)
            check(ChatNewThreadWelcome.greeting(at: date, calendar: calendar) == prefix + " Let’s work in",
                  "wrong workspace greeting for hour \(hour)")
        }
        calendar.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
        check(ChatNewThreadWelcome.greeting(at: midnight.addingTimeInterval(16 * 3600), calendar: calendar).hasPrefix("Good morning"),
              "the greeting used a UTC hour in place of the local hour")

        // Five model names wrap with their marks in a narrow pane. At six,
        // the compact icons fit on a single line, even for unavailable routes.
        func welcomeHeight(memberCount: Int) -> CGFloat {
            let teamModel = ChatModel()
            teamModel.team = ChatTeamSnapshot(enabled: true, members: (1...memberCount).map { index in
                ChatTeamMember(id: "member-\(index)", label: "Large Model Edition \(index)",
                               choice: "missing-\(index)", route: "codex/missing", account: "")
            })
            return NSHostingView(rootView: ChatNewThreadWelcome(model: teamModel).frame(width: 300)).fittingSize.height
        }
        check(welcomeHeight(memberCount: 5) > welcomeHeight(memberCount: 6) + 10,
              "the welcome did not show and wrap the five model names before switching to icons")

        // Each element draws the buckets it promises.
        let codexDay: Double = 1_500, claudeOnce: Double = 9_000
        let yearTotal: Double = 365 * codexDay + claudeOnce
        let year = ChatUsageSeries.make(.heatmapYear, snapshot: snapshot, filter: .all, now: now)
        check(year.values.count == 365, "the year heatmap drew \(year.values.count) tiles, not 365")
        check(year.values.allSatisfy { $0 >= 0 }, "a day's tile went negative")
        // Buckets are cut at UTC midnight, so a request near the boundary can
        // land in either of two days; the year as a whole keeps every token.
        let yearSum = year.values.reduce(0, +)
        check(yearSum == yearTotal, "the year heatmap lost tokens (\(yearSum))")
        let quarter = ChatUsageSeries.make(.heatmapQuarter, snapshot: snapshot, filter: .all, now: now)
        check(quarter.values.count == 1_080, "the 90 day heatmap drew \(quarter.values.count) tiles, not 1080")
        // The quarter heatmap only covers the last 90 days, so it holds 90
        // Codex requests and Claude's, never the whole year.
        let quarterTotal: Double = 90 * codexDay + claudeOnce
        let quarterSum = quarter.values.reduce(0, +)
        check(quarterSum == quarterTotal, "the 90 day heatmap drew \(quarterSum) tokens, not \(quarterTotal)")
        // Today's later slots are still empty, so the latest request sits in
        // the slot that is on now, not in the last tile.
        check(quarter.values.last == 0, "an empty future two-hour tile drew tokens")
        let used = quarter.values.filter { $0 > 0 }.count
        check(used == 91, "the two-hour grid drew \(used) filled tiles, not one per day plus Claude's slot")
        let weeks = ChatUsageSeries.make(.chartYear, snapshot: snapshot, filter: .all, now: now)
        check(weeks.values.count >= 52 && weeks.values.count <= 54, "the year chart drew \(weeks.values.count) bars")
        check(weeks.stacks.count == weeks.values.count, "a chart without a provider split for every bar")
        let days = ChatUsageSeries.make(.chartQuarter, snapshot: snapshot, filter: .all, now: now)
        check(days.values.count == 90, "the 90 day chart drew \(days.values.count) bars, not 90")
        check(weeks.total == yearTotal && days.total == quarterTotal, "bar totals differ from the corresponding heatmaps")
        check(weeks.periodReadout == year.periodReadout && year.periodReadout == "\(chatUsageCount(yearTotal)) 365D",
              "the year modes did not show the 365-day total")
        check(days.periodReadout == quarter.periodReadout && quarter.periodReadout == "\(chatUsageCount(quarterTotal)) 90D",
              "the quarter modes did not show the 90-day total")

        // A provider chip narrows every figure to that provider.
        let codex = ChatUsageSeries.make(.heatmapYear, snapshot: snapshot, filter: .provider("codex"), now: now)
        check(codex.providers.map(\.provider) == ["codex"], "a filter kept another provider's chip")
        check(codex.availableProviders.map(\.provider) == ["codex", "claude"],
              "filtering hid the other clickable providers instead of keeping them available")
        check(codex.values.reduce(0, +) == 365 * codexDay, "the filter counted another provider's tokens")
        check(codex.stacks.allSatisfy { $0.map(\.provider) == ["codex"] }, "the filter left another provider in a bar")
        let claude = ChatUsageSeries.make(.heatmapYear, snapshot: snapshot, filter: .provider("claude"), now: now)
        check(claude.values.reduce(0, +) == claudeOnce, "the Claude filter did not hold Claude's request alone")
        check(claude.periodReadout == "9.0K 365D", "the full-period total ignored the provider filter")
        for element in ChatUsageElement.allCases {
            let filter = ChatUsageFilter.provider("codex")
            let detail = ChatUsageSeries.make(element, snapshot: snapshot, filter: filter, now: now)
            check(ChatUsageSeries.periodTokens(element, snapshot: snapshot, filter: filter) == detail.total,
                  "collapsed and expanded totals differ for \(element)")
        }
        // Even when the active filter has no usage in the current element,
        // it stays in availableProviders so the user can clear it.
        let absent = ChatUsageSeries.make(.heatmapQuarter, snapshot: snapshot, filter: .provider("kimi"), now: now)
        check(absent.providers.isEmpty, "an absent provider reported non-zero filtered usage")
        check(absent.availableProviders.map(\.provider) == ["codex", "claude", "kimi"],
              "an active filter absent from the window disappeared from availableProviders")

        // The header's windows are the last day, week and month of the same figure.
        // A window of n days holds n Codex requests at most; near a UTC day
        // boundary one may fall just outside it, but never more than n.
        check(year.today >= codexDay && year.today <= codexDay + claudeOnce, "today held the wrong tokens (\(year.today))")
        check(year.week >= 6 * codexDay && year.week <= 7 * codexDay + claudeOnce, "the week held the wrong tokens (\(year.week))")
        check(year.month >= 29 * codexDay && year.month <= 30 * codexDay + claudeOnce, "the month held the wrong tokens (\(year.month))")
        check(year.week <= year.month, "a week held more than the month it is in")

        // The chips list the largest provider first.
        check(year.providers.map(\.provider) == ["codex", "claude"], "chips are not largest first")

        // The four elements step in a ring, both ways.
        check(ChatUsageElement.after(.heatmapYear) == .heatmapQuarter, "the ring skipped the 90 day heatmap")
        check(ChatUsageElement.after(.chartQuarter) == .heatmapYear, "the ring did not close")
        check(ChatUsageElement.step(.heatmapYear, -1) == .chartQuarter, "back from the first did not reach the last")
        check(ChatUsageElement.allCases.count == 4, "there are not four usage elements")
        check(Set(ChatUsageElement.allCases.map(\.rawValue)).count == 4, "two elements share a stored name")
        // Each figure holds for at least three minutes before the sweep.
        check(ChatUsageStrip.cycle >= 180, "a usage figure moves on before three minutes")

        // A compact count for the header.
        check(chatUsageCount(999) == "999" && chatUsageCount(1_500) == "1.5K" && chatUsageCount(2_000_000) == "2.0M" && chatUsageCount(3_000_000_000) == "3.0B",
              "a count did not shorten")

        // A provider the Chat knows takes its route's accent; otherwise a
        // hue that is stable for its id and distinct between providers.
        let accents = ChatUsageAccents(routes: model.models)
        let known = accents.color(for: "codex")
        check(known == Color.orange, "a known provider did not take its route's accent")
        let a = accents.color(for: "minimax"), b = accents.color(for: "mistral")
        check(a == ChatUsageAccents(routes: []).color(for: "minimax"), "an unknown provider's accent is not stable")
        check(a != b, "two unknown providers share an accent")

        // Real provider_branding.json covers historical providers without active routes,
        // maps connection presentations without letting model brand overrides hijack them,
        // and resolves aliases (openai, qwen, etc.) to their logos.
        let brandingPath = ProcessInfo.processInfo.environment["PROVIDER_HUB_BRANDING_JSON"] ?? ""
        check(!brandingPath.isEmpty, "missing PROVIDER_HUB_BRANDING_JSON")
        let bundled = ChatUsageAccents.loadBundledPresentations(from: URL(fileURLWithPath: brandingPath))
        let mistralConn = ProviderPresentation(runtimeProvider: "mistral", displayProvider: "Mistral", hueKey: "mistral", accent: "#D44404", shortCode: "MST", modelLabel: nil, logo: BrandLogo(light: "provider-logos/provider-logo-mistral.png"))
        let zaiBrand = ProviderPresentation(runtimeProvider: "zai", displayProvider: "Z.ai", hueKey: "zai", accent: "#177DAA", shortCode: "ZAI", modelLabel: nil, logo: nil)
        let brandedAccents = ChatUsageAccents(
            routes: [ChatRoute(id: "m", route: "mistral/zai-glm-5-3", label: "GLM", account: "", presentation: zaiBrand, connectionPresentation: mistralConn)],
            bundled: bundled
        )
        check(brandedAccents.presentation(for: "mistral")?.logo?.light == "provider-logos/provider-logo-mistral.png",
              "connectionPresentation did not protect mistral from model brand override")
        for id in ["codex", "claude", "mistral", "grok", "kimi", "antigravity", "minimax", "ollama", "deepseek", "cerebras", "mimo", "muse", "openrouter", "qwen-token-plan", "qwen", "gemini", "devin", "devin-cli", "openai"] {
            check(brandedAccents.presentation(for: id)?.logo != nil, "provider \(id) resolved without a logo")
        }
        for id in ["pi", "cursor"] {
            let brand = brandedAccents.presentation(for: id)
            check(brand?.logo?.light == "provider-logos/provider-logo-\(id)-on-light.png", "missing \(id) usage glyph")
            check(brand?.accent == (id == "pi" ? "#68768C" : "#8C7508"), "wrong \(id) hue")
        }
        let devin = HubModelUsageSnapshot(points: [
            .init(at: now, providerID: "devin", model: "shared", tokens: .init(input: 100), estimatedUSD: 0.2),
            .init(at: now, providerID: "devin-cli", model: "shared", tokens: .init(output: 150), estimatedUSD: 0.3)
        ], quotas: [], source: "test", now: now)
        check(devin.rows.count == 1 && devin.rows[0].windows[.day]?.estimatedUSD == 0.5, "Devin model rows or costs split")
        for figure in ChatUsageElement.allCases {
            let series = ChatUsageSeries.make(figure, snapshot: devin, filter: .provider("devin"), now: now)
            check(series.availableProviders.map(\.provider) == ["devin"] && series.total == 250 && series.today == 250,
                  "Devin surfaces split or lost usage in \(figure)")
        }
        check(brandedAccents.displayName(for: "openai") == "OpenAI", "openai lost its display name")
        check(brandedAccents.monogram(for: "zai") == "ZAI", "zai did not use its shortCode monogram")
        check(brandedAccents.monogram(for: "taskwraith") == "TW", "unknown camelCase provider monogram failed")

        // Fourteen providers all appear as clickable icons without +N truncation,
        // fit on one row at composer width, and wrap cleanly in a narrow pane.
        let liveNow = Date()
        let manyIDs = ["codex", "claude", "mistral", "grok", "kimi", "antigravity", "minimax", "ollama", "deepseek", "cerebras", "mimo", "muse", "openrouter", "qwen-token-plan"]
        let manyPoints = manyIDs.enumerated().map { index, id -> HubModelUsagePoint in
            var tok = HubModelUsageTokens(); tok.output = Double(100_000 - index * 1_000)
            return HubModelUsagePoint(at: liveNow, providerID: id, model: "m", tokens: tok)
        }
        let manySnap = HubModelUsageSnapshot(points: manyPoints, quotas: [], source: "test", now: liveNow)
        let manySeries = ChatUsageSeries.make(.heatmapYear, snapshot: manySnap, filter: .all, now: liveNow)
        check(manySeries.availableProviders.count == 14, "all 14 providers were not kept available")
        let manyStore = HubModelUsageStore()
        let loadMany = Task {
            await HubModelUsageReader.shared.setNext(manySnap)
            await manyStore.observe(root: URL(fileURLWithPath: "/tmp"))
        }
        settle(0.15)
        loadMany.cancel()
        check(manyStore.snapshot.days.last?.tokensByProvider.count == 14, "test store did not load all 14 providers")
        struct StripWidthHost: View {
            @ObservedObject var store: HubModelUsageStore
            var width: CGFloat
            var presentations: [ProviderPresentation]
            @State var element: ChatUsageElement = .chartQuarter
            @State var filter: ChatUsageFilter
            var body: some View {
                ChatUsageStrip(store: store, routes: [], presentations: presentations, element: $element, filter: $filter)
                    .frame(width: width)
            }
        }
        let usageKey = "chatUsageExpanded"
        let priorUsage = UserDefaults.standard.object(forKey: usageKey)
        defer { UserDefaults.standard.set(priorUsage, forKey: usageKey) }
        UserDefaults.standard.removeObject(forKey: usageKey)
        let collapsed = NSHostingView(rootView: StripWidthHost(store: manyStore, width: 240, presentations: Array(bundled.values), filter: .provider("codex"))).fittingSize.height
        check(collapsed > 0 && collapsed < 40, "fresh usage should occupy one line, got \(collapsed)")
        UserDefaults.standard.set(true, forKey: usageKey)
        let wideStripHeight = NSHostingView(rootView: StripWidthHost(store: manyStore, width: 760, presentations: Array(bundled.values), filter: .all)).fittingSize.height
        check(wideStripHeight > collapsed + 70, "newly opened panes must remember the expanded usage preference")
        for width: CGFloat in [240, 760, 980] {
            let heights = ChatUsageElement.allCases.map { kind in
                NSHostingView(rootView: StripWidthHost(store: manyStore, width: width,
                    presentations: Array(bundled.values), element: kind, filter: .all)).fittingSize.height
            }
            check(heights.max()! - heights.min()! < 1, "rotating the figure moved the composer at \(width): \(heights)")
        }
        let narrowStripHeight = NSHostingView(rootView: StripWidthHost(store: manyStore, width: 240, presentations: Array(bundled.values), filter: .all)).fittingSize.height
        let filteredNarrowHeight = NSHostingView(rootView: StripWidthHost(store: manyStore, width: 240, presentations: Array(bundled.values), filter: .provider("codex"))).fittingSize.height
        check(narrowStripHeight > wideStripHeight + 16,
              "14 provider icons did not wrap cleanly in a narrow pane (wide=\(wideStripHeight), narrow=\(narrowStripHeight))")
        check(abs(filteredNarrowHeight - narrowStripHeight) < 1,
              "filtering collapsed the other clickable provider icons (all=\(narrowStripHeight), filtered=\(filteredNarrowHeight))")
        // Reset stub snapshot to empty for the fresh-install strip check below.
        let resetEmpty = Task { await HubModelUsageReader.shared.setNext(HubModelUsageSnapshot()) }
        settle(0.05)
        resetEmpty.cancel()

        // The strip itself, on a real hosting view with the real store. An
        // empty history is the state a fresh install shows, so the element
        // must still mount and lay out rather than collapse.
        let store = HubModelUsageStore()
        struct Host: View {
            @ObservedObject var store: HubModelUsageStore
            @State var element: ChatUsageElement = .chartQuarter
            @State var filter: ChatUsageFilter = .all
            var body: some View {
                ChatUsageStrip(store: store, routes: [], element: $element, filter: $filter)
                    .frame(width: 760)
            }
        }
        let host = NSHostingView(rootView: Host(store: store))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host; window.setFrameOrigin(NSPoint(x: -20000, y: -20000)); window.orderFrontRegardless()
        settle(0.3); host.layoutSubtreeIfNeeded(); settle()
        let size = host.fittingSize
        check(size.height > 100, "the strip collapsed to \(size.height) pt with no usage history")
        check(host.subviews.isEmpty == false, "the strip mounted no views")
        print("NEW_THREAD_OK")
        window.orderOut(nil)
    }
}
'''


@unittest.skipUnless(platform.system() == "Darwin", "requires native AppKit")
class NewThreadTests(unittest.TestCase):
    def test_stage_series_filter_and_accents(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            stubs, cases = root / "Stubs.swift", root / "Cases.swift"
            stubs.write_text(STUBS)
            cases.write_text(CASES)
            executable = root / "new-thread-test"
            here = Path(__file__).resolve().parent
            built = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0",
                str(here / "ChatNewThread.swift"), str(here / "ChatFolderPicker.swift"), str(here / "HubModelUsage.swift"), str(stubs), str(cases),
                "-framework", "AppKit", "-framework", "SwiftUI", "-o", str(executable)],
                capture_output=True, text=True, timeout=240)
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
            import os
            env = {**os.environ, "PROVIDER_HUB_BRANDING_JSON": str(here / "provider_branding.json")}
            ran = subprocess.run([str(executable)], capture_output=True, text=True, timeout=60, env=env)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("NEW_THREAD_OK", ran.stdout)

    def test_usage_strip_has_no_outer_capsules_or_provider_truncation(self):
        source = (Path(__file__).resolve().parent / "ChatNewThread.swift").read_text(encoding="utf-8")
        strip = source[source.index("struct ChatUsageStrip"):]
        self.assertNotIn("Capsule(", strip)
        self.assertNotIn(".prefix(6)", strip)
        self.assertNotIn("providerChip(", strip)
