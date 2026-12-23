import AppKit
import Darwin
import Foundation

enum ChatComputeError: LocalizedError, Equatable {
    case unavailable
    case invalidIdentifier
    case daemonStandby
    case timedOut
    case invalidResponse
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Local compute CLI (hub-compute) is not available."
        case .invalidIdentifier:
            return "Invalid compute job identifier."
        case .daemonStandby:
            return "The shared compute scheduler is in standby until a job is submitted."
        case .timedOut:
            return "Timed out waiting for the local compute scheduler."
        case .invalidResponse:
            return "Received an unreadable response from hub-compute."
        case .commandFailed(let message):
            return message.isEmpty ? "Compute command failed." : message
        }
    }
}

private extension KeyedDecodingContainer {
    func decodeLossyDouble(forKey key: Key) -> Double? {
        if let value = try? decodeIfPresent(Double.self, forKey: key) { return value }
        if let intVal = try? decodeIfPresent(Int.self, forKey: key) { return Double(intVal) }
        return nil
    }

    func decodeLossyInt(forKey key: Key) -> Int? {
        if let value = try? decodeIfPresent(Int.self, forKey: key) { return value }
        if let dblVal = try? decodeIfPresent(Double.self, forKey: key), dblVal.isFinite { return Int(dblVal.rounded()) }
        return nil
    }
}

struct ChatComputeResources: Decodable, Equatable {
    var cpuCount: Int?
    var cpuPercent: Double?
    var load1m: Double?
    var memoryTotalMB: Int?
    var memoryAvailableMB: Int?
    var memoryPressure: String
    var compressedMB: Int?
    var swapOutMBPerSec: Double?
    var thermal: String
    var gpuPercent: Double?
    var threadBudget: Int?
    var maxJobs: Int?
    var effectiveThreads: Int?
    var effectiveMaxJobs: Int?
    var limits: [String: Int]
    var adaptive: Bool
    var throttled: Bool
    var reasons: [String]

    private enum CodingKeys: String, CodingKey {
        case cpuCount = "cpu_count"
        case cpuPercent = "cpu_percent"
        case load1m = "load_1m"
        case memoryTotalMB = "memory_total_mb"
        case memoryAvailableMB = "memory_available_mb"
        case memoryPressure = "memory_pressure"
        case compressedMB = "compressed_mb"
        case swapOutMBPerSec = "swap_out_mb_s"
        case thermal
        case gpuPercent = "gpu_percent"
        case threadBudget = "thread_budget"
        case maxJobs = "max_jobs"
        case effectiveThreads = "effective_threads"
        case effectiveMaxJobs = "effective_max_jobs"
        case limits
        case adaptive
        case throttled
        case reasons
    }

    init(
        cpuCount: Int? = nil,
        cpuPercent: Double? = nil,
        load1m: Double? = nil,
        memoryTotalMB: Int? = nil,
        memoryAvailableMB: Int? = nil,
        memoryPressure: String = "unknown",
        compressedMB: Int? = nil,
        swapOutMBPerSec: Double? = nil,
        thermal: String = "unknown",
        gpuPercent: Double? = nil,
        threadBudget: Int? = nil,
        maxJobs: Int? = nil,
        effectiveThreads: Int? = nil,
        effectiveMaxJobs: Int? = nil,
        limits: [String: Int] = [:],
        adaptive: Bool = true,
        throttled: Bool = false,
        reasons: [String] = []
    ) {
        self.cpuCount = cpuCount
        self.cpuPercent = cpuPercent
        self.load1m = load1m
        self.memoryTotalMB = memoryTotalMB
        self.memoryAvailableMB = memoryAvailableMB
        self.memoryPressure = memoryPressure
        self.compressedMB = compressedMB
        self.swapOutMBPerSec = swapOutMBPerSec
        self.thermal = thermal
        self.gpuPercent = gpuPercent
        self.threadBudget = threadBudget
        self.maxJobs = maxJobs
        self.effectiveThreads = effectiveThreads
        self.effectiveMaxJobs = effectiveMaxJobs
        self.limits = limits
        self.adaptive = adaptive
        self.throttled = throttled
        self.reasons = reasons
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cpuCount = c.decodeLossyInt(forKey: .cpuCount)
        cpuPercent = c.decodeLossyDouble(forKey: .cpuPercent)
        load1m = c.decodeLossyDouble(forKey: .load1m)
        memoryTotalMB = c.decodeLossyInt(forKey: .memoryTotalMB)
        memoryAvailableMB = c.decodeLossyInt(forKey: .memoryAvailableMB)
        memoryPressure = (try? c.decodeIfPresent(String.self, forKey: .memoryPressure))?.lowercased() ?? "unknown"
        compressedMB = c.decodeLossyInt(forKey: .compressedMB)
        swapOutMBPerSec = c.decodeLossyDouble(forKey: .swapOutMBPerSec)
        thermal = (try? c.decodeIfPresent(String.self, forKey: .thermal))?.lowercased() ?? "unknown"
        gpuPercent = c.decodeLossyDouble(forKey: .gpuPercent)
        threadBudget = c.decodeLossyInt(forKey: .threadBudget)
        maxJobs = c.decodeLossyInt(forKey: .maxJobs)
        effectiveThreads = c.decodeLossyInt(forKey: .effectiveThreads)
        effectiveMaxJobs = c.decodeLossyInt(forKey: .effectiveMaxJobs)
        limits = (try? c.decodeIfPresent([String: Int].self, forKey: .limits)) ?? [:]
        adaptive = (try? c.decodeIfPresent(Bool.self, forKey: .adaptive)) ?? true
        throttled = (try? c.decodeIfPresent(Bool.self, forKey: .throttled)) ?? false
        reasons = (try? c.decodeIfPresent([String].self, forKey: .reasons)) ?? []
    }

