import Combine
import Foundation

/// One provider's plan: the login its requests run on, with the longest
/// window outside and the shortest, when there are two, inside.
struct HubPlanRing: Identifiable, Equatable {
    let provider: String
    let account: String
    let windows: [HubPlanReading.Window]
    let outer: HubPlanReading.Window
    let inner: HubPlanReading.Window?
    var id: String { provider }

    init?(_ reading: HubPlanReading, now: Date) {
        windows = reading.windows(at: now)
        // One model's share of the week is told in the help, not drawn.
        let plan = windows.filter { $0.model == nil }.sorted { $0.minutes < $1.minutes }
        guard reading.active, let longest = plan.last else { return nil }
        provider = reading.provider
        account = reading.label
        outer = longest
        inner = plan.count > 1 ? plan.first : nil
    }

    /// The window closest to stopping work.
    var tightest: HubPlanReading.Window { inner.map { $0.used > outer.used ? $0 : outer } ?? outer }

    /// When a spent plan comes back, in a word: a time today, else a day.
    func back(now: Date) -> String? {
        guard tightest.used >= 100, let reset = tightest.resetsAt else { return nil }
        if Calendar.current.isDate(reset, inSameDayAs: now) { return reset.formatted(date: .omitted, time: .shortened) }
        return Self.isNear(reset, now) ? reset.formatted(.dateTime.weekday(.abbreviated)) : reset.formatted(.dateTime.day().month())
    }

    func help(_ name: String, now: Date) -> String {
        let title = account == "Default" ? name : "\(name) · \(account)"
        return ([title] + windows.map { window in
            let used = "\(window.label): \(Int(window.used.rounded()))% used"
            guard let reset = window.resetsAt else { return used }
            let time = reset.formatted(date: .omitted, time: .shortened)
            if Calendar.current.isDate(reset, inSameDayAs: now) { return "\(used), resets \(time)" }
            let day = Self.isNear(reset, now) ? reset.formatted(.dateTime.weekday(.wide)) : reset.formatted(.dateTime.day().month())
            return "\(used), resets \(day) \(time)"
        }).joined(separator: "\n")
    }

    /// Near enough for a weekday to name one day.
    private static func isNear(_ date: Date, _ now: Date) -> Bool { date.timeIntervalSince(now) < 6 * 86_400 }
}

/// Has the worker ask the signed-in plans what is left of them (plan_limits.py).
/// Each question starts that plan's own client for a second, so it is asked
/// only while the window shows: every ten minutes while requests are running
/// through the hub, hourly otherwise, and at once after a change of settings,
/// which may be another login. The worker spaces out each login.
@MainActor final class HubPlanLimits: ObservableObject {
    static let shared = HubPlanLimits()
    /// Whether the sidebar shows the rings; on unless turned off.
    static let ringsKey = "hubPlanRingsShown"
    /// The plans the hub is running on, for the rings above Settings.
    @Published private(set) var rings: [HubPlanRing] = []

    private var root: URL?
    private var showing: () -> Bool = { false }
    private var run: ((Data) async throws -> Void)?
    /// When every login of a provider was last asked, and under `inUse` just
    /// the login each provider runs on.
    private var asked: [String: Date] = [:]
    private static let inUse = ""
    private var asking: Task<Bool, Never>?

    func connect(root: URL, showing: @escaping () -> Bool, run: @escaping (Data) async throws -> Void) {
        (self.root, self.showing, self.run) = (root, showing, run)
        HubModelUsageStore.askPlans = { [weak self] in await self?.ask(every: $0) ?? false }
    }

    /// Keeps the rings current while they and the window show. The last
    /// answers show at once; the first question waits for the launch to settle.
    func follow() async {
        if let root { await readRings(root, Date()) }
        try? await Task.sleep(for: .seconds(8))
        while !Task.isCancelled {
            await updateRings()
            try? await Task.sleep(for: .seconds(60))
        }
    }

    func updateRings(now: Date = Date()) async {
        guard let root, showing(), UserDefaults.standard.object(forKey: HubPlanLimits.ringsKey) as? Bool ?? true else { return }
        await readRings(root, now)
        if await ask(every: [Self.inUse], now: now) { await readRings(root, now) }
    }

    /// Publishes only a change: an unchanged reading redraws nothing.
    private func readRings(_ root: URL, _ now: Date) async {
        let read = await Task.detached(priority: .utility) {
            HubPlanReading.load(root: root).compactMap { HubPlanRing($0, now: now) }
        }.value
        if read != rings { rings = read }
    }

    /// True when there are new answers to read.
    func ask(every providers: Set<String>, now: Date = Date()) async -> Bool {
        if let asking { return await asking.value }
        guard let root, let run, showing() else { return false }
        let task = Task { () -> Bool in
            let (request, settings) = await Task.detached(priority: .utility) {
                (Self.newest(in: root.appendingPathComponent("usage-ledger", isDirectory: true)), Self.modified(root.appendingPathComponent("settings.json")))
            }.value
            let due = providers.filter { Self.isDue(asked: asked[$0], request: request, settings: settings, now: now) }
            guard !due.isEmpty, let input = try? JSONEncoder().encode(["every": due.filter { $0 != Self.inUse }.sorted()]) else { return false }
            let before = HubPlanReading.load(root: root)
            for provider in due { asked[provider] = now }
            try? await run(input)
            return HubPlanReading.load(root: root) != before
        }
        asking = task
        defer { asking = nil }
        return await task.value
    }

    /// `request` is when one last ran through the hub, whose usage ledger grows with each.
    nonisolated static func isDue(asked: Date?, request: Date?, settings: Date?, now: Date) -> Bool {
        guard let asked else { return true }
        let age = now.timeIntervalSince(asked)
        if age < 0 || age >= 3_600 || settings.map({ $0 > asked }) == true { return true }
        return age >= 600 && request.map { $0 > asked } == true
    }

    nonisolated private static func newest(in folder: URL) -> Date? {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).compactMap(modified).max()
    }

    nonisolated private static func modified(_ file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }
}
