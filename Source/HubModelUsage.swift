import Combine
import Foundation

enum HubModelUsageWindow: CaseIterable, Hashable, Sendable {
    case hour, day, week, month, quarter, year

    var label: String {
        switch self {
        case .hour: "1h"
        case .day: "24h"
        case .week: "7d"
        case .month: "30d"
        case .quarter: "90d"
        case .year: "365d"
        }
    }

    var seconds: TimeInterval {
        switch self {
        case .hour: 3_600
        case .day: 86_400
        case .week: 7 * 86_400
        case .month: 30 * 86_400
        case .quarter: 90 * 86_400
        case .year: 365 * 86_400
        }
    }
}

struct HubModelUsageTotals: Sendable {
    var tokens: Double = 0
    var input: Double = 0
    var output: Double = 0
    var requests: Int = 0
    var estimatedUSD: Double?
    var unpricedTokens: Double = 0
    var inferredTokens: Double = 0

    mutating func add(_ point: HubModelUsagePoint) {
        tokens += point.tokens.total
        input += point.tokens.prompt
        output += point.tokens.output
        requests += point.requests
        unpricedTokens += max(0, point.tokens.total - point.pricedTokens)
        if point.inferred { inferredTokens += point.tokens.total }
        if let cost = point.estimatedUSD { estimatedUSD = (estimatedUSD ?? 0) + cost }
    }
}

struct HubModelUsageBucket: Identifiable, Sendable {
    let start: Date
    var tokensByProvider: [String: Double] = [:]
    var id: Date { start }
}

struct HubModelUsageRow: Identifiable, Sendable {
    let providerID: String
    let model: String
    var windows: [HubModelUsageWindow: HubModelUsageTotals] = [:]
    var id: String { "\(providerID)/\(model)" }
}

struct HubModelUsageQuota: Identifiable, Equatable, Sendable {
    let providerID: String
    let account: String
    let label: String
    let usedPercent: Double?
    let resetsAt: Date?
    let fetchedAt: Date
    var used: Double? = nil
    var total: Double? = nil
    var unit: String? = nil
    var accountID: String? = nil
    var windowID: String? = nil
    /// The length of a plan's window; nil for one model's share of the plan, a
    /// balance, and a limit without one.
    var minutes: Int? = nil
    var id: String { "\(providerID)/\(accountID ?? account)/\(windowID ?? label)" }

    /// Limit Counter can issue a fresh UUID each time it samples the same meter.
    var visibilityID: String {
        let kind = windowID?.hasPrefix("balance/") == true ? "balance" : "window"
        return [providerID, accountID ?? account, kind, label]
            .map { "\($0.utf8.count):\($0)" }.joined()
    }
}

/// One login's plan windows, as its own client reports them. The worker asks
/// (plan_limits.py) and keeps the answers in a file beside the settings.
struct HubPlanReading: Decodable, Equatable, Sendable {
    struct Window: Decodable, Equatable, Sendable {
        let id: String
        let label: String
        let minutes: Int
        /// The model this window is for; nil for the whole plan's.
        let model: String?
        var used: Double
        var resetsAt: Date?
    }

    let provider: String
    let account: String
    let label: String
    /// Whether this is the login the provider's requests run on.
    let active: Bool
    let plan: String?
    let triedAt: Date?
    let readAt: Date?
    let windows: [Window]

    /// The windows as they stand at `now`: a day-old answer says nothing any
    /// more, and a window past its reset has nothing used in it yet.
    func windows(at now: Date) -> [Window] {
        guard let readAt, now.timeIntervalSince(readAt) < 86_400 else { return [] }
        return windows.map { window in
            guard let reset = window.resetsAt, reset <= now else { return window }
            var window = window
            (window.used, window.resetsAt) = (0, nil)
            return window
        }
    }

    func account(at now: Date) -> HubPlanAccount {
        HubPlanAccount(providerID: provider, accountID: "hub/" + account, name: label == "Default" ? nil : label, plan: plan,
                       inUse: active, suggested: active, triedAt: triedAt, readAt: readAt, meters: windows(at: now).map { window in
            HubModelUsageQuota(providerID: provider, account: label, label: window.label, usedPercent: window.used,
                               resetsAt: window.resetsAt, fetchedAt: readAt ?? now, used: window.used, total: 100, unit: "%",
                               accountID: "hub/" + account, windowID: window.id, minutes: window.model == nil ? window.minutes : nil)
        })
    }

    static func file(root: URL) -> URL { root.appendingPathComponent("plan-limits.json") }