    var memorySummaryText: String? {
        guard let total = memoryTotalMB, total > 0 else { return nil }
        let totalGB = Double(total) / 1024.0
        if let avail = memoryAvailableMB, avail >= 0 {
            let availGB = Double(avail) / 1024.0
            return String(format: "%.1f / %.0f GB avail", availGB, totalGB)
        }
        return String(format: "%.0f GB total", totalGB)
    }

    var budgetSummaryText: String? {
        var parts: [String] = []
        if let effT = effectiveThreads, let baseT = threadBudget {
            parts.append(effT == baseT ? "\(effT) threads" : "\(effT)/\(baseT) threads")
        } else if let effT = effectiveThreads ?? threadBudget {
            parts.append("\(effT) threads")
        }
        if let effJ = effectiveMaxJobs, let baseJ = maxJobs {
            parts.append(effJ == baseJ ? "max \(effJ) jobs" : "\(effJ)/\(baseJ) jobs")
        } else if let effJ = effectiveMaxJobs ?? maxJobs {
            parts.append("max \(effJ) jobs")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Lightweight native Mach telemetry used while the lazy daemon is in standby.
    static func localHostFallback() -> ChatComputeResources {
        let info = ProcessInfo.processInfo
        let cores = max(1, info.activeProcessorCount)
        let totalMB = Int(info.physicalMemory / (1024 * 1024))
        let thermalText: String
        switch info.thermalState {
        case .nominal: thermalText = "nominal"
        case .fair: thermalText = "fair"
        case .serious: thermalText = "serious"
        case .critical: thermalText = "critical"
        @unknown default: thermalText = "unknown"
        }

        var loadSample: Double = 0
        let load1m: Double? = getloadavg(&loadSample, 1) == 1 ? loadSample : nil

        var availMB: Int?
        var pressure = "unknown"
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let pageBytes = UInt64(vm_kernel_page_size)
            let availPages = UInt64(vmStats.free_count) + UInt64(vmStats.inactive_count) + UInt64(vmStats.purgeable_count)
            let computedMB = Int((availPages * pageBytes) / (1024 * 1024))
            availMB = computedMB
            if totalMB > 0 {
                let ratio = Double(computedMB) / Double(totalMB)
                pressure = ratio < 0.08 ? "critical" : (ratio < 0.18 ? "warning" : "normal")
            }
        }

        return ChatComputeResources(
            cpuCount: cores,
            cpuPercent: nil,
            load1m: load1m,
            memoryTotalMB: totalMB,
            memoryAvailableMB: availMB,
            memoryPressure: pressure,
            thermal: thermalText
        )
    }
}

struct ChatComputeJob: Decodable, Identifiable, Equatable {
    static let canonicalKindOrder: [String] = [
        "blender", "heavy", "render", "verify", "mesh", "texture", "build", "capture", "generic"
    ]

