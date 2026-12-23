import Foundation

/// Has the worker ask the signed-in plans what is left of them (plan_limits.py).
/// Each question starts that plan's own client for a second, so it is asked
/// only while the window shows: every ten minutes while requests are running
/// through the hub, hourly otherwise, and at once after a change of settings,
/// which may be another login. The worker spaces out each login.
@MainActor final class HubPlanLimits {
    static let shared = HubPlanLimits()

    private var root: URL?
    private var showing: () -> Bool = { false }
    private var run: ((Data) async throws -> Void)?
    /// When every login of a provider was last asked.
    private var asked: [String: Date] = [:]
    private var asking: Task<Bool, Never>?

    func connect(root: URL, showing: @escaping () -> Bool, run: @escaping (Data) async throws -> Void) {
        (self.root, self.showing, self.run) = (root, showing, run)
        HubModelUsageStore.askPlans = { [weak self] in await self?.ask(every: $0) ?? false }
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
            guard !due.isEmpty, let input = try? JSONEncoder().encode(["every": due.sorted()]) else { return false }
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
