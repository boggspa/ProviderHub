import CoreFoundation
import Foundation

/// Reads normalized usage records and the usage fields of known local clients.
/// Provider authentication stays with the clients. This reader never opens their auth stores.
struct HubModelUsageLocal {
    typealias Object = [String: Any]

    private struct Record {
        let id: String
        let point: HubModelUsagePoint
    }

    private struct FileResult {
        let modified: Date
        let bytes: Int
        let provider: String
        let records: [Record]
        let quotas: [HubModelUsageQuota]
    }

    private struct LogSource {
        let provider: String
        let defaultHomes: [String]
        let subdirectories: [String]
        let includes: (URL) -> Bool
    }

    private struct ConfiguredAccount: Decodable {
        let id: String
        let label: String
        let folder: String

        enum CodingKeys: String, CodingKey {
            case id, label
            case folder = "config_dir"
        }
    }

    private struct HubSettings: Decodable {
        let providers: [String: Connection]

        struct Connection: Decodable {
            let accounts: [ConfiguredAccount]?
            enum CodingKeys: String, CodingKey { case accounts = "cli_accounts" }
        }
    }

    private var files: [URL: FileResult] = [:]
    private(set) var quotas: [HubModelUsageQuota] = []
    private let rates: Rates
    private let fractional = ISO8601DateFormatter()
    private let plain = ISO8601DateFormatter()

    init(ratesURL: URL? = nil) {
        rates = .load(from: ratesURL)
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    mutating func ledger(root: URL, now: Date) -> [HubModelUsagePoint] {
        let directory = root.appendingPathComponent("usage-ledger", isDirectory: true)
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let oldest = now.addingTimeInterval(-366 * 86_400)
        return unique(urls.filter { $0.pathExtension == "jsonl" }.sorted { $0.path < $1.path }.flatMap { url in
            records(url, provider: "hub", oldest: oldest).records
        }).filter { $0.at >= oldest && $0.at <= now }
    }

    mutating func fallback(root: URL, home: URL, ledger: [HubModelUsagePoint], now: Date) -> [HubModelUsagePoint] {
        let oldest = now.addingTimeInterval(-366 * 86_400)
        let settings = (try? Data(contentsOf: root.appendingPathComponent("settings.json")))
            .flatMap { try? JSONDecoder().decode(HubSettings.self, from: $0) }
        let sources = [
            LogSource(provider: "codex", defaultHomes: [".codex"], subdirectories: ["sessions", "archived_sessions"]) {
                $0.pathExtension == "jsonl" || $0.lastPathComponent.hasSuffix(".jsonl.zst")
            },
            LogSource(provider: "claude", defaultHomes: [".claude"], subdirectories: ["projects"]) { $0.pathExtension == "jsonl" },
            LogSource(provider: "gemini", defaultHomes: [".gemini"], subdirectories: ["tmp"]) {
                ["json", "jsonl"].contains($0.pathExtension) && $0.deletingLastPathComponent().pathComponents.suffix(2).contains("chats")
            },
            LogSource(provider: "grok", defaultHomes: [".grok"], subdirectories: ["sessions"]) { $0.lastPathComponent == "usage.json" },
            LogSource(provider: "kimi", defaultHomes: [".kimi", ".kimi-code"], subdirectories: ["sessions"]) { $0.lastPathComponent == "wire.jsonl" },
            LogSource(provider: "antigravity", defaultHomes: [".gemini/antigravity"], subdirectories: ["brain"]) {
                ["transcript.jsonl", "transcript_full.jsonl"].contains($0.lastPathComponent)
                    && $0.deletingLastPathComponent().lastPathComponent == "logs"
            },
            LogSource(provider: "mistral", defaultHomes: [".vibe"], subdirectories: ["logs/session"]) { $0.lastPathComponent == "meta.json" }
        ]
        var native: [Record] = []
        var latest: [String: HubModelUsageQuota] = [:]
        var visited = Set<URL>()
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        for source in sources {
            let accounts = (settings?.providers[source.provider]?.accounts ?? []).filter { $0.folder.hasPrefix("/") }
            let roots = accounts.map { (URL(fileURLWithPath: $0.folder, isDirectory: true), $0.id, $0.label) }
                + source.defaultHomes.map { (home.appendingPathComponent($0, isDirectory: true), "", "Default") }
            let directories = roots.flatMap { (base, accountID, account) in
                source.subdirectories.map { (base.appendingPathComponent($0, isDirectory: true).resolvingSymlinksInPath(), accountID, account) }
            }
            for (directory, accountID, account) in directories {
                guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys,
                                                                     options: [.skipsPackageDescendants]) else { continue }
                for case let url as URL in entries where source.includes(url) && visited.insert(url).inserted {
                    let result = records(url, provider: source.provider, oldest: oldest)
                    native += result.records
                    for reading in result.quotas {
                        let quota = HubModelUsageQuota(providerID: reading.providerID, account: account, label: reading.label,
                            usedPercent: reading.usedPercent, resetsAt: reading.resetsAt, fetchedAt: reading.fetchedAt, used: reading.used,
                            total: reading.total, unit: reading.unit, accountID: accountID, windowID: reading.windowID)
                        if let existing = latest[quota.id], existing.fetchedAt >= quota.fetchedAt { continue }
                        latest[quota.id] = quota
                    }
                }
            }
        }
        files = files.filter { $0.value.provider == "hub" || visited.contains($0.key) }
        quotas = latest.values.filter { quota in
            quota.fetchedAt <= now && (quota.resetsAt.map { $0 > now } ?? (now.timeIntervalSince(quota.fetchedAt) <= 86_400))
        }
        let reported = unique(native).filter { $0.at >= oldest && $0.at <= now }
        return reported + Self.withoutDuplicates(ledger, matching: reported)
    }