    static func load(root: URL) -> [HubPlanReading] {
        struct Document: Decodable { let schema: Int; let readings: [HubPlanReading] }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let data = try? Data(contentsOf: file(root: root)),
              let document = try? decoder.decode(Document.self, from: data), document.schema == 1 else { return [] }
        return document.readings
    }
}

/// One account's limits, whoever reads them: a login of the hub's, which its
/// own client reports, or an account Limit Counter measures.
struct HubPlanAccount: Identifiable, Equatable, Sendable {
    let providerID: String
    /// The hub's login after "hub/", Limit Counter's account after "counter/".
    let accountID: String
    /// As the user named it; nil for a provider's first or only one.
    var name: String?
    var plan: String?
    /// The login the provider's requests run on.
    var inUse = false
    /// Shown until the user chooses.
    var suggested = false
    var triedAt: Date?
    var readAt: Date?
    var meters: [HubModelUsageQuota] = []
    var id: String { "\(providerID)/\(accountID)" }
    var counted: Bool { accountID.hasPrefix("counter/") }
}

/// The accounts whose limits the user is shown, in Model Usage and as rings:
/// the suggested ones until they choose.
struct HubPlanChoices: Equatable, Sendable {
    static let key = "hubPlanAccounts"
    private var shown: [String: Bool]

    init(data: Data) { shown = (try? JSONDecoder().decode([String: Bool].self, from: data)) ?? [:] }

    static var saved: Self { Self(data: UserDefaults.standard.data(forKey: key) ?? Data()) }

    var data: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return shown.isEmpty ? Data() : (try? encoder.encode(shown)) ?? Data()
    }

    func shows(_ account: HubPlanAccount) -> Bool { shown[account.id] ?? account.suggested }

    /// Keeps the provider's other accounts that show now, so an account chosen
    /// beside the login in use does not replace it when another is put in use.
    mutating func show(_ visible: Bool, _ account: HubPlanAccount, among accounts: [HubPlanAccount]) {
        for other in accounts where other.providerID == account.providerID && shows(other) { shown[other.id] = true }
        shown[account.id] = visible
    }

    /// The hub's own logins among them, as the worker names them ("claude/work").
    var logins: [String: Bool] {
        shown.reduce(into: [:]) { logins, choice in
            guard let hub = choice.key.range(of: "/hub/") else { return }
            logins[choice.key.replacingCharacters(in: hub, with: "/")] = choice.value
        }
    }
}

struct HubQuotaMeterVisibility: Sendable {
    static let key = "hubModelUsageHiddenQuotaMeters"
    static var saved: Self { Self(data: UserDefaults.standard.data(forKey: key) ?? Data()) }
    private var hidden: Set<String>

    init(data: Data) {
        hidden = Set((try? JSONDecoder().decode([String].self, from: data)) ?? [])
    }

    var data: Data { (try? JSONEncoder().encode(hidden.sorted())) ?? Data() }

    func includes(_ quota: HubModelUsageQuota) -> Bool { !hidden.contains(quota.visibilityID) }

    mutating func setVisible(_ visible: Bool, for quota: HubModelUsageQuota) {
        if visible { hidden.remove(quota.visibilityID) }
        else { hidden.insert(quota.visibilityID) }
    }
}

struct HubModelUsageSnapshot: Sendable {
    static let day: TimeInterval = 86_400
    var source = "Loading usage…"
    var refreshedAt: Date?
    var days: [HubModelUsageBucket] = []
    var twoHours: [HubModelUsageBucket] = []
    var weeks: [HubModelUsageBucket] = []
    var last90Days: [HubModelUsageBucket] = []
    var rows: [HubModelUsageRow] = []
    var accounts: [HubPlanAccount] = []

    init() {}

