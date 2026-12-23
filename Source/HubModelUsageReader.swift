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
                (result.quotas, result.unmeasured, _) = limits(root: root, counter: counter, now: now)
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
        let (quotas, unmeasured, imported) = limits(root: root, counter: counter, now: now)
        var source = usesArchive || imported ? "Limit Counter + Provider Hub" : "Provider Hub and local logs"
        if correctedArchive || !recovered.isEmpty { source += " + Usage reconciliation" }
        var result = HubModelUsageSnapshot(points: points, quotas: quotas, source: source, now: now)
        result.unmeasured = unmeasured
        cached[root] = result
        return result
    }

    /// The meters, from one source per provider: Limit Counter while it is
    /// measuring that provider, else what its own client last answered, else
    /// Limit Counter's old reading with whatever the local logs mention. Also
    /// which askable providers Limit Counter is not measuring, and whether it
    /// has any reading at all.
    private func limits(root: URL, counter: [URL], now: Date) -> ([HubModelUsageQuota], Set<String>, Bool) {
        let imported = Self.readQuotas(directories: counter, home: home)
        let measured = Set(imported.filter { $0.usedPercent != nil && now.timeIntervalSince($0.fetchedAt) < Self.counterLapse }.map(\.providerID))
        let answers = HubPlanReading.load(root: root).flatMap { reading in
            reading.windows(at: now).map { window in
                HubModelUsageQuota(providerID: reading.provider, account: reading.label, label: window.label,
                                   usedPercent: window.used, resetsAt: window.resetsAt, fetchedAt: reading.readAt ?? now,
                                   used: window.used, total: 100, unit: "%", accountID: "hub/" + reading.account, windowID: window.id)
            }
        }.filter { !measured.contains($0.providerID) }
        let answering = Set(answers.map(\.providerID))
        let kept = imported.filter { !answering.contains($0.providerID) }
        let mentioned = logged.filter { item in
            !answering.contains(item.providerID) && !kept.contains {
                $0.providerID == item.providerID && $0.account == item.account && $0.label == item.label
            }
        }
        let quotas = (kept + answers + mentioned).sorted {
            ($0.providerID, $0.account, $0.label) < ($1.providerID, $1.account, $1.label)
        }
        return (quotas, Self.askable.subtracting(measured), !imported.isEmpty)
    }

    /// The providers whose clients say what is left of a plan (plan_limits.py).
    private static let askable: Set<String> = ["claude", "codex", "mistral"]
    /// Limit Counter samples every few minutes. A provider it has not read for
    /// this long, it is not measuring: it was quit, or that login ended there.
    private static let counterLapse: TimeInterval = 1_800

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

    private static func readQuotas(directories: [URL], home: URL) -> [HubModelUsageQuota] {
        let name = "group.com.chrisizatt.LLMUsageCounter.plist"
        let files = directories.map { $0.appendingPathComponent("Library/Preferences/\(name)") }
            + [home.appendingPathComponent("Library/Preferences/\(name)")]
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let snapshots = plist["cachedQuotaSnapshots"] as? Data else { continue }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let values = try? decoder.decode([QuotaSnapshot].self, from: snapshots) { return values.flatMap(\.quotas) }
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

    private struct QuotaSnapshot: Decodable {
        let providerID: String
        let accountSlot: String?
        let accountLabel: String?
        let fetchedAt: Date
        let windows: [Window]?
        let balances: [Balance]?

        var quotas: [HubModelUsageQuota] {
            let provider = providerID == "openai" ? "codex" : HubModelUsageReader.providerID(providerID)
            let account = accountLabel ?? "Default"
            let meters = (windows ?? []).map { window in
                let percent = window.total.flatMap { $0 > 0 ? window.used * 100 / $0 : nil }
                    ?? (window.unit == "%" ? window.used : nil)
                return HubModelUsageQuota(providerID: provider, account: account, label: window.label,
                                          usedPercent: percent, resetsAt: window.resetDate, fetchedAt: fetchedAt,
                                          used: window.used, total: window.total, unit: window.unit,
                                          accountID: accountSlot ?? "", windowID: window.id)
            }
            return meters + (balances ?? []).map { balance in
                HubModelUsageQuota(providerID: provider, account: account, label: balance.label,
                                   usedPercent: nil, resetsAt: balance.resetDate, fetchedAt: fetchedAt,
                                   used: balance.amount, unit: balance.unit, accountID: accountSlot ?? "",
                                   windowID: "balance/\(balance.id ?? balance.label)")
            }
        }

        struct Window: Decodable {
            let id: String?
            let label: String
            let used: Double
            let total: Double?
            let resetDate: Date?
            let unit: String?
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