    /// Both a Hub request and a CLI log can describe the same completion.
    /// Each candidate absorbs at most one request, including across adjacent time slots.
    static func withoutDuplicates(_ ledger: [HubModelUsagePoint], matching external: [HubModelUsagePoint]) -> [HubModelUsagePoint] {
        struct Slot: Hashable { let provider: String; let time: Int }
        let width: TimeInterval = 120
        var index: [Slot: [Int]] = [:]
        for (offset, point) in external.enumerated() where point.resolution <= 300 && point.requests == 1 {
            let first = Int(floor(point.at.timeIntervalSince1970 / width))
            let last = Int(floor(point.at.addingTimeInterval(point.resolution).timeIntervalSince1970 / width))
            for slot in first...last { index[Slot(provider: point.providerID, time: slot), default: []].append(offset) }
        }
        var taken = Set<Int>()
        return ledger.filter { point in
            guard point.tokens.total > 0 else { return true }
            let slot = Int(floor(point.at.timeIntervalSince1970 / width))
            var best: (distance: TimeInterval, offset: Int)?
            for neighbour in (slot - 1)...(slot + 1) {
                for offset in index[Slot(provider: point.providerID, time: neighbour)] ?? [] where !taken.contains(offset) {
                    let candidate = external[offset]
                    let elapsed = point.at.timeIntervalSince(candidate.at)
                    let distance = max(-elapsed, elapsed - candidate.resolution, 0)
                    guard distance <= width,
                          abs(point.tokens.output - candidate.tokens.output) <= max(1, point.tokens.output * 0.01),
                          abs(point.tokens.total - candidate.tokens.total) <= max(16, point.tokens.total * 0.01) else { continue }
                    if let best, (best.distance, best.offset) <= (distance, offset) { continue }
                    best = (distance, offset)
                }
            }
            guard let best else { return true }
            taken.insert(best.offset)
            return false
        }
    }

    private func unique(_ records: [Record]) -> [HubModelUsagePoint] {
        var winners: [String: HubModelUsagePoint] = [:]
        for row in records {
            var point = row.point
            if let old = winners[row.id] {
                if (old.tokens.output, old.tokens.total) > (point.tokens.output, point.tokens.total) { point = old }
                point.at = min(old.at, row.point.at)
            }
            winners[row.id] = point
        }
        return winners.values.sorted { ($0.at, $0.providerID, $0.model) < ($1.at, $1.providerID, $1.model) }
    }