    var id: String
    var kind: String
    var label: String
    var cwd: String
    var status: String
    var submitted: Double?
    var started: Double?
    var ended: Double?
    var exitCode: Int?
    var threads: Int
    var pid: Int?
    var artifacts: [String]
    var error: String
    var reason: String?
    var foreground: Bool
    var timeout: Double?

    private enum CodingKeys: String, CodingKey {
        case id, kind, label, cwd, status, submitted, started, ended
        case exitCode = "exit_code"
        case threads, pid, artifacts, error, reason, foreground, timeout
    }

    init(
        id: String,
        kind: String,
        label: String = "",
        cwd: String = "",
        status: String,
        submitted: Double? = nil,
        started: Double? = nil,
        ended: Double? = nil,
        exitCode: Int? = nil,
        threads: Int = 1,
        pid: Int? = nil,
        artifacts: [String] = [],
        error: String = "",
        reason: String? = nil,
        foreground: Bool = false,
        timeout: Double? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.cwd = cwd
        self.status = status
        self.submitted = submitted
        self.started = started
        self.ended = ended
        self.exitCode = exitCode
        self.threads = max(1, threads)
        self.pid = pid
        self.artifacts = artifacts
        self.error = error
        self.reason = reason
        self.foreground = foreground
        self.timeout = timeout
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = ((try? c.decodeIfPresent(String.self, forKey: .kind)) ?? "generic").lowercased()
        label = (try? c.decodeIfPresent(String.self, forKey: .label)) ?? ""
        cwd = (try? c.decodeIfPresent(String.self, forKey: .cwd)) ?? ""
        status = ((try? c.decodeIfPresent(String.self, forKey: .status)) ?? "queued").lowercased()
        submitted = c.decodeLossyDouble(forKey: .submitted)
        started = c.decodeLossyDouble(forKey: .started)
        ended = c.decodeLossyDouble(forKey: .ended)
        exitCode = c.decodeLossyInt(forKey: .exitCode)
        threads = max(1, c.decodeLossyInt(forKey: .threads) ?? 1)
        pid = c.decodeLossyInt(forKey: .pid)
        artifacts = Array(((try? c.decodeIfPresent([String].self, forKey: .artifacts)) ?? []).prefix(32))
        error = (try? c.decodeIfPresent(String.self, forKey: .error)) ?? ""
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
        foreground = (try? c.decodeIfPresent(Bool.self, forKey: .foreground)) ?? false
        let rawTimeout = c.decodeLossyDouble(forKey: .timeout)
        timeout = (rawTimeout ?? 0) > 0 ? rawTimeout : nil
    }

    var isRunning: Bool { status == "running" || status == "cancelling" }
    var isQueued: Bool { status == "queued" }
    var isActive: Bool { isRunning || isQueued }
    var isFailed: Bool { ["failed", "timed_out", "interrupted"].contains(status) }
    var canCancel: Bool { status == "queued" || status == "running" }

