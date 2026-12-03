import Foundation

actor HubModelUsageReader {
    static let shared = HubModelUsageReader()
    private var cached: [URL: HubModelUsageSnapshot] = [:]
    private let home: URL
    private var local: HubModelUsageLocal
    private var archiveCache: (url: URL, modified: Date, bytes: Int, value: Archive)?

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, ratesURL: URL? = nil) {
        self.home = home
        local = HubModelUsageLocal(ratesURL: ratesURL)
    }

    func snapshot(root: URL, now: Date = Date()) -> HubModelUsageSnapshot {
        let root = root.standardizedFileURL
        if let result = cached[root], let refreshed = result.refreshedAt,
           (0..<30).contains(now.timeIntervalSince(refreshed)) { return result }
        let counter = Self.counterDirectories(home: home)
        let archive = readArchive(directories: counter)
        let ledger = local.ledger(root: root, now: now)
        var points = archive?.buckets.compactMap(\.point) ?? []
        let usesArchive = !points.isEmpty
        if let archive, usesArchive {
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

        let importedQuotas = Self.readQuotas(directories: counter, home: home)
        let localQuotas = (usesArchive ? [] : local.quotas).filter { item in
            !importedQuotas.contains { $0.providerID == item.providerID && $0.account == item.account && $0.label == item.label }
        }
        let quotas = (importedQuotas + localQuotas).sorted {
            ($0.providerID, $0.account, $0.label) < ($1.providerID, $1.account, $1.label)
        }
        let result = HubModelUsageSnapshot(points: points, quotas: quotas,
                                           source: usesArchive || !importedQuotas.isEmpty ? "Limit Counter + Provider Hub" : "Provider Hub and local logs", now: now)
        cached[root] = result
        return result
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