    init(points: [HubModelUsagePoint], accounts: [HubPlanAccount] = [], source: String, now: Date) {
        self.source = source
        refreshedAt = now
        self.accounts = accounts

        // Align the chart with Limit Counter's UTC rollups. The last column is
        // today, including the empty two-hour slots later in the day.
        let day = Self.day
        let today = floor(now.timeIntervalSince1970 / day) * day
        let firstDay = today - 364 * day
        let firstRecentDay = today - 89 * day
        let week = 7 * day
        let mondayAnchor = 4 * day  // 1970-01-05, the first Monday after the epoch.
        let firstWeek = floor((firstDay - mondayAnchor) / week) * week + mondayAnchor
        let weekCount = Int((today - firstWeek) / week) + 1
        days = Self.buckets(start: firstDay, step: day, count: 365)
        twoHours = Self.buckets(start: firstRecentDay, step: 7_200, count: 90 * 12)
        weeks = Self.buckets(start: firstWeek, step: week, count: weekCount)

        let windows = HubModelUsageWindow.allCases.map { ($0, now.addingTimeInterval(-$0.seconds)) }
        var byModel: [String: HubModelUsageRow] = [:]
        for point in points where point.at <= now {
            // Requests keep their own routing and pricing identity until the
            // archive and live ledgers are reconciled. Combine only for display.
            let provider = point.providerID == "devin-cli" ? "devin" : point.providerID
            let stamp = point.at.timeIntervalSince1970
            if point.tokens.total > 0, stamp >= firstDay {
                days[Int((stamp - firstDay) / day)].tokensByProvider[provider, default: 0] += point.tokens.total
                weeks[Int((stamp - firstWeek) / week)].tokensByProvider[provider, default: 0] += point.tokens.total
                if stamp >= firstRecentDay, point.resolution < day {
                    twoHours[Int((stamp - firstRecentDay) / 7_200)].tokensByProvider[provider, default: 0] += point.tokens.total
                }
            }
            let row = HubModelUsageRow(providerID: provider, model: point.model)
            for (window, cutoff) in windows where point.at >= cutoff || point.at.addingTimeInterval(point.resolution) > cutoff {
                // Daily recovery has no time-of-day information.
                if point.resolution == day && (window == .hour || window == .day) { continue }
                byModel[row.id, default: row].windows[window, default: HubModelUsageTotals()].add(point)
            }
        }
        last90Days = Array(days.suffix(90))
        rows = byModel.values.sorted { ($0.providerID, $0.model) < ($1.providerID, $1.model) }
    }

    private static func buckets(start: TimeInterval, step: TimeInterval, count: Int) -> [HubModelUsageBucket] {
        (0..<count).map { HubModelUsageBucket(start: Date(timeIntervalSince1970: start + Double($0) * step)) }
    }
}

struct HubModelUsageTokens: Decodable, Equatable, Sendable {
    var input: Double = 0
    var cacheRead: Double = 0
    var cacheWrite: Double = 0
    var output: Double = 0
    var unsplit: Double = 0
    var prompt: Double { input + cacheRead + cacheWrite }
    var total: Double { prompt + output + unsplit }
    var isValid: Bool { [input, cacheRead, cacheWrite, output, unsplit, total].allSatisfy { $0.isFinite && $0 >= 0 } }

    func subtracting(_ other: Self) -> Self {
        Self(input: input - other.input, cacheRead: cacheRead - other.cacheRead, cacheWrite: cacheWrite - other.cacheWrite,
             output: output - other.output, unsplit: unsplit - other.unsplit)
    }

    init(input: Double = 0, cacheRead: Double = 0, cacheWrite: Double = 0, output: Double = 0, unsplit: Double = 0) {
        self.input = input
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.output = output
        self.unsplit = unsplit
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(input: try values.decodeIfPresent(Double.self, forKey: .input) ?? 0,
                  cacheRead: try values.decodeIfPresent(Double.self, forKey: .cacheRead) ?? 0,
                  cacheWrite: try values.decodeIfPresent(Double.self, forKey: .cacheWrite) ?? 0,
                  output: try values.decodeIfPresent(Double.self, forKey: .output) ?? 0,
                  unsplit: try values.decodeIfPresent(Double.self, forKey: .unsplit) ?? 0)
    }

    private enum CodingKeys: String, CodingKey { case input, cacheRead, cacheWrite, output, unsplit }
}

struct HubModelUsagePoint: Sendable {
    var at: Date
    var providerID: String
    var model: String
    var tokens: HubModelUsageTokens
    var requests = 1
    var resolution: TimeInterval = 0
    var inferred = false
    var estimatedUSD: Double?
    var pricedTokens: Double = 0
}

/// Views subscribe for as long as their usage surface is visible. The actor shares
/// reads across Settings, New Thread, split panes and windows in the same process.
@MainActor final class HubModelUsageStore: ObservableObject {
    @Published private(set) var snapshot = HubModelUsageSnapshot()
    /// Asks the logins that are shown, or every one, what is left of their
    /// plans (HubPlanLimits); true when there is something new to read.
    static var askPlans: ((_ all: Bool) async -> Bool)?

    /// `limits` is for a view that shows them.
    func observe(root: URL, limits: Bool = false) async {
        while !Task.isCancelled {
            let next = await HubModelUsageReader.shared.snapshot(root: root)
            guard !Task.isCancelled else { return }
            snapshot = next
            if limits, await Self.askPlans?(false) == true { continue }
            try? await Task.sleep(for: .seconds(120))
        }
    }
}