    var displayTitle: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return String(trimmed.prefix(160)) }
        return "\(Self.kindTitle(kind)) · \(id.prefix(8))"
    }

    var statusLabel: String {
        switch status {
        case "queued": return "Queued"
        case "running": return "Running"
        case "cancelling": return "Cancelling…"
        case "succeeded": return "Completed"
        case "failed": return exitCode.map { "Failed (exit \($0))" } ?? "Failed"
        case "timed_out": return "Timed out"
        case "cancelled": return "Cancelled"
        case "interrupted": return "Interrupted"
        default: return status.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    func durationClock(now: Date = Date()) -> String? {
        let anchor: Double?
        let finish: Double
        if let started {
            anchor = started
            finish = ended ?? (isRunning ? now.timeIntervalSince1970 : started)
        } else if isQueued, let submitted {
            anchor = submitted
            finish = now.timeIntervalSince1970
        } else {
            anchor = nil
            finish = 0
        }
        guard let anchor, anchor > 0 else { return nil }
        let total = Int(max(0, min(finish - anchor, Double(Int.max / 4))))
        if total < 3600 {
            return String(format: "%02d:%02d", total / 60, total % 60)
        }
        return String(format: "%dh %02dm", total / 3600, (total / 60) % 60)
    }

    /// The words after `vv` in the label visual-verify gives its jobs: the
    /// command, then the asset or folder it looked at.
    private var checkLabel: (command: String, name: String)? {
        let words = label.split(separator: " ", maxSplits: 2).map(String.init)
        guard words.count >= 2, words[0] == "vv" else { return nil }
        return (words[1], words.count == 3 ? words[2] : words[1])
    }

    /// A visual-verify run, whichever class it was queued in (one that has to
    /// convert a file first takes a Blender slot).
    var isCheck: Bool { checkLabel != nil || kind == "verify" }
    var checkName: String { checkLabel.map { String($0.name.prefix(160)) } ?? displayTitle }
    var checkKind: String { (checkLabel?.command ?? "check").capitalized }

    /// Where this run writes its report: the output folder it declared.
    var reportURL: URL? {
        guard isCheck, let output = artifacts.first(where: { $0.hasPrefix("/") }) else { return nil }
        let folder = output.hasSuffix("/") ? String(output.dropLast()) : output
        return URL(fileURLWithPath: folder.hasSuffix("/report.json") ? folder : folder + "/report.json", isDirectory: false)
    }

    func belongsToWorkspace(_ workspace: String?) -> Bool {
        guard let ws = workspace, !ws.isEmpty, !cwd.isEmpty else { return false }
        let cleanWS = ws.hasSuffix("/") ? String(ws.dropLast()) : ws
        return cwd == cleanWS || cwd.hasPrefix(cleanWS + "/")
    }

    static func kindTitle(_ kind: String) -> String {
        switch kind.lowercased() {
        case "blender": return "Blender"
        case "heavy": return "Heavy Mesh"
        case "render": return "Rendering"
        case "verify": return "Verification"
        case "mesh": return "Mesh"
        case "texture": return "Textures"
        case "build": return "Build"
        case "capture": return "Capture"
        case "generic": return "Compute"
        default: return kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    static func kindIcon(_ kind: String) -> String {
        switch kind.lowercased() {
        case "blender": return "cube.transparent"
        case "heavy": return "scalemass"
        case "render": return "sparkles"
        case "verify": return "checkmark.shield"
        case "mesh": return "cube"
        case "texture": return "square.grid.2x2"
        case "build": return "hammer"
        case "capture": return "camera.aperture"
        default: return "cpu"
        }
    }

    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && !id.hasPrefix("-")
            && id.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil
    }
}

struct ChatComputeLog: Decodable, Equatable {
    var output: String
    var truncated: Bool
    var job: ChatComputeJob?

    private enum CodingKeys: String, CodingKey { case output, truncated, job }

    init(output: String, truncated: Bool = false, job: ChatComputeJob? = nil) {
        self.output = output
        self.truncated = truncated
        self.job = job
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        output = (try? c.decodeIfPresent(String.self, forKey: .output)) ?? ""
        truncated = (try? c.decodeIfPresent(Bool.self, forKey: .truncated)) ?? false
        job = try? c.decodeIfPresent(ChatComputeJob.self, forKey: .job)
    }
}

struct ChatComputeRunningGroup: Identifiable, Equatable {
    var kind: String
    var title: String
    var icon: String
    var jobs: [ChatComputeJob]
    var id: String { kind }
}

struct ChatComputeSnapshot: Equatable {
    var serviceRunning: Bool
    var paused: Bool
    var version: Int
    var daemonPID: Int?
    var resources: ChatComputeResources
    var hasDaemonResources: Bool
    var counts: [String: Int]
    var jobs: [ChatComputeJob]
    var standbyNote: String?

    static func standby(note: String? = nil, resources: ChatComputeResources = .localHostFallback()) -> ChatComputeSnapshot {
        ChatComputeSnapshot(
            serviceRunning: false,
            paused: false,
            version: 1,
            daemonPID: nil,
            resources: resources,
            hasDaemonResources: false,
            counts: [:],
            jobs: [],
            standbyNote: note
        )
    }

    var runningJobs: [ChatComputeJob] {
        jobs.filter(\.isRunning).sorted { ($0.started ?? $0.submitted ?? 0) < ($1.started ?? $1.submitted ?? 0) }
    }

    var queuedJobs: [ChatComputeJob] {
        jobs.filter(\.isQueued).sorted { ($0.submitted ?? 0) < ($1.submitted ?? 0) }
    }

    var terminalJobs: [ChatComputeJob] {
        jobs.filter { !$0.isActive }.sorted { ($0.ended ?? $0.submitted ?? 0) > ($1.ended ?? $1.submitted ?? 0) }
    }

    var runningGroups: [ChatComputeRunningGroup] {
        let active = runningJobs
        guard !active.isEmpty else { return [] }
        let grouped = Dictionary(grouping: active, by: \.kind)
        let extraKinds = grouped.keys.filter { !ChatComputeJob.canonicalKindOrder.contains($0) }.sorted()
        let orderedKinds = ChatComputeJob.canonicalKindOrder + extraKinds
        return orderedKinds.compactMap { kind in
            guard let list = grouped[kind], !list.isEmpty else { return nil }
            return ChatComputeRunningGroup(
                kind: kind,
                title: ChatComputeJob.kindTitle(kind),
                icon: ChatComputeJob.kindIcon(kind),
                jobs: list
            )
        }
    }

    var runningCount: Int {
        if !counts.isEmpty {
            return (counts["running"] ?? 0) + (counts["cancelling"] ?? 0)
        }
        return runningJobs.count
    }

    var queuedCount: Int {
        counts["queued"] ?? queuedJobs.count
    }

    var activeCount: Int { runningCount + queuedCount }

    func jobs(in workspace: String?) -> [ChatComputeJob] { jobs.filter { $0.belongsToWorkspace(workspace) } }

    var completedCount: Int {
        counts["succeeded"] ?? counts["completed"] ?? jobs.filter { $0.status == "succeeded" }.count
    }

    var failedCount: Int {
        if !counts.isEmpty {
            return (counts["failed"] ?? 0) + (counts["timed_out"] ?? 0) + (counts["interrupted"] ?? 0)
        }
        return jobs.filter(\.isFailed).count
    }

    var cancelledCount: Int {
        counts["cancelled"] ?? jobs.filter { $0.status == "cancelled" }.count
    }

    var cacheHits: Int? {
        counts["cache_hits"]
    }

    func updatingJob(_ updated: ChatComputeJob) -> ChatComputeSnapshot {
        var copy = self
        if let index = copy.jobs.firstIndex(where: { $0.id == updated.id }) {
            copy.jobs[index] = updated
        } else {
            copy.jobs.insert(updated, at: 0)
        }
        // Recompute live counts from known jobs if counts existed
        if !copy.counts.isEmpty {
            var recomputed: [String: Int] = [:]
            if let hits = copy.counts["cache_hits"] { recomputed["cache_hits"] = hits }
            for j in copy.jobs { recomputed[j.status, default: 0] += 1 }
            copy.counts = recomputed
        }
        return copy
    }
}

extension ChatComputeSnapshot: Decodable {
    private enum CodingKeys: String, CodingKey {
        case running, paused, version
        case daemonPID = "daemon_pid"
        case resources, counts, jobs, error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let explicitRunning = try? c.decodeIfPresent(Bool.self, forKey: .running)
        if explicitRunning == false {
            let err = try? c.decodeIfPresent(String.self, forKey: .error)
            self = .standby(note: err)
            return
        }
        serviceRunning = true
        paused = (try? c.decodeIfPresent(Bool.self, forKey: .paused)) ?? false
        version = c.decodeLossyInt(forKey: .version) ?? 1
        daemonPID = c.decodeLossyInt(forKey: .daemonPID)
        if let decodedResources = try? c.decodeIfPresent(ChatComputeResources.self, forKey: .resources) {
            resources = decodedResources
            hasDaemonResources = true
        } else {
            resources = .localHostFallback()
            hasDaemonResources = false
        }
        counts = (try? c.decodeIfPresent([String: Int].self, forKey: .counts)) ?? [:]
        jobs = (try? c.decodeIfPresent([ChatComputeJob].self, forKey: .jobs)) ?? []
        standbyNote = nil
    }
}

/// The scheduler's own history file. It stops itself after 15 idle minutes and
/// then answers nothing, so finished jobs are read from here; the file is
/// replaced whole at every change, which also makes it cheap to watch.
struct ChatComputeSavedJobs: Decodable, Equatable {
    var version: Int
    var paused: Bool
    var jobs: [ChatComputeJob]
    var changed = Date.distantPast
    private enum CodingKeys: String, CodingKey { case version, paused, jobs }

    static let maxBytes = 4 << 20

    static var file: URL {
        let home = ProcessInfo.processInfo.environment["HUB_COMPUTE_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            ?? NSHomeDirectory() + "/.local/state/provider-hub/compute"
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("jobs.json", isDirectory: false)
    }

    /// Nil when there is no history, it can't be read, or it is still the one from `known`.
    static func read(_ file: URL = file, unless known: Date? = nil) -> ChatComputeSavedJobs? {
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes else { return nil }
        let changed = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        guard changed != known, let data = try? handle.read(upToCount: maxBytes),
              var saved = try? JSONDecoder().decode(Self.self, from: data), saved.version == 1 else { return nil }
        saved.changed = changed
        return saved
    }

    /// With no scheduler running, a job saved as active died with it.
    var settled: [ChatComputeJob] {
        jobs.map { job in
            guard job.isActive else { return job }
            var job = job
            job.status = "interrupted"; job.pid = nil; job.reason = nil
            job.ended = job.ended ?? job.started ?? job.submitted
            return job
        }
    }
}

actor ChatComputeClient {
    struct CommandOutput: Sendable {
        var exitCode: Int32
        var stdout: Data
        var stderr: Data
    }

    typealias Runner = @Sendable ([String]) async throws -> CommandOutput

    static let shared = ChatComputeClient()
    static let maxOutputBytes = 512 * 1024

    private let runner: Runner
    private let history: URL

    init(history: URL = ChatComputeSavedJobs.file, runner: Runner? = nil) {
        self.history = history
        self.runner = runner ?? { args in
            try await Self.runDefaultProcess(arguments: args, timeout: 5.0)
        }
    }

    func fetchJobs() async throws -> ChatComputeSnapshot {
        let out = try await runner(["jobs", "--json"])
        if out.exitCode == 3 {
            var snap = (try? JSONDecoder().decode(ChatComputeSnapshot.self, from: out.stdout)) ?? .standby()
            if !snap.serviceRunning, let saved = savedJobs() {
                snap.jobs = saved.settled
                snap.paused = saved.paused
            }
            return snap
        }
        guard out.exitCode == 0 else {
            throw Self.parseFailure(stdout: out.stdout, stderr: out.stderr)
        }
        guard let snapshot = try? JSONDecoder().decode(ChatComputeSnapshot.self, from: out.stdout) else {
            throw ChatComputeError.invalidResponse
        }
        return snapshot
    }

    func savedJobs(unless known: Date? = nil) -> ChatComputeSavedJobs? {
        ChatComputeSavedJobs.read(history, unless: known)
    }

    func setPaused(_ pause: Bool) async throws -> ChatComputeSnapshot {
        let cmd = pause ? "pause" : "resume"
        let out = try await runner([cmd, "--json"])
        if out.exitCode == 3 {
            throw ChatComputeError.daemonStandby
        }
        guard out.exitCode == 0 else {
            throw Self.parseFailure(stdout: out.stdout, stderr: out.stderr)
        }
        // Full daemon reply returns {paused, resources, counts, jobs, version}.
        // If a minimal reply omits jobs/resources, refresh immediately.
        if let rawObj = (try? JSONSerialization.jsonObject(with: out.stdout)) as? [String: Any],
           rawObj["jobs"] != nil || rawObj["resources"] != nil,
           let snapshot = try? JSONDecoder().decode(ChatComputeSnapshot.self, from: out.stdout) {
            return snapshot
        }
        var refreshed = try await fetchJobs()
        refreshed.paused = pause
        return refreshed
    }

    func cancel(jobID: String) async throws -> ChatComputeJob {
        guard ChatComputeJob.isValidID(jobID) else { throw ChatComputeError.invalidIdentifier }
        let out = try await runner(["cancel", jobID, "--json"])
        if out.exitCode == 3 { throw ChatComputeError.daemonStandby }
        guard out.exitCode == 0 else {
            throw Self.parseFailure(stdout: out.stdout, stderr: out.stderr)
        }
        struct Envelope: Decodable { let job: ChatComputeJob }
        if let wrapped = try? JSONDecoder().decode(Envelope.self, from: out.stdout) {
            return wrapped.job
        }
        if let direct = try? JSONDecoder().decode(ChatComputeJob.self, from: out.stdout) {
            return direct
        }
        throw ChatComputeError.invalidResponse
    }

    func fetchLog(jobID: String, limit: Int = 16_384) async throws -> ChatComputeLog {
        guard ChatComputeJob.isValidID(jobID) else { throw ChatComputeError.invalidIdentifier }
        let bounded = max(256, min(limit, 65_536))
        let out = try await runner(["log", jobID, "--limit", String(bounded), "--json"])
        if out.exitCode == 3 { throw ChatComputeError.daemonStandby }
        guard out.exitCode == 0 else {
            throw Self.parseFailure(stdout: out.stdout, stderr: out.stderr)
        }
        guard let log = try? JSONDecoder().decode(ChatComputeLog.self, from: out.stdout) else {
            throw ChatComputeError.invalidResponse
        }
        return log
    }

    private static func parseFailure(stdout: Data, stderr: Data) -> ChatComputeError {
        for blob in [stdout, stderr] where !blob.isEmpty {
            if let dict = (try? JSONSerialization.jsonObject(with: blob)) as? [String: Any],
               let err = dict["error"] as? String, !err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .commandFailed(String(err.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)))
            }
        }
        let errText = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !errText.isEmpty {
            return .commandFailed(String(errText.prefix(300)))
        }
        let outText = String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return .commandFailed(String(outText.prefix(300)))
    }

    private static func resolveInvocation(arguments: [String]) throws -> (executable: String, arguments: [String], environment: [String: String]) {
        var env = ProcessInfo.processInfo.environment
        // Never allow bytecode writes inside a signed Provider Hub.app bundle.
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONNOUSERSITE"] = "1"
        env.removeValue(forKey: "PYTHONHOME")
        env.removeValue(forKey: "PYTHONPATH")

        let fm = FileManager.default
        if let explicit = env["HUB_COMPUTE_BIN"], !explicit.isEmpty, fm.isExecutableFile(atPath: explicit) {
            return (explicit, arguments, env)
        }

        if let bundledLauncher = Bundle.main.resourceURL?.appendingPathComponent("scripts/hub-compute").path,
           fm.isReadableFile(atPath: bundledLauncher),
           let python = findPython() {
            return (python, ["-I", "-B", bundledLauncher] + arguments, env)
        }

        if let bundledScript = Bundle.main.resourceURL?.appendingPathComponent("worker/hub_compute.py").path,
           fm.isReadableFile(atPath: bundledScript),
           let python = findPython() {
            return (python, ["-E", "-s", "-B", bundledScript] + arguments, env)
        }

        let installedCandidates = [
            NSHomeDirectory() + "/.local/bin/hub-compute",
            "/opt/homebrew/bin/hub-compute",
            "/usr/local/bin/hub-compute"
        ]
        if let cli = installedCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            return (cli, arguments, env)
        }

        let devLauncher = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("scripts/hub-compute").path
        if fm.isReadableFile(atPath: devLauncher), let python = findPython() {
            return (python, ["-I", "-B", devLauncher] + arguments, env)
        }

        let devScript = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Source/hub_compute.py").path
        if fm.isReadableFile(atPath: devScript), let python = findPython() {
            return (python, ["-E", "-s", "-B", devScript] + arguments, env)
        }

        throw ChatComputeError.unavailable
    }

    private static func findPython() -> String? {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("python/bin/python3").path,
           fm.isExecutableFile(atPath: bundled) {
            return bundled
        }
        let candidates = [
            NSHomeDirectory() + "/.local/share/uv/tools/mistral-vibe/bin/python3",
            "/opt/homebrew/bin/python3.13",
            "/opt/homebrew/bin/python3.12",
            "/opt/homebrew/bin/python3.11",
            "/usr/local/bin/python3.13",
            "/usr/local/bin/python3.12",
            "/usr/local/bin/python3.11",
            "/usr/bin/python3"
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private static func runDefaultProcess(arguments: [String], timeout: TimeInterval) async throws -> CommandOutput {
        let resolved = try resolveInvocation(arguments: arguments)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: resolved.executable)
                process.arguments = resolved.arguments
                process.environment = resolved.environment
                process.standardInput = FileHandle.nullDevice

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ChatComputeError.unavailable)
                    return
                }

                let group = DispatchGroup()
                var outData = Data()
                var errData = Data()

                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    outData = Self.readBounded(outPipe.fileHandleForReading, limit: maxOutputBytes)
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    errData = Self.readBounded(errPipe.fileHandleForReading, limit: maxOutputBytes)
                    group.leave()
                }

                let lock = NSLock()
                var didTimeout = false
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    lock.lock()
                    didTimeout = true
                    lock.unlock()
                    if process.isRunning {
                        process.terminate()
                        let pid = process.processIdentifier
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                            if process.isRunning && pid > 0 { _ = kill(pid, SIGKILL) }
                        }
                    }
                }
                timer.resume()

                process.waitUntilExit()
                timer.cancel()
                group.wait()

                lock.lock()
                let timedOut = didTimeout
                lock.unlock()

                if timedOut {
                    continuation.resume(throwing: ChatComputeError.timedOut)
                } else {
                    continuation.resume(returning: CommandOutput(
                        exitCode: process.terminationStatus,
                        stdout: outData,
                        stderr: errData
                    ))
                }
            }
        }
    }

    private static func readBounded(_ handle: FileHandle, limit: Int) -> Data {
        var buffer = Data()
        while buffer.count < limit {
            let remaining = limit - buffer.count
            let chunk = (try? handle.read(upToCount: min(16_384, remaining))) ?? Data()
            if chunk.isEmpty { break }
            buffer.append(chunk)
        }
        // Drain any excess so the child never blocks on SIGPIPE/pipe full.
        while let extra = try? handle.read(upToCount: 32_768), !extra.isEmpty {}
        return buffer
    }
}

