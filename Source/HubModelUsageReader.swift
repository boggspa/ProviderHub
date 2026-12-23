import Foundation

actor HubModelUsageReader {
    static let shared = HubModelUsageReader()
    private var cached: [URL: HubModelUsageSnapshot] = [:]
    /// When the plans last answered, for the snapshot cached beside it.
    private var answered: [URL: Date] = [:]
    /// The limits the local logs mention, when those are read at all.
    private var logged: [HubModelUsageQuota] = []
    private let home: URL
    private var local: HubModelUsageLocal
    private var archiveCache: (url: URL, modified: Date, bytes: Int, value: Archive)?

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, ratesURL: URL? = nil) {
        self.home = home
        local = HubModelUsageLocal(ratesURL: ratesURL)
    }

    func snapshot(root: URL, now: Date = Date()) -> HubModelUsageSnapshot {
        let root = root.standardizedFileURL
        let counter = Self.counterDirectories(home: home)
        let latest = (try? FileManager.default.attributesOfItem(atPath: HubPlanReading.file(root: root).path))?[.modificationDate] as? Date
        defer { answered[root] = latest }
        if var result = cached[root], let refreshed = result.refreshedAt,
           (0..<30).contains(now.timeIntervalSince(refreshed)) {
            if latest != answered[root] {
                result.accounts = Self.accounts(root: root, home: home, logged: logged, now: now)
                cached[root] = result
            }
            return result
        }
        let archive = readArchive(directories: counter)
        let history = History.read(root: root)
        let ledger = local.ledger(root: root, now: now)
        let usesArchive = archive?.buckets.contains { $0.point != nil } ?? false
        var points: [HubModelUsagePoint]
        var correctedArchive = false
        if let archive, usesArchive {
            points = archive.buckets.compactMap { bucket in
                guard let point = bucket.point else { return nil }
                guard let corrected = history?.corrections[bucket.key]?.correct(bucket, point: point) else { return point }
                correctedArchive = true
                return corrected.tokens.total > 0 ? corrected : nil
            }
            // Limit Counter de-duplicates Hub requests against transcript logs when
            // it indexes the Hub folder. Skip covered requests, then match the
            // remaining Hub candidates against any independent native-log readings.
            let indexedProviders = Set(archive.buckets.filter { $0.source.hasPrefix("hub:") }.compactMap { $0.point?.providerID })
            let candidates = ledger.filter { point in
                point.at > archive.generatedAt || !indexedProviders.contains(point.providerID)
            }
            points += HubModelUsageLocal.withoutDuplicates(candidates, matching: points)
        } else {
            points = local.fallback(root: root, home: home, ledger: ledger, now: now)
        }
        let recovered = history?.missingDays(in: points, now: now) ?? []
        points += recovered

        logged = usesArchive ? [] : local.quotas
        let accounts = Self.accounts(root: root, home: home, logged: logged, now: now)
        var source = usesArchive || accounts.contains(where: \.counted) ? "Limit Counter + Provider Hub" : "Provider Hub and local logs"
        if correctedArchive || !recovered.isEmpty { source += " + Usage reconciliation" }
        let result = HubModelUsageSnapshot(points: points, accounts: accounts, source: source, now: now)
        cached[root] = result
        return result
    }

    /// Every account whose limits are known: the hub's logins, as their own
    /// clients last answered, then the accounts Limit Counter measures. Those
    /// name accounts their own way, so a provider whose login in use answers is
    /// shown from that unless the user chooses otherwise. `logged` is what the
    /// local logs mention, for a provider nobody else reads.
    static func accounts(root: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         logged: [HubModelUsageQuota] = [], now: Date = Date()) -> [HubPlanAccount] {
        let measured = counterAccounts(home: home, now: now)
        let logins = HubPlanReading.load(root: root).map { withAPIAllowance($0.account(at: now), from: measured, now: now) }
        let answering = Set(logins.filter { $0.inUse && !$0.meters.isEmpty }.map(\.providerID))
        let counted = measured.map { account in
            var account = account
            account.suggested = account.suggested && !answering.contains(account.providerID)
            return account
        }
        // The login in use leads its provider's others.
        let order = logins.map(\.providerID)
        var accounts = logins.enumerated().sorted { one, other in
            (order.firstIndex(of: one.element.providerID)!, one.element.inUse ? 0 : 1, one.offset)
                < (order.firstIndex(of: other.element.providerID)!, other.element.inUse ? 0 : 1, other.offset)
        }.map(\.element) + counted
        let read = Set(accounts.filter { !$0.meters.isEmpty }.map(\.providerID))
        let mentioned = Dictionary(grouping: logged.filter { !read.contains($0.providerID) }) { [$0.providerID, $0.account] }
        accounts += mentioned.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map { key, meters in
            HubPlanAccount(providerID: key[0], accountID: "log/" + key[1], name: key[1] == "Default" ? nil : key[1],
                           suggested: true, readAt: meters.map(\.fetchedAt).max(), meters: meters.sorted { $0.label < $1.label })
        }
        return accounts
    }

    /// A Mistral plan has two allowances a month, the API's and Vibe Code's,
    /// and Vibe's client tells only its own. Limit Counter reads both, so the
    /// login takes the API's from the account there with the same Vibe figure.
    /// Both apps read one field of Mistral's, so between two readings it moves
    /// only by what was used; no other account's allowance is ever taken.
    private static func withAPIAllowance(_ login: HubPlanAccount, from counted: [HubPlanAccount], now: Date) -> HubPlanAccount {
        guard login.providerID == "mistral", let month = login.meters.first(where: { $0.minutes == 43_200 }),
              let used = month.usedPercent, let reset = month.resetsAt else { return login }
        func apart(_ account: HubPlanAccount) -> Double? {
            guard account.providerID == "mistral", let read = account.readAt, now.timeIntervalSince(read) < 86_400,
                  let vibe = account.meters.first(where: { $0.label.hasPrefix("Vibe ") && $0.minutes == 43_200 }),
                  let theirs = vibe.usedPercent, let theirReset = vibe.resetsAt, abs(theirReset.timeIntervalSince(reset)) < 86_400 else { return nil }
            let difference = abs(theirs - used)
            return difference <= max(1, 0.15 * max(theirs, used)) ? difference : nil
        }
        let same = counted.compactMap { account in apart(account).map { (account, $0) } }.min { $0.1 < $1.1 }?.0
        let api = (same?.meters ?? []).filter { $0.label.hasPrefix("API ") && $0.minutes != nil }.map { meter in
            HubModelUsageQuota(providerID: login.providerID, account: month.account, label: meter.label, usedPercent: meter.usedPercent,
                               resetsAt: meter.resetsAt, fetchedAt: meter.fetchedAt, used: meter.used, total: meter.total, unit: meter.unit,
                               accountID: login.accountID, windowID: meter.label, minutes: meter.minutes)
        }
        var login = login
        login.meters = api + login.meters
        return login
    }

    static func counterDirectories(home: URL) -> [URL] {
        [home.appendingPathComponent("Library/Group Containers/group.com.chrisizatt.LLMUsageCounter", isDirectory: true),
         home.appendingPathComponent("Library/Application Support/LimitCounter", isDirectory: true)]
    }

    private func readArchive(directories: [URL]) -> Archive? {
        for directory in directories {
            for file in ["rollups-v2.json", "rollups-v1.json"] {
                let url = directory.appendingPathComponent("ModelUsage/\(file)")
                guard let meta = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                      let bytes = meta.fileSize, bytes <= 128 * 1024 * 1024,
                      let modified = meta.contentModificationDate else { continue }
                if let archiveCache, archiveCache.url == url, archiveCache.modified == modified, archiveCache.bytes == bytes {
                    return archiveCache.value
                }
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                      let archive = try? JSONDecoder().decode(Archive.self, from: data),
                      (1...2).contains(archive.version) else { continue }
                archiveCache = (url, modified, bytes, archive)
                return archive
            }
        }
        archiveCache = nil
        return nil
    }

    /// The accounts Limit Counter measures, without the readings that have
    /// lapsed. One of a provider the user hides there is not suggested here.
    private static func counterAccounts(home: URL, now: Date) -> [HubPlanAccount] {
        let name = "group.com.chrisizatt.LLMUsageCounter.plist"
        let files = counterDirectories(home: home).map { $0.appendingPathComponent("Library/Preferences/\(name)") }
            + [home.appendingPathComponent("Library/Preferences/\(name)")]
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let snapshots = plist["cachedQuotaSnapshots"] as? Data else { continue }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let values = try? decoder.decode([CounterSnapshot].self, from: snapshots) else { continue }
            let hidden = Set(plist["hiddenProviderIDs"] as? [String] ?? [])
            return values.compactMap { $0.account(hidden: hidden, now: now) }
                .enumerated().sorted { ($0.element.providerID, $0.offset) < ($1.element.providerID, $1.offset) }.map(\.element)
        }
        return []
    }

    static func providerID(_ value: String) -> String {
        switch value.lowercased() {
        case "anthropic": "claude"
        case "google": "gemini"
        case "moonshot", "kimi-code": "kimi"
        case "xai": "grok"
        case "openaiapi": "openai"
        case "codextelemetry": "codex"
        case "vibe": "mistral"
        default: value.lowercased()
        }
    }

    static func identity(source: String, model: String) -> (String, String) {
        let route = model.split(separator: "/", maxSplits: 1).map(String.init)
        let isHub = source.hasPrefix("hub:")
        let provider: String
        if isHub {
            provider = source.split(separator: ":").dropFirst().first.map(String.init) ?? "unknown"
        } else if source == "taskwraith" {
            provider = route.count == 2 ? route[0] : "taskwraith"
        } else {
            provider = source
        }
        let id = providerID(provider)
        let name = route.count == 2 && providerID(route[0]) == id ? route[1] : model
        return (id, name.isEmpty ? "Unknown model" : name)
    }

    private struct Archive: Decodable {
        let version: Int
        let generatedAt: Date
        let buckets: [Rollup]
    }

    private struct Rollup: Decodable {
        let source: String
        let model: String
        let start: Date
        let seconds: Double
        let tokens: HubModelUsageTokens
        let requests: Int
        let cost: Double
        let pricedTokens: Double
        let pricedRequests: Int
        let inferred: Bool?

        var key: History.BucketKey { .init(source: source, model: model, start: start, seconds: seconds) }

        enum CodingKeys: String, CodingKey {
            case source = "s", model = "m", start = "t", seconds = "d", tokens = "k"
            case requests = "n", cost = "c", pricedTokens = "p", pricedRequests = "q", inferred = "i"
        }

        var point: HubModelUsagePoint? {
            guard tokens.isValid, tokens.total > 0, requests >= 0, (300...3_600).contains(seconds),
                  (0...10_000_000_000).contains(start.timeIntervalSince1970) else { return nil }
            let (provider, displayModel) = identity(source: source, model: model)
            return HubModelUsagePoint(at: start, providerID: provider, model: displayModel, tokens: tokens,
                                      requests: requests, resolution: seconds, inferred: inferred ?? false,
                                      estimatedUSD: pricedRequests > 0 ? cost : nil, pricedTokens: pricedTokens)
        }
    }

    /// Audited recovery data in the Hub state directory. An archive adjustment
    /// expires when the original bucket changes.
    private struct History {
        struct Day: Hashable {
            let start: Date
            let provider: String

            init(at date: Date, provider: String) {
                let day = HubModelUsageSnapshot.day
                start = Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / day) * day)
                self.provider = provider
            }
        }

        struct BucketKey: Decodable, Hashable {
            let source: String
            let model: String
            let start: Date
            let seconds: Double
        }

        struct Correction: Decodable {
            let bucket: BucketKey
            let originalTokens: HubModelUsageTokens
            let originalRequests: Int
            let discardedTokens: HubModelUsageTokens
            let discardedRequests: Int

            func correct(_ rollup: Rollup, point: HubModelUsagePoint) -> HubModelUsagePoint? {
                guard rollup.tokens == originalTokens, rollup.requests == originalRequests,
                      discardedTokens.isValid, discardedTokens.total > 0, discardedRequests > 0,
                      discardedRequests <= originalRequests else { return nil }
                let remaining = originalTokens.subtracting(discardedTokens)
                guard remaining.isValid else { return nil }
                var result = point
                result.tokens = remaining
                result.requests -= discardedRequests
                // The bucket cost does not identify what the discarded requests cost.
                result.estimatedUSD = nil
                result.pricedTokens = 0
                return result
            }
        }

        private struct Document: Decodable {
            let version: Int
            let days: [String: [String: Double]]
            let dailyMinimums: [String: [String: Double]]?
            let archiveCorrections: [Correction]?
        }

        let days: [Day: Double]
        let minimums: [Day: Double]
        let corrections: [BucketKey: Correction]

        static func read(root: URL) -> Self? {
            let url = root.appendingPathComponent("usage-history-v1.json")
            guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes <= 2 * 1024 * 1024,
                  let data = try? Data(contentsOf: url),
                  let document = try? JSONDecoder().decode(Document.self, from: data), document.version == 1 else { return nil }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            func totals(_ entries: [String: [String: Double]]) -> [Day: Double] {
                var days: [Day: Double] = [:]
                for (label, providers) in entries {
                    guard let date = formatter.date(from: label), formatter.string(from: date) == label else { continue }
                    for (id, tokens) in providers where tokens.isFinite && tokens > 0 && !id.isEmpty {
                        let day = Day(at: date, provider: HubModelUsageReader.providerID(id))
                        days[day] = max(days[day] ?? 0, tokens)
                    }
                }
                return days
            }
            let corrections = Dictionary(grouping: document.archiveCorrections ?? [], by: \.bucket)
                .compactMapValues { $0.count == 1 ? $0.first : nil }
            return Self(days: totals(document.days), minimums: totals(document.dailyMinimums ?? [:]), corrections: corrections)
        }

        func missingDays(in points: [HubModelUsagePoint], now: Date) -> [HubModelUsagePoint] {
            let today = Day(at: now, provider: "").start
            let first = today.addingTimeInterval(-364 * HubModelUsageSnapshot.day)
            var covered: [Day: Double] = [:]
            for point in points where point.at >= first && point.at < today {
                covered[Day(at: point.at, provider: point.providerID), default: 0] += point.tokens.total
            }
            var deficits = days.filter { covered[$0.key, default: 0] == 0 }
            for (day, minimum) in minimums {
                deficits[day] = max(deficits[day, default: 0], minimum - covered[day, default: 0])
            }
            return deficits.compactMap { day, tokens in
                guard day.start >= first, day.start < today, tokens > 0 else { return nil }
                return HubModelUsagePoint(at: day.start, providerID: day.provider, model: "Recovered history",
                    tokens: HubModelUsageTokens(unsplit: tokens), requests: 0, resolution: HubModelUsageSnapshot.day, inferred: true)
            }
        }
    }

    private struct CounterSnapshot: Decodable {
        let providerID: String
        let accountSlot: String?
        let accountLabel: String?
        let planName: String?
        let fetchedAt: Date
        let windows: [Window]?
        let balances: [Balance]?

        /// The limits that still stand: a window until its reset, and what has
        /// none for two days. A count without a limit is no meter.
        func account(hidden: Set<String>, now: Date) -> HubPlanAccount? {
            let provider = providerID == "openai" ? "codex" : HubModelUsageReader.providerID(providerID)
            // Limit Counter calls Mistral's months "API usage" and "Vibe Code
            // usage", or "API and Vibe usage" on a plan with one for both.
            func name(_ window: Window) -> String {
                guard provider == "mistral", window.minutes != nil else { return window.label }
                return window.label.replacingOccurrences(of: "Vibe Code", with: "Vibe").replacingOccurrences(of: " usage", with: " Monthly")
            }
            let label = accountLabel ?? "Default", slot = accountSlot ?? ""
            let recent = now.timeIntervalSince(fetchedAt) < 2 * 86_400
            let meters = (windows ?? []).compactMap { window -> HubModelUsageQuota? in
                guard window.resetDate.map({ $0 > now }) ?? recent,
                      let percent = window.total.flatMap({ $0 > 0 ? window.used * 100 / $0 : nil }) ?? (window.unit == "%" ? window.used : nil)
                else { return nil }
                return HubModelUsageQuota(providerID: provider, account: label, label: name(window), usedPercent: percent,
                                          resetsAt: window.resetDate, fetchedAt: fetchedAt, used: window.used, total: window.total,
                                          unit: window.unit, accountID: slot, windowID: window.id, minutes: window.minutes)
            } + (recent ? balances ?? [] : []).map { balance in
                HubModelUsageQuota(providerID: provider, account: label, label: balance.label, usedPercent: nil,
                                   resetsAt: balance.resetDate, fetchedAt: fetchedAt, used: balance.amount, unit: balance.unit,
                                   accountID: slot, windowID: "balance/\(balance.id ?? balance.label)")
            }
            guard !meters.isEmpty else { return nil }
            return HubPlanAccount(providerID: provider, accountID: "counter/\(providerID)/\(slot)", name: accountLabel, plan: planName,
                                  suggested: !hidden.contains(providerID), readAt: fetchedAt, meters: meters)
        }

        struct Window: Decodable {
            let id: String?
            let label: String
            let used: Double
            let total: Double?
            let resetDate: Date?
            let unit: String?
            let windowKind: String?

            /// Limit Counter marks one model's share of a plan with a planet.
            var minutes: Int? {
                guard !label.hasPrefix("🪐") else { return nil }
                return ["session": 300, "sliding": 300, "daily": 1_440, "weekly": 10_080, "monthly": 43_200][windowKind ?? ""]
            }
        }

        struct Balance: Decodable {
            let id: String?
            let label: String
            let amount: Double
            let unit: String?
            let resetDate: Date?
        }
    }
}