    private mutating func records(_ url: URL, provider: String, oldest: Date) -> (records: [Record], quotas: [HubModelUsageQuota]) {
        guard let meta = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              meta.isRegularFile == true, let modified = meta.contentModificationDate, modified >= oldest,
              let bytes = meta.fileSize else { return ([], []) }
        if let cached = files[url], cached.modified == modified, cached.bytes == bytes, cached.provider == provider {
            return (cached.records, cached.quotas)
        }
        guard let result = try? parse(url, provider: provider, oldest: oldest) else { return ([], []) }
        if let after = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
           after.fileSize == bytes, after.contentModificationDate == modified {
            files[url] = FileResult(modified: modified, bytes: bytes, provider: provider, records: result.records, quotas: result.quotas)
        }
        return result
    }

    private func parse(_ url: URL, provider: String, oldest: Date) throws -> (records: [Record], quotas: [HubModelUsageQuota]) {
        var records: [Record] = []
        var quotas: [String: HubModelUsageQuota] = [:]
        let fileID = url.lastPathComponent == "wire.jsonl" ? url.deletingLastPathComponent().lastPathComponent : url.path
        var model = "Unknown model"
        var session = fileID
        var forked = false
        var previous: Object?
        var line = 0
        func append(_ id: String, _ model: String, _ date: Date, _ tokens: HubModelUsageTokens,
                    requests: Int = 1, inferred: Bool = false, tier: String? = nil, routeProvider: String? = nil) {
            guard date >= oldest, tokens.total.isFinite, tokens.total > 0 || provider == "hub" else { return }
            let idProvider = routeProvider ?? provider
            let (p, m) = HubModelUsageReader.identity(source: "hub:\(idProvider)", model: model)
            let cost = inferred ? nil : rates.estimate(provider: p, model: m, tokens: tokens, requests: requests, tier: tier)
            records.append(Record(id: "\(p)|\(id)", point: HubModelUsagePoint(at: date, providerID: p, model: m,
                tokens: tokens, requests: max(1, requests), inferred: inferred, estimatedUSD: cost,
                pricedTokens: cost == nil ? 0 : tokens.total)))
        }
        func rememberQuota(date: Date, label: String, used: Double, reset: Date?) {
            let quota = HubModelUsageQuota(providerID: provider, account: "Default", label: label, usedPercent: used,
                                           resetsAt: reset, fetchedAt: date, used: used, total: 100, unit: "%")
            if let existing = quotas[label], existing.fetchedAt >= date { return }
            quotas[label] = quota
        }
        func read(_ item: Object) {
            line += 1
            switch provider {
            case "hub":
                guard (item["schema"] as? Int ?? 1) == 1, let id = item["request_id"] as? String, !id.isEmpty,
                      let at = date(item["time"]), let route = item["route"] as? String else { return }
                let usage = Self.object(item["usage"])
                append(id, route, at, Self.disjoint(usage), inferred: item["estimated"] as? Bool ?? false,
                       tier: item["service_tier"] as? String,
                       routeProvider: item["provider_id"] as? String ?? route.split(separator: "/").first.map(String.init))
            case "codex":
                let payload = Self.object(item["payload"])
                switch item["type"] as? String {
                case "session_meta":
                    session = payload["id"] as? String ?? session
                    forked = (payload["forked_from_id"] as? String)?.isEmpty == false
                case "turn_context": model = payload["model"] as? String ?? model
                default: break
                }
                guard payload["type"] as? String == "token_count", let at = date(item["timestamp"]) else { return }
                let limits = Self.object(payload["rate_limits"])
                if (limits["limit_id"] as? String ?? "codex") == "codex" {
                    for (slot, label) in [("primary", "5-hour limit"), ("secondary", "Weekly limit")] {
                        let quota = Self.object(limits[slot])
                        // A plan without a 5-hour window has its weekly one first.
                        let minutes = Self.optionalNumber(quota, "window_minutes")
                        let label = minutes.map { $0 <= 1_440 ? "5-hour limit" : $0 <= 10_080 ? "Weekly limit" : "Monthly limit" } ?? label
                        if let used = Self.optionalNumber(quota, "used_percent") {
                            rememberQuota(date: at, label: label, used: used, reset: date(quota["resets_at"]))
                        }
                    }
                }
                let info = Self.object(payload["info"])
                guard let current = info["total_token_usage"] as? Object else { return }
                let total = Self.promptAndOutput(current)
                if let previous, Self.promptAndOutput(previous) == total, total > 0 { return }
                let last = Self.object(info["last_token_usage"])
                let counts: Object
                if Self.number(last, "input_tokens") + Self.number(last, "output_tokens") > 0 {
                    counts = last
                } else if let previous, total >= Self.promptAndOutput(previous) {
                    counts = Dictionary(uniqueKeysWithValues: ["input_tokens", "cached_input_tokens", "cache_write_input_tokens", "output_tokens"].map {
                        ($0, max(0, Self.number(current, $0) - Self.number(previous, $0)))
                    })
                } else if forked && previous == nil {
                    // An inherited counter is a baseline for the next call.
                    previous = current
                    return
                } else {
                    counts = current
                }
                previous = current
                append("\(session)|\(at.timeIntervalSince1970)|\(total)", model, at,
                       Self.inclusive(input: Self.number(counts, "input_tokens"), read: Self.number(counts, "cached_input_tokens"),
                                      write: Self.number(counts, "cache_write_input_tokens"), output: Self.number(counts, "output_tokens")))
            case "claude":
                guard let at = date(item["timestamp"]) else { return }
                let message = Self.object(item["message"])
                guard let usage = message["usage"] as? Object else { return }
                let request = item["requestId"] as? String ?? ""
                let messageID = message["id"] as? String ?? ""
                let id = request.isEmpty && messageID.isEmpty ? (item["uuid"] as? String ?? "\(fileID)|\(line)") : "\(request)|\(messageID)"
                append(id, message["model"] as? String ?? model, at, Self.disjoint(usage))
            case "gemini":
                guard let at = date(item["timestamp"]), let usage = item["tokens"] as? Object else { return }
                var tokens = Self.inclusive(input: Self.number(usage, "input") + Self.number(usage, "tool"),
                    read: Self.number(usage, "cached"), write: 0, output: Self.number(usage, "output") + Self.number(usage, "thoughts"))
                tokens.unsplit = max(0, Self.number(usage, "total") - tokens.total)
                append(item["id"] as? String ?? "\(fileID)|\(line)", item["model"] as? String ?? model, at, tokens)
            case "antigravity":
                guard let at = date(item["created_at"]), let step = item["step_index"] as? Int, step >= 0 else { return }
                let conversation = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                let tokens = HubModelUsageTokens(input: Self.number(item, "input_tokens"), cacheRead: Self.number(item, "cache_read_tokens"),
                                                 cacheWrite: Self.number(item, "cache_write_tokens"), output: Self.number(item, "output_tokens"))
                append("\(conversation)|\(step)", item["model"] as? String ?? model, at, tokens)
            case "grok":
                guard let at = date(item["endedAt"]) else { return }
                let split = Self.object(item["modelUsage"]).compactMapValues { $0 as? Object }
                let usageByModel = split.isEmpty ? [item["primaryModelId"] as? String ?? model: item] : split
                for (name, usage) in usageByModel {
                    var tokens = Self.inclusive(input: Self.number(usage, "inputTokens"), read: Self.number(usage, "cachedReadTokens"),
                                                write: Self.number(usage, "cacheCreationTokens"), output: Self.number(usage, "outputTokens"))
                    tokens.unsplit = max(0, Self.number(usage, "totalTokens") - tokens.total)
                    append("\(url.deletingLastPathComponent().lastPathComponent)|\(line)|\(name)", name, at, tokens,
                           requests: usage["modelCalls"] as? Int ?? 0)
                }
            case "kimi":
                if item["type"] as? String == "usage.record" {
                    guard (item["usageScope"] as? String ?? "turn") == "turn", let at = date(item["time"]) else { return }
                    let usage = Self.object(item["usage"])
                    append("\(fileID)|\(line)", item["model"] as? String ?? model, at,
                           HubModelUsageTokens(input: Self.number(usage, "inputOther"), cacheRead: Self.number(usage, "inputCacheRead"),
                                               cacheWrite: Self.number(usage, "inputCacheCreation"), output: Self.number(usage, "output")))
                } else {
                    let message = Self.object(item["message"])
                    guard message["type"] as? String == "StatusUpdate", let at = date(item["timestamp"]) else { return }
                    let payload = Self.object(message["payload"])
                    let usage = Self.object(payload["token_usage"])
                    append(payload["message_id"] as? String ?? "\(fileID)|\(line)", model, at,
                           HubModelUsageTokens(input: Self.number(usage, "input_other"), cacheRead: Self.number(usage, "input_cache_read"),
                                               cacheWrite: Self.number(usage, "input_cache_creation"), output: Self.number(usage, "output")))
                }
            case "mistral":
                guard let at = date(item["start_time"]) ?? date(item["end_time"]) else { return }
                let stats = Self.object(item["stats"])
                let prompt = Self.number(stats, "session_prompt_tokens")
                let cached = Self.optionalNumber(stats, "session_cached_tokens")
                var tokens = Self.inclusive(input: cached == nil ? 0 : prompt, read: cached ?? 0, write: 0,
                                            output: Self.number(stats, "session_completion_tokens"))
                if cached == nil { tokens.unsplit = prompt }
                append(item["session_id"] as? String ?? fileID, Self.object(item["config"])["active_model"] as? String ?? model,
                       at, tokens, requests: 0)
            default: break
            }
        }

        if url.pathExtension == "jsonl" || (provider == "codex" && url.lastPathComponent.hasSuffix(".jsonl.zst")) {
            try Self.readLines(url, codex: provider == "codex", consume: read)
        } else if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024 * 1024,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let document = (try? JSONSerialization.jsonObject(with: data)) as? Object {
            switch provider {
            case "gemini": (document["messages"] as? [Object] ?? []).forEach(read)
            case "grok": (document["turns"] as? [Object] ?? []).forEach(read)
            default: read(document)
            }
        }
        return (records, Array(quotas.values))
    }