@MainActor final class ChatComputeModel: ObservableObject {
    @Published private(set) var snapshot: ChatComputeSnapshot?
    @Published private(set) var loading = false
    @Published private(set) var notice = ""
    @Published private(set) var cliAvailable = true
    @Published private(set) var logs: [String: ChatComputeLog] = [:]
    @Published private(set) var loadingLogs: Set<String> = []
    @Published private(set) var pendingJobs: Set<String> = []
    @Published private(set) var pausePending = false

    private let client: ChatComputeClient
    private var refreshInFlight = false
    private var seenHistory: Date?

    init(client: ChatComputeClient = .shared) {
        self.client = client
    }

    var activeJobCount: Int { snapshot?.activeCount ?? 0 }

    /// One tick of the inspector's watch, whichever tab is open. While nothing
    /// runs it only checks the history file's date, so the tab and its badge
    /// follow jobs from any app without starting a process each time.
    func observe() async {
        if activeJobCount > 0 { await refresh(); return }
        guard let saved = await client.savedJobs(unless: seenHistory) else { return }
        seenHistory = saved.changed
        if saved.jobs.contains(where: \.isActive) { await refresh(); return }
        var next = snapshot ?? .standby()
        next.jobs = saved.jobs; next.counts = [:]; next.paused = saved.paused
        snapshot = next
    }

