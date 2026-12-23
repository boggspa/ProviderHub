import Combine
import Foundation

/// One account's plan as a ring: its longest window outside and its shortest,
/// when there are two, inside; or, for a plan with two allowances, one of them
/// outside and the other inside. It holds only what is drawn and told, so a
/// reading that changes neither redraws nothing.
struct HubPlanRing: Identifiable, Equatable, Sendable {
    struct Window: Equatable, Sendable {
        let label: String
        let minutes: Int?
        /// Whole percent; 100 only when nothing is left.
        let used: Int
        /// To the minute. An unused window's reset moves along with the clock, so it is left out.
        let resetsAt: Date?

        /// What the window is about, for an account with several sets of them: "Gemini" of "Gemini Weekly", "API" of "API Monthly".
        var family: Substring { label.lastIndex(of: " ").map { label[..<$0] } ?? "" }
    }

    let id: String
    let provider: String
    let account: String?
    let plan: String?
    /// Told, and so set, only beside another account of the same provider.
    var inUse = false
    var caption: String?
    let windows: [Window]
    let outer: Int
    let inner: Int?

    init?(_ account: HubPlanAccount, meters: HubQuotaMeterVisibility = HubQuotaMeterVisibility(data: Data())) {
        windows = account.meters.filter(meters.includes).compactMap { meter in
            guard let percent = meter.usedPercent, percent.isFinite else { return nil }
            let used = percent >= 100 ? 100 : min(max(Int(percent.rounded()), 0), 99)
            return Window(label: meter.label, minutes: meter.minutes, used: used, resetsAt: used == 0 ? nil : meter.resetsAt.map {
                Date(timeIntervalSince1970: ($0.timeIntervalSince1970 / 60).rounded() * 60)
            })
        }
        guard !windows.isEmpty else { return nil }
        // One model's share of the plan is told in the help, not drawn.
        let drawn = Self.drawn(windows), lengths = Set(drawn.compactMap(\.minutes))
        func most(_ minutes: Int?) -> Int { drawn.filter { $0.minutes == minutes }.map(\.used).max() ?? 0 }
        // Mistral's API and Vibe Code each have a month of their own. They run
        // out apart, so each keeps its ring, at its fullest window.
        let sets = drawn.reduce(into: [Substring]()) { if !$0.contains($1.family) { $0.append($1.family) } }
        if account.providerID == "mistral", sets.count > 1 {
            func fullest(_ family: Substring) -> Int { drawn.filter { $0.family == family }.map(\.used).max() ?? 0 }
            (outer, inner) = (fullest(sets[0]), fullest(sets[1]))
        } else {
            (outer, inner) = (most(lengths.max()), lengths.count > 1 ? most(lengths.min()) : nil)
        }
        id = account.id
        provider = account.providerID
        self.account = account.name
        plan = account.plan
    }

    private static func drawn(_ windows: [Window]) -> [Window] {
        let timed = windows.filter { $0.minutes != nil }
        return timed.isEmpty ? windows : timed
    }

    /// The rings of the accounts that show. Two of one provider say which is which: by plan, else by name.
    static func shown(_ accounts: [HubPlanAccount], choices: HubPlanChoices, meters: HubQuotaMeterVisibility) -> [Self] {
        let shown = accounts.filter(choices.shows)
        let rings = shown.compactMap { Self($0, meters: meters) }
        return rings.map { ring in
            let others = rings.filter { $0.provider == ring.provider && $0.id != ring.id }
            guard !others.isEmpty else { return ring }
            var ring = ring
            ring.inUse = shown.contains { $0.id == ring.id && $0.inUse }
            ring.caption = ring.plan.flatMap { plan in others.contains { $0.plan == plan } ? nil : plan.replacingOccurrences(of: "Google AI ", with: "") }
                ?? ring.account ?? "Default"
            return ring
        }
    }

    /// The window closest to stopping work.
    var tightest: Int { Self.drawn(windows).map(\.used).max() ?? 0 }

    /// When a spent plan comes back, in a word: a time today, else a day. A
    /// set of windows is back when the last of its spent ones resets.
    func back(now: Date) -> String? {
        let sets = Dictionary(grouping: Self.drawn(windows).filter { $0.used >= 100 && $0.resetsAt != nil }, by: \.family)
        guard let reset = sets.values.compactMap({ $0.compactMap(\.resetsAt).max() }).min() else { return nil }
        if Calendar.current.isDate(reset, inSameDayAs: now) { return reset.formatted(date: .omitted, time: .shortened) }
        return Self.isNear(reset, now) ? reset.formatted(.dateTime.weekday(.abbreviated)) : reset.formatted(.dateTime.day().month())
    }