    private static func readLines(_ url: URL, codex: Bool, consume: (Object) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let chunkSize = 256 * 1024
        let limit = 4 * 1024 * 1024
        let codexFields = ["token_count", "session_meta", "turn_context"].map { Data("\"\($0)\"".utf8) }
        var buffer = Data()
        var skip = false
        func parseLine(_ bytes: Data) {
            guard !bytes.isEmpty, bytes.count <= limit,
                  !codex || codexFields.contains(where: { bytes.range(of: $0) != nil }) else { return }
            autoreleasepool {
                if let row = (try? JSONSerialization.jsonObject(with: bytes)) as? Object { consume(row) }
            }
        }
        func appendChunk(_ data: Data) {
            buffer.append(data)
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: 10) {
                if !skip { parseLine(buffer[start..<newline]) }
                skip = false
                start = buffer.index(after: newline)
            }
            buffer.removeSubrange(buffer.startIndex..<start)
            if buffer.count > limit { buffer.removeAll(keepingCapacity: true); skip = true }
        }
        if url.pathExtension == "zst" {
            #if HUB_ZSTD
            try readZstd(handle, chunkSize: chunkSize, consume: appendChunk)
            #else
            throw CocoaError(.fileReadUnsupportedScheme)
            #endif
        } else {
            while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: chunkSize) }), !chunk.isEmpty {
                appendChunk(chunk)
            }
        }
        if !skip { parseLine(buffer) }
    }

    #if HUB_ZSTD
    private static func readZstd(_ handle: FileHandle, chunkSize: Int, consume: (Data) -> Void) throws {
        guard let decoder = ZSTD_createDCtx() else { throw CocoaError(.fileReadUnknown) }
        defer { ZSTD_freeDCtx(decoder) }
        var output = Data(count: chunkSize)
        var remaining = 1
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: chunkSize) }), !chunk.isEmpty {
            try chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                var input = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: 0)
                var written: Int
                repeat {
                    written = output.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                        var decoded = ZSTD_outBuffer(dst: bytes.baseAddress, size: bytes.count, pos: 0)
                        remaining = ZSTD_decompressStream(decoder, &decoded, &input)
                        return decoded.pos
                    }
                    guard ZSTD_isError(remaining) == 0 else { throw CocoaError(.fileReadCorruptFile) }
                    if written > 0 { consume(output.prefix(written)) }
                } while input.pos < input.size || (written == chunkSize && remaining != 0)
            }
        }
        guard remaining == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }
    #endif

    private func date(_ raw: Any?) -> Date? {
        if let string = raw as? String { return fractional.date(from: string) ?? plain.date(from: string) }
        guard let value = raw as? NSNumber, value.doubleValue.isFinite, value.doubleValue > 0 else { return nil }
        let stamp = value.doubleValue
        return Date(timeIntervalSince1970: stamp >= 100_000_000_000 ? stamp / 1000 : stamp)
    }

    private static func object(_ value: Any?) -> Object { value as? Object ?? [:] }

    private static func optionalNumber(_ record: Object, _ key: String) -> Double? {
        guard let value = record[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite, value.doubleValue >= 0 else { return nil }
        return value.doubleValue
    }

    private static func number(_ record: Object, _ key: String) -> Double { optionalNumber(record, key) ?? 0 }

    private static func promptAndOutput(_ usage: Object) -> Double {
        optionalNumber(usage, "total_tokens") ?? (number(usage, "input_tokens") + number(usage, "output_tokens"))
    }

    private static func disjoint(_ usage: Object) -> HubModelUsageTokens {
        HubModelUsageTokens(input: number(usage, "input_tokens"), cacheRead: number(usage, "cache_read_input_tokens"),
                            cacheWrite: number(usage, "cache_creation_input_tokens"), output: number(usage, "output_tokens"))
    }

    private static func inclusive(input: Double, read: Double, write: Double, output: Double) -> HubModelUsageTokens {
        let cached = min(input, read)
        let written = min(input - cached, write)
        return HubModelUsageTokens(input: input - cached - written, cacheRead: cached, cacheWrite: written, output: output)
    }

    private struct Rates: Decodable {
        let rates: [String: Rate]
        let aliases: [String: String]

        struct Rate: Decodable {
            let input: Double
            let output: Double
            let cached: Double?
            let threshold: Double?
            let longInput: Double?
            let longOutput: Double?
            let longCached: Double?
        }

        static func load(from override: URL?) -> Self {
            guard let url = override ?? Bundle.main.resourceURL?.appendingPathComponent("worker/model-usage-rates.json"),
                  let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(Self.self, from: data) else {
                return Rates(rates: [:], aliases: [:])
            }
            return decoded
        }

        func estimate(provider: String, model raw: String, tokens: HubModelUsageTokens, requests: Int, tier: String?) -> Double? {
            guard tokens.total > 0 else { return nil }
            if provider == "ollama" { return 0 }
            guard tokens.unsplit == 0 else { return nil }
            let provider = provider == "openai" ? "codex" : (provider == "meta" ? "muse" : provider)
            let model = raw.lowercased()
            let key = "\(provider)/\(model)"
            let datedSuffix = model.count > 9 && model.suffix(9).first == "-" && model.suffix(8).allSatisfy(\.isNumber)
            let undated = datedSuffix ? "\(provider)/\(model.dropLast(9))" : key
            guard let rate = rates[aliases[key] ?? key] ?? rates[undated] ?? rates[model] else { return nil }
            let long = rate.threshold.map { tokens.prompt >= $0 } ?? false
            if long && requests != 1 { return nil }
            let input = long ? rate.longInput ?? rate.input : rate.input
            let output = long ? rate.longOutput ?? rate.output : rate.output
            let cached = long ? rate.longCached ?? rate.cached ?? input : rate.cached ?? input
            let multiplier: Double
            switch (provider, tier) {
            case ("claude", "fast") where model.hasPrefix("claude-opus-5-5"): multiplier = 2
            case (_, nil), (_, "auto"), (_, "default"), (_, "standard"): multiplier = 1
            default: return nil
            }
            return ((tokens.input + tokens.cacheWrite) * input + tokens.cacheRead * cached + tokens.output * output) * multiplier / 1_000_000
        }
    }
}