    func refresh(userInitiated: Bool = false) async {
        guard !refreshInFlight else { return }
        refreshInFlight = true
        if snapshot == nil || userInitiated { loading = true }
        defer {
            refreshInFlight = false
            loading = false
        }
        do {
            let next = try await client.fetchJobs()
            snapshot = next
            cliAvailable = true
            notice = ""
        } catch ChatComputeError.unavailable {
            // Keep live local hardware telemetry visible even before hub-compute is installed.
            if snapshot == nil {
                snapshot = .standby(note: ChatComputeError.unavailable.localizedDescription)
            }
            cliAvailable = false
            notice = ChatComputeError.unavailable.localizedDescription
        } catch {
            notice = error.localizedDescription
        }
    }

    func togglePause() async {
        guard !pausePending, cliAvailable else { return }
        let target = !(snapshot?.paused ?? false)
        pausePending = true
        defer { pausePending = false }
        do {
            let updated = try await client.setPaused(target)
            snapshot = updated
            notice = ""
        } catch {
            notice = error.localizedDescription
        }
    }

    func cancel(jobID: String) async {
        guard !pendingJobs.contains(jobID) else { return }
        pendingJobs.insert(jobID)
        defer { pendingJobs.remove(jobID) }
        do {
            let updated = try await client.cancel(jobID: jobID)
            if let current = snapshot {
                snapshot = current.updatingJob(updated)
            }
            notice = ""
            await refresh()
        } catch {
            notice = error.localizedDescription
        }
    }

    func loadLog(jobID: String) async {
        guard !loadingLogs.contains(jobID) else { return }
        loadingLogs.insert(jobID)
        defer { loadingLogs.remove(jobID) }
        do {
            let log = try await client.fetchLog(jobID: jobID)
            logs[jobID] = log
            if let job = log.job, let current = snapshot {
                snapshot = current.updatingJob(job)
            }
        } catch ChatComputeError.daemonStandby {
            // Output lives in the scheduler's memory, so it went when it stopped.
            logs[jobID] = ChatComputeLog(output: "")
        } catch {
            logs[jobID] = ChatComputeLog(output: "(\(error.localizedDescription))", truncated: false, job: nil)
        }
    }
}