    func help(_ name: String, now: Date) -> String {
        let title = [name, account, plan, inUse ? "in use" : nil].compactMap { $0 }.joined(separator: " · ")
        return ([title] + windows.map { window in
            let used = "\(window.label): \(window.used)% used"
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

/// One way to lay the rings out: how many across, and whether each figure
/// stands beside its ring or under it.
struct HubPlanArrangement: Identifiable, Equatable {
    /// Three rows of five; the rest are counted.
    static let most = 15
    var beside: Bool
    var rows: [Range<Int>]
    var id: String { "\(beside) \(rows.count)" }

    /// The flattest first; the sidebar takes the first that fits its width.
    /// None for no rings, which a layout is asked about before it has any.
    static func all(for count: Int) -> [Self] {
        guard count > 0 else { return [] }
        return (1...3).flatMap { rows in
            [true, false].compactMap { beside -> Self? in
                let across = (count + rows - 1) / rows
                let split = stride(from: 0, to: count, by: across).map { $0..<min($0 + across, count) }
                // Four in three rows would be two rows of two, again.
                return split.count == rows && across <= (beside ? 4 : 5) ? Self(beside: beside, rows: split) : nil
            }
        }
    }
}

/// Has the worker ask the signed-in plans what is left of them (plan_limits.py).
/// Each question starts that plan's own client for a second, so it is asked
/// only while the window shows: every ten minutes while requests are running
/// through the hub, hourly otherwise, and at once after a change of settings,
/// which may be another login, or of the accounts shown. The worker spaces out
/// each login.
@MainActor final class HubPlanLimits: ObservableObject {
    static let shared = HubPlanLimits()
    /// Whether the sidebar shows the rings; on unless turned off.
    static let ringsKey = "hubPlanRingsShown"
    /// The accounts that show, for the rings above Settings.
    @Published private(set) var rings: [HubPlanRing] = []

    private var root: URL?
    private var home = FileManager.default.homeDirectoryForCurrentUser
    private var showing: () -> Bool = { false }
    private var run: ((Data) async throws -> Void)?
    /// When the logins that show were last asked, and when every one was
    /// (true), with the user's choice of them then.
    private var asked: [Bool: (at: Date, chosen: [String: Bool])] = [:]
    private var asking: Task<Bool, Never>?
    /// The providers whose clients say what is left of a plan (plan_limits.py).
    private static let askable = ["claude", "codex", "mistral"]

    func connect(root: URL, home: URL? = nil, showing: @escaping () -> Bool, run: @escaping (Data) async throws -> Void) {
        (self.root, self.showing, self.run) = (root, showing, run)
        if let home { self.home = home }
        HubModelUsageStore.askPlans = { [weak self] in await self?.ask(all: $0) ?? false }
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
        if await ask(now: now) { await readRings(root, now) }
    }

    /// Publishes only a change: an unchanged reading redraws nothing.
    private func readRings(_ root: URL, _ now: Date) async {
        let read = await Task.detached(priority: .utility) { [home] in
            HubPlanRing.shown(HubModelUsageReader.accounts(root: root, home: home, now: now), choices: .saved, meters: .saved)
        }.value
        if read != rings { rings = read }
    }

    /// Leaves one account out, here and in Model Usage.
    func hide(_ ring: HubPlanRing) async {
        guard let root else { return }
        let accounts = await Task.detached(priority: .userInitiated) { [home] in HubModelUsageReader.accounts(root: root, home: home) }.value
        guard let account = accounts.first(where: { $0.id == ring.id }) else { return }
        var choices = HubPlanChoices.saved
        choices.show(false, account, among: accounts)
        UserDefaults.standard.set(choices.data, forKey: HubPlanChoices.key)
        await updateRings()
    }

    /// Asks the logins that show, or every one. True when there are new answers to read.
    func ask(all: Bool = false, now: Date = Date()) async -> Bool {
        while let asking { _ = await asking.value }
        guard let root, let run, showing() else { return false }
        let task = Task { () -> Bool in
            defer { asking = nil }
            let (request, settings) = await Task.detached(priority: .utility) {
                (Self.newest(in: root.appendingPathComponent("usage-ledger", isDirectory: true)), Self.modified(root.appendingPathComponent("settings.json")))
            }.value
            let chosen = HubPlanChoices.saved.logins, last = asked[all]
            guard Self.isDue(asked: last?.at, request: request, settings: settings, now: now) || !all && last?.chosen != chosen else { return false }
            struct Question: Encodable { let chosen: [String: Bool]; let every: [String] }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            guard let input = try? encoder.encode(Question(chosen: chosen, every: all ? Self.askable : [])) else { return false }
            let before = HubPlanReading.load(root: root)
            asked[all] = (now, chosen)
            try? await run(input)
            return HubPlanReading.load(root: root) != before
        }
        asking = task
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
