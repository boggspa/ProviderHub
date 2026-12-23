import AppKit
import SwiftUI
import Security

private let bridgeOrange = Color(red: 1.0, green: 0.43, blue: 0.18)
let slots: [(id: String, label: String)] = [
    ("claude-fable-5", "Fable 5"), ("claude-opus-5", "Opus 5"),
    ("claude-sonnet-5", "Sonnet 5"), ("claude-haiku-4-5", "Haiku 4.5"), ("claude-sonnet-4-6", "Sonnet 4.6")
]
/// Family tier behind each slot; seeds a curated catalogue from the mappings.
let slotTiers: [String: String] = ["claude-fable-5": "fable", "claude-opus-5": "opus", "claude-sonnet-5": "sonnet",
                                   "claude-haiku-4-5": "haiku", "claude-sonnet-4-6": "sonnet"]
let claudeTiers: [(id: String, label: String, model: String)] = [
    ("fable", "Fable", "claude-fable-5"), ("opus", "Opus", "claude-opus-5"),
    ("sonnet", "Sonnet", "claude-sonnet-5"), ("haiku", "Haiku", "claude-haiku-4-5")
]

struct ActivityEntry: Identifiable {
    let id = UUID()
    var time: String
    var event: String
    var model: String
    var status: Int?
    var usage: HubTokenUsage? = nil
    var credentialMode: String? = nil
    var surface: String? = nil
    var sourceSummary: String {
        let source: String
        switch credentialMode {
        case "keychain", "environment", "vibe": source = "API key"
        case "cli": source = "Installed CLI"
        default: source = "Source not recorded"
        }
        let client: String
        switch surface {
        case "chat": client = "Chat"
        case "responses": client = "Codex / ChatGPT"
        case "messages": client = "Messages / Claude Desktop"
        default: client = ""
        }
        return [source, client].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

enum Page: String, CaseIterable, Identifiable {
    case connection = "Providers", models = "Models", config = "Config", activity = "Activity"
    var id: String { rawValue }
    var icon: String {
        switch self { case .connection: return "point.3.connected.trianglepath.dotted"; case .models: return "square.stack.3d.up"; case .config: return "slider.horizontal.3"; case .activity: return "waveform.path" }
    }
}

struct WorkerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class BridgeModel: ObservableObject {
    @Published var page: Page = .connection
    @Published var settings = RouteSettings()
    @Published var savedSettings = RouteSettings()
    @Published var busy = false
    @Published var gatewayState = "Stopped"
    @Published var credentialSource = "Checking provider setup…"
    @Published var credentialFound = false
    @Published var vibeAlias = ""
    @Published var vibeModel = "mistral-vibe-cli-latest"
    @Published var vibeConfigured: [String] = []
    @Published var availableModels: [ModelEntry] = []
    @Published var friendlyNames: [String: String] = [:]
    @Published var catalogueSummary = "Loading provider models…"
    @Published var catalogueRefreshing = false
    @Published var catalogueNotice = ""
    @Published var providerRefreshIssues: [String: String] = [:]
    /// Last sign-in probe per CLI provider: the default login, then each extra account.
    @Published var cliAccountStates: [String: [CliAccountState]] = [:]
    @Published var cliAccountsChecking: Set<String> = []
    @Published var keyAccountStates: [String: [KeyAccountState]] = [:]
    @Published var keyAccountsChecking: Set<String> = []
    var catalogueRefreshTask: Task<Void, Never>?
    @Published var claudeInstalled = false
    @Published var claudeRunning = false
    /// The codex-accent helper holding the DevTools pipe into a Codex session
    /// launched with the power-slider colour switch on.
    var codexAccentProcess: Process?
    var vibeAccentProcess: Process?
    var antigravityAccentProcess: Process?
    /// The helper's stdin, carrying the quick-composer panel's commands.
    var codexAccentInput: Pipe?
    /// The floating recent-chat composer (QuickComposerPanel.swift).
    let quickPanel = QuickPanelModel()
    var onGatewayStarted: (() -> Void)?
    /// Chat is open in the window's Code half (AppDelegate.chatOpen).
    @Published var chatWindowOpen = false
    @Published var chatWorking = false
    /// ChatModel.hasActiveWork, also refreshed on a Chat surface change, so
    /// the launch and auto-stop paths see work left running in another chat.
    @Published var chatHasActiveWork = false
    @Published var profileActive = false
    @Published var recoveryNeeded = false
    @Published var codexModels: [CodexModelOption] = []
    @Published var codexAppPath: String?
    @Published var codexRunning = false
    @Published var codexProfileActive = false
    @Published var codexRecoveryNeeded = false
    var observedOwnedCodex = false
    var codexLaunchTime = Date.distantPast
    @Published var vibeAppPath: String?
    @Published var vibeRunning = false
    @Published var vibeProfileActive = false
    @Published var vibeRecoveryNeeded = false
    var observedOwnedVibe = false
    var vibeLaunchTime = Date.distantPast
    @Published var antigravityAppPath: String?
    @Published var antigravityRunning = false
    @Published var antigravityProfileActive = false
    @Published var antigravityRecoveryNeeded = false
    var observedOwnedAntigravity = false
    var antigravityLaunchTime = Date.distantPast
    @Published var activeRequests = 0
    @Published var completed = 0
    @Published var failures = 0
    @Published var inputTokens = 0
    @Published var outputTokens = 0
    @Published var activity: [ActivityEntry] = []
    @Published var notice = ""
    @Published var noticeIsError = false
    /// A launch that went ahead but left something out; the banner shows it
    /// and the menu bar launchers open the window so it is not missed.
    @Published var noticeIsWarning = false
    @Published var secretDraft = ""
    @Published var selectedProvider = "mistral"
    @Published var providerDefinitions: [ProviderDefinition] = []
    @Published var providerStates: [String: ProviderState] = [:]
    @Published var providerSummaries: [String: ProviderSummary] = [:]
    @Published var showRoutingIDs = false
    @Published var runtimeFound = true
    @Published var devinSessions: [DevinSessionSummary] = []
    @Published var devinModes: [DevinModeOption] = []
    @Published var devinOrganizations: [DevinOrganizationOption] = []
    @Published var devinOrgId = ""
    @Published var devinSessionTask = ""
    @Published var devinSessionMode = "normal"
    @Published var devinLoading = false
    @Published var devinError = ""
    @Published var devinNotice = ""
    var gatewayProcess: Process?
    var gatewayDetached = false
    var gatewayBuildMismatch = false
    var parentPipe: Pipe?
    var processBuffer = Data()
    private var gatewayWaiters: [CheckedContinuation<Void, Error>] = []
    private var gatewayStartupDeadline: Task<Void, Never>?
    // All workers put their own bytecode outside the signed app. A single
    // background pass cleans up any caches left by earlier versions.
    private lazy var workerPreparation = {
        let path = helper.path
        return Task.detached(priority: .userInitiated) { Self.scrubWorkerCaches(helper: path) }
    }()
    var pollTimer: Timer?
    private var pollIntervalCurrent: TimeInterval = 0
    private var idleStatusSynced = false
    private var checkedClaudeMetaOnce = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var deferredCatalogueRefreshTask: Task<Void, Never>?
    private var polling = false
    var checkingStatus = false
    var finishingSession = false
    var hasObservedOwnedClaude = false
    var lastLaunchTime = Date.distantPast
    let root: URL
    let helper: URL
    var python: String?
    var shuttingDown = false

    init() {
        let stateName = Bundle.main.object(forInfoDictionaryKey: "BridgeStateName") as? String ?? hubName
        root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/" + stateName, isDirectory: true)
        helper = Bundle.main.resourceURL!.appendingPathComponent("worker/gateway.py")
        python = Self.findPython()
        runtimeFound = python != nil
        installWorkspaceObservers()
        reschedulePollTimer()
        Task { await reconnect(recover: true) }
    }

    nonisolated private static let managedDesktopBundleIDs: Set<String> = [
        "com.anthropic.claudefordesktop",
        "com.openai.codex",
        "ai.mistral.lechat.desktop",
        "com.google.antigravity",
    ]

    private func installWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ]
        workspaceObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                guard let bundleID, Self.managedDesktopBundleIDs.contains(bundleID) else { return }
                Task { @MainActor in
                    self?.idleStatusSynced = false
                    await self?.poll()
                }
            }
        }
    }

    /// True while active requests, Chat work, or owned desktop sessions require 2-second tracking.
    var needsFastPoll: Bool {
        activeRequests > 0 || busy || chatWorking || chatHasActiveWork || finishingSession
            || profileActive || recoveryNeeded
            || codexProfileActive || codexRecoveryNeeded
            || vibeProfileActive || vibeRecoveryNeeded
            || antigravityProfileActive || antigravityRecoveryNeeded
    }

    func reschedulePollTimer() {
        guard !shuttingDown else {
            pollTimer?.invalidate(); pollTimer = nil; pollIntervalCurrent = 0
            return
        }
        let target: TimeInterval = needsFastPoll ? 2.0 : 15.0
        guard pollTimer == nil || pollIntervalCurrent != target else { return }
        pollTimer?.invalidate()
        pollIntervalCurrent = target
        let timer = Timer.scheduledTimer(withTimeInterval: target, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.poll() }
        }
        timer.tolerance = target >= 10 ? 2.0 : 0.25
        pollTimer = timer
    }

    /// Wake fast polling when Chat work, gateway state, or desktop launches transition.
    func noteActivityChange() {
        idleStatusSynced = false
        reschedulePollTimer()
    }

    var running: Bool { gatewayState == "Ready" }
    var changed: Bool { settings != savedSettings }

    func omitSystem(for slot: String) -> Binding<Bool> {
        Binding(
            get: { self.settings.mapping_options[slot]?.omit_system ?? false },
            set: { self.setMappingOmit(slot, omitSystem: $0) }
        )
    }
    func omitTools(for slot: String) -> Binding<Bool> {
        Binding(
            get: { self.settings.mapping_options[slot]?.omit_tools ?? false },
            set: { self.setMappingOmit(slot, omitTools: $0) }
        )
    }
    private func setMappingOmit(_ slot: String, omitSystem: Bool? = nil, omitTools: Bool? = nil) {
        var options = settings.mapping_options[slot] ?? MappingOptions()
        if let omitSystem { options.omit_system = omitSystem }
        if let omitTools { options.omit_tools = omitTools }
        storeMappingOptions(slot, options)
    }
    // MARK: Curated Claude catalogue (replaces the slot mappings while set)

    /// Read legacy mappings without changing a running profile. The first edit
    /// materializes the effective list, including its compaction thresholds.
    var claudeCatalogue: [ClaudeCatalogueEntry] {
        if let curated = settings.claude_catalogue { return curated }
        let seed = seedClaudeCatalogue(mappings: settings.mappings, options: settings.mapping_options)
        if !seed.isEmpty { return seed }
        if let first = availableModels.first(where: { $0.tools ?? true }) {
            return [ClaudeCatalogueEntry(route: first.id, tier: "fable", tier_default: true)]
        }
        return []
    }

    func isClaudeTierDefault(_ entry: ClaudeCatalogueEntry) -> Bool {
        let members = claudeCatalogue.filter { $0.tier == entry.tier }
        let chosen = members.first { $0.tier_default == true } ?? members.first
        return chosen?.route == entry.route
    }

    func makeClaudeTierDefault(_ route: String) {
        var list = claudeCatalogue
        guard let tier = list.first(where: { $0.route == route })?.tier else { return }
        for index in list.indices where list[index].tier == tier { list[index].tier_default = list[index].route == route }
        settings.claude_catalogue = list
    }

    func claudeTier(for route: String) -> Binding<String> {
        Binding(
            get: { self.claudeCatalogue.first { $0.route == route }?.tier ?? "sonnet" },
            set: { tier in
                var list = self.claudeCatalogue
                guard let index = list.firstIndex(where: { $0.route == route }) else { return }
                list[index].tier = tier
                list[index].tier_default = !list.contains { $0.tier == tier && $0.route != route && $0.tier_default == true }
                self.settings.claude_catalogue = list
            }
        )
    }

    func addClaudeRoute(_ route: String, tier: String = "sonnet") {
        var list = claudeCatalogue
        guard !list.contains(where: { $0.route == route }) else { return }
        list.append(ClaudeCatalogueEntry(route: route, tier: tier, tier_default: !list.contains { $0.tier == tier && $0.tier_default == true }))
        settings.claude_catalogue = list
    }

    func addAllClaudeRoutes() {
        for entry in availableModels where entry.tools ?? true { addClaudeRoute(entry.id) }
    }

    func removeClaudeRoute(_ route: String) {
        var list = claudeCatalogue
        guard list.count > 1 else { return }
        list.removeAll { $0.route == route }
        settings.claude_catalogue = list
    }

    func claudeCompactLimit(for route: String) -> Binding<String> {
        Binding(
            get: { self.claudeCatalogue.first { $0.route == route }?.compact_limit.map(String.init) ?? "" },
            set: { text in
                var list = self.claudeCatalogue
                guard let index = list.firstIndex(where: { $0.route == route }) else { return }
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { list[index].compact_limit = nil }
                else if let value = Int(trimmed), 1...15000000 ~= value { list[index].compact_limit = value }
                else { return }
                self.settings.claude_catalogue = list
            }
        )
    }

    /// An approximation of the id Claude sees for a row, for the technical-ID
    /// display only. It is NOT a mirror of hub_config.claude_row_id and has
    /// not been one since the worker began defusing third-party family names
    /// out of the slug: this builds the tier's model id as the prefix, where
    /// the worker builds one ladder prefix for every row, and it splits any
    /// "a/b" as provider/model where the worker only splits known providers.
    /// Routing never reads this value. Port the worker's rules here before
    /// trusting it for anything but a rough label.
    func claudeRowID(_ entry: ClaudeCatalogueEntry) -> String {
        func slug(_ text: String) -> String {
            var out = ""; var dash = false
            for character in text.lowercased() {
                if character.isASCII, character.isLetter || character.isNumber { out.append(character); dash = false }
                else if !dash { out.append("-"); dash = true }
            }
            return out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        }
        let base = claudeTiers.first { $0.id == entry.tier }?.model ?? "claude-sonnet-5"
        let parts = entry.route.split(separator: "/", maxSplits: 1).map(String.init)
        let provider = slug(parts.count > 1 ? parts[0] : "mistral")
        let modelPart = slug(parts.count > 1 ? parts[1] : (parts.first ?? ""))
        return base + "-" + (modelPart.hasPrefix(provider + "-") ? modelPart : provider + "-" + modelPart)
    }

    func compactLimit(for slot: String) -> Binding<String> {
        Binding(
            get: {
                if let limit = self.settings.mapping_options[slot]?.compact_limit { return String(limit) }
                return ""
            },
            set: { self.setMappingCompactLimit(slot, $0) }
        )
    }
    private func setMappingCompactLimit(_ slot: String, _ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        var options = settings.mapping_options[slot] ?? MappingOptions()
        if trimmed.isEmpty {
            options.compact_limit = nil
        } else if let value = Int(trimmed), 1...15000000 ~= value {
            options.compact_limit = value
        } else {
            return
        }
        storeMappingOptions(slot, options)
    }
    private func storeMappingOptions(_ slot: String, _ options: MappingOptions) {
        if options.omit_system || options.omit_tools || options.compact_limit != nil {
            settings.mapping_options[slot] = options
        } else {
            settings.mapping_options.removeValue(forKey: slot)
        }
    }

    /// The gateway's own lease when the Ollama connection names none.
    /// Kept equal to ollama_lifecycle.DEFAULT_LEASE_SECONDS so the picker
    /// shows the seconds the worker will actually use.
    static let defaultIdleUnloadSeconds = 300

    /// Seconds an Ollama model stays resident after the turn that used it.
    /// Reading falls back to the gateway default rather than to an empty
    /// selection, because a connection without the key is not unset — it
    /// is that default.
    var ollamaIdleUnload: Binding<Int> {
        Binding(
            get: { self.settings.providers["ollama"]?.idle_unload_seconds ?? Self.defaultIdleUnloadSeconds },
            set: { self.settings.providers["ollama"]?.idle_unload_seconds = $0 }
        )
    }

    var routeOptions: [String] {
        let known = Set(availableModels.flatMap { ($0.aliases ?? []) + [$0.id] })
        let extra = Set(settings.mappings.values.filter { !known.contains($0) })
        return Array(Set(availableModels.map(\.id))).sorted { modelLabel($0) < modelLabel($1) } + extra.sorted()
    }
    var endpoint: String { "http://127.0.0.1:\(savedSettings.port)" }

    func modelLabel(_ identifier: String) -> String {
        let entry = modelEntry(identifier)
        let name = friendlyNames[identifier] ?? entry?.display_name ?? identifier
        guard let provider = entry?.provider_id, let definition = providerDefinitions.first(where: { $0.id == provider }) else { return name }
        let brand = entry?.presentation?.displayProvider ?? definition.presentation.displayProvider
        let account = definition.presentation.displayProvider
        return name + " · " + (brand == account ? account : brand + " via " + account)
    }

    func modelEntry(_ identifier: String) -> ModelEntry? {
        availableModels.first { $0.id == identifier || ($0.aliases ?? []).contains(identifier) }
    }

    func modelFacts(_ identifier: String) -> String {
        guard let entry = modelEntry(identifier) else { return "Metadata missing · refresh this provider" }
        let state: String
        switch entry.inference_status {
        case "responded": state = "Previously responded"
        case "quota_limited": state = "Quota or rate limited"
        case "unavailable": state = "Rejected by provider"
        default: state = entry.discovery_source?.contains("documentation") == true ? "Documented · not tested" : "Advertised · not tested"
        }
        let context = entry.context.map { "\($0.formatted()) tokens" } ?? "Provider-managed context"
        return "\(context) · \(state)"
    }

    func readCatalogue(_ object: [String: Any], modelsKey: String) {
        readCodexState(object)
        readVibeState(object)
        readAntigravityState(object)
        func decode<T: Decodable>(_ type: T.Type, _ raw: Any?) -> T? {
            guard let raw, let data = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }
        if let models = decode([ModelEntry].self, object[modelsKey]) { availableModels = models }
        if let definitions = decode([ProviderDefinition].self, object["provider_definitions"]) { providerDefinitions = definitions }
        if let states = decode([String: ProviderState].self, object["provider_states"]) { providerStates = states }
        friendlyNames = object["friendly_names"] as? [String: String] ?? friendlyNames
        if let summary = object["catalog_summary"] as? [String: Any] {
            providerSummaries = decode([String: ProviderSummary].self, summary["providers"]) ?? [:]
        }
        let count = Set(availableModels.compactMap(\.provider_id)).count
        catalogueSummary = "\(availableModels.count) models across \(count) providers · aliases grouped by model and context"
    }

    var workerEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["MISTRAL_BRIDGE_STATE_DIR"] = root.path
        env["MISTRAL_BRIDGE_PROFILE_ID"] = hubProfileID
        env["MISTRAL_BRIDGE_KEYCHAIN_SERVICE"] = hubKeychainService
        env["MISTRAL_BRIDGE_DISPLAY_NAME"] = hubName
        env["MISTRAL_BRIDGE_DEFAULT_PORT"] = String(hubDefaultPort)
        if Bundle.main.object(forInfoDictionaryKey: "BridgeSeedMistralMetadata") as? Bool == true {
            env["MISTRAL_BRIDGE_SEED_CATALOG"] = NSHomeDirectory() + "/Library/Application Support/Mistral Bridge/catalog.json"
        }
        // Bytecode caches live in the hub's state directory, never inside the
        // signed bundle: a __pycache__ under Resources breaks the app's
        // resource seal, which Gatekeeper and future updaters check.
        env["PYTHONPYCACHEPREFIX"] = root.appendingPathComponent("pycache", isDirectory: true).path
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONNOUSERSITE"] = "1"
        env.removeValue(forKey: "PYTHONHOME")
        env.removeValue(forKey: "PYTHONPATH")
        return env
    }

    static func findVibe() -> String? {
        let candidates = [NSHomeDirectory() + "/.local/bin/vibe", "/opt/homebrew/bin/vibe", "/usr/local/bin/vibe"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func findPython() -> String? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("python/bin/python3").path,
           FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        if let vibe = findVibe(), let first = try? String(contentsOfFile: vibe, encoding: .utf8).components(separatedBy: .newlines).first,
           first.hasPrefix("#!/"), !first.contains("/usr/bin/env") {
            let candidate = String(first.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if candidate.contains("python"), FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        let candidates = [NSHomeDirectory() + "/.local/share/uv/tools/mistral-vibe/bin/python3", "/opt/homebrew/bin/python3.13", "/opt/homebrew/bin/python3.12", "/opt/homebrew/bin/python3.11", "/usr/local/bin/python3.13", "/usr/local/bin/python3.12", "/usr/local/bin/python3.11"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Remove any bytecode cache that an outside Python run left inside the
    /// worker directory, so the bundle matches its signature again before the
    /// helper runs. Caches are disposable; nothing else in the bundle is touched.
    nonisolated static func scrubWorkerCaches(helper: String) {
        let worker = URL(fileURLWithPath: helper).deletingLastPathComponent()
        let manager = FileManager.default
        guard let walker = manager.enumerator(at: worker, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var caches: [URL] = []
        for case let url as URL in walker where url.lastPathComponent == "__pycache__" {
            caches.append(url)
            walker.skipDescendants()
        }
        for url in caches { try? manager.removeItem(at: url) }
    }

    nonisolated static func execute(python: String, helper: String, environment: [String: String], command: String, provider: String?, input: Data?) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: python)
                process.arguments = [helper, command]
                if let provider { process.arguments! += ["--provider", provider] }
                process.environment = environment
                let output = Pipe(), errors = Pipe(), stdin = Pipe()
                process.standardOutput = output; process.standardError = errors; process.standardInput = stdin
                // Nobody waits for this one; it keeps to the efficiency cores.
                if command == "plan-limits" { process.qualityOfService = .utility }
                do {
                    try process.run()
                    if let input { try stdin.fileHandleForWriting.write(contentsOf: input) }
                    try stdin.fileHandleForWriting.close()
                    let timeout: Double = ["refresh-all", "refresh-stale", "prepare-launch", "discover", "activate", "codex-prepare", "codex-activate", "cli-accounts", "plan-limits"].contains(command) ? 120 : 45
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        if process.isRunning { process.terminate() }
                    }
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    _ = errors.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["ok"] as? Bool == false {
                        throw WorkerError(message: object["error"] as? String ?? "The operation failed.")
                    }
                    guard process.terminationStatus == 0 else { throw WorkerError(message: "The gateway helper could not complete this operation. Reconnect and try again.") }
                    continuation.resume(returning: data)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func command(_ name: String, provider: String? = nil, input: Data? = nil) async throws -> [String: Any] {
        guard let python else { throw WorkerError(message: "Provider Hub needs Python 3.11 or newer. Install a supported Python runtime, then click Reconnect.") }
        await workerPreparation.value
        let data = try await Self.execute(python: python, helper: helper.path, environment: workerEnvironment, command: name, provider: provider, input: input)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func tell(_ message: String, error: Bool = false, warning: Bool = false) {
        notice = message; noticeIsError = error; noticeIsWarning = warning && !error
    }

    /// One sentence naming what a launch left out, from the prepare step's
    /// `launch_omissions`, or nil when everything selected was served.
    func omissionSummary(_ result: [String: Any]) -> String? {
        guard let items = result["launch_omissions"] as? [[String: Any]], !items.isEmpty else { return nil }
        let parts = items.map { item -> String in
            let label = item["label"] as? String ?? item["route"] as? String ?? "a model"
            var detail = item["reason"] as? String ?? "not available"
            if let replacement = item["replacement"] as? String { detail += "; \(replacement) stands in" }
            return "\(label): \(detail)"
        }
        return "Left out \(items.count == 1 ? "one model" : "\(items.count) models") that cannot be served right now: \(parts.joined(separator: " · ")). The saved selection keeps them for when they return."
    }

    func reconnect(recover: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        await waitForCatalogueRefresh()
        python = Self.findPython(); runtimeFound = python != nil
        do {
            let info = try await command("inspect")
            if let raw = info["settings"], let data = try? JSONSerialization.data(withJSONObject: raw), let decoded = try? JSONDecoder().decode(RouteSettings.self, from: data) {
                settings = decoded; savedSettings = decoded
            }
            credentialFound = info["credential_found"] as? Bool ?? false
            credentialSource = info["credential_source"] as? String ?? "Not connected"
            claudeInstalled = info["claude_installed"] as? Bool ?? false
            claudeRunning = info["claude_running"] as? Bool ?? false
            profileActive = info["profile_active"] as? Bool ?? false
            recoveryNeeded = info["recovery_needed"] as? Bool ?? false
            if let vibe = info["vibe"] as? [String: Any] {
                vibeAlias = vibe["active_display_name"] as? String ?? vibe["active_alias"] as? String ?? ""
                vibeModel = vibe["active_model"] as? String ?? "mistral-vibe-cli-latest"
                vibeConfigured = vibe["configured_models"] as? [String] ?? []
            }
            readCatalogue(info, modelsKey: "catalog")
            if recover && codexRecoveryNeeded && !codexRunning {
                _ = try await command("codex-restore")
                codexRecoveryNeeded = false; codexProfileActive = false
            } else if recover && codexRecoveryNeeded && codexProfileActive && codexRunning {
                try await startGateway()
                observedOwnedCodex = true
            }
            if recover && recoveryNeeded && !claudeRunning {
                _ = try await command("restore")
                recoveryNeeded = false; profileActive = false
                tell("Recovered the previous Claude configuration after an interrupted launch.")
            } else if recover && recoveryNeeded && profileActive && claudeRunning {
                try await startGateway()
                hasObservedOwnedClaude = true
                tell("Reconnected the gateway for Claude’s existing Provider Hub session.")
            } else if !recover { tell("Provider settings reloaded. Updating model catalogues…") }
            if recover {
                scheduleColdCatalogueRefresh()
            } else {
                beginCatalogueRefresh()
            }
        } catch { tell(error.localizedDescription, error: true) }
        _ = loadActivity()
        reschedulePollTimer()
    }

    func applyCatalogueDiagnostics(_ result: [String: Any]) {
        guard let lifecycle = result["catalogue_lifecycle"] as? [String: Any],
              let providers = lifecycle["providers"] as? [String: [String: Any]] else { return }
        for (identifier, state) in providers {
            if ["refreshed", "current", "skipped_unconfigured"].contains(state["status"] as? String ?? "") { providerRefreshIssues.removeValue(forKey: identifier) }
            if let error = (state["error"] as? [String: Any])?["message"] as? String { providerRefreshIssues[identifier] = error }
            else if let warning = (state["warning"] as? [String: Any])?["message"] as? String { providerRefreshIssues[identifier] = warning }
        }
        let count = (lifecycle["refreshed_provider_ids"] as? [String])?.count ?? 0
        let cachedCount = (lifecycle["cached_provider_ids"] as? [String])?.count ?? 0
        let failures = (lifecycle["errors"] as? [[String: Any]])?.count ?? 0
        if lifecycle["mode"] as? String == "prepare_launch", lifecycle["ready"] as? Bool == true {
            catalogueNotice = "Selected models are ready for Claude"
        } else if failures == 0 && count == 0 {
            catalogueNotice = cachedCount > 0 ? "Provider catalogues are up to date" : ""
        } else {
            catalogueNotice = failures == 0 ? "Updated \(count) provider catalogues" : "Updated \(count) providers · \(failures) need attention"
        }
    }

    private func scheduleColdCatalogueRefresh(delay seconds: TimeInterval = 4.0) {
        deferredCatalogueRefreshTask?.cancel()
        deferredCatalogueRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, !self.shuttingDown, self.catalogueRefreshTask == nil else { return }
            self.deferredCatalogueRefreshTask = nil
            self.beginCatalogueRefresh(userInitiated: false, startup: true)
        }
    }

    func beginCatalogueRefresh(userInitiated: Bool = false, startup: Bool = false) {
        deferredCatalogueRefreshTask?.cancel()
        deferredCatalogueRefreshTask = nil
        guard catalogueRefreshTask == nil, runtimeFound, !shuttingDown else { return }
        catalogueRefreshing = true
        if !startup { catalogueNotice = "Updating provider models…" }
        catalogueRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { self.catalogueRefreshing = false; self.catalogueRefreshTask = nil }
            do {
                let result = try await self.command(startup ? "refresh-stale" : "refresh-all")
                self.readCatalogue(result, modelsKey: "models")
                self.applyCatalogueDiagnostics(result)
                let refreshedCount = ((result["catalogue_lifecycle"] as? [String: Any])?["refreshed_provider_ids"] as? [String])?.count ?? 0
                if !startup || refreshedCount > 0 {
                    if let info = try? await self.command("inspect") { self.readCatalogue(info, modelsKey: "catalog") }
                }
                if userInitiated { self.tell(self.catalogueNotice + ". Each provider card shows any refresh issue.") }
            } catch {
                self.catalogueNotice = "Could not refresh models; saved catalogues remain available."
                if userInitiated { self.tell(error.localizedDescription, error: true) }
            }
        }
    }

    func waitForCatalogueRefresh() async {
        deferredCatalogueRefreshTask?.cancel()
        deferredCatalogueRefreshTask = nil
        if let task = catalogueRefreshTask { await task.value }
    }

    func discover() async {
        guard !busy else { return }
        let providerID = selectedProvider
        busy = true; defer { busy = false }
        await waitForCatalogueRefresh()
        do {
            if changed { try await save() }
            let result = try await command("discover", provider: providerID)
            readCatalogue(result, modelsKey: "models")
            providerRefreshIssues.removeValue(forKey: providerID)
            tell("Models refreshed. The latest catalogue is ready for your next desktop launch.")
        } catch {
            providerRefreshIssues[providerID] = error.localizedDescription
            tell(error.localizedDescription, error: true)
        }
    }

    /// Surface the existing save rules before a user reaches a failing Save.
    var settingsSaveBlocker: String? {
        guard changed else { return nil }
        if settings.claude_catalogue?.contains(where: { entry in
            entry.compact_limit.map { !(1000...15000000).contains($0) } ?? false
        }) == true { return "Claude compaction thresholds must be 1,000–15,000,000 tokens, or blank for automatic." }
        if changeKind == .prefs { return nil }
        if chatBusy { return "Stop the Chat turn before saving model or provider changes here. Launching an app saves them when its gateway can keep serving Chat." }
        let claudeLive = claudeRunning && profileActive
        let codexLive = codexRunning && codexRecoveryNeeded
        if activeRequests > 0 { return "Wait for the current requests to finish before applying model changes." }
        switch changeKind {
        case .codexOnly where codexLive:
            return "Quit Codex / ChatGPT to apply its catalogue or configuration changes."
        case .antigravityOnly where antigravityLive:
            return "Quit Antigravity to apply its catalogue or configuration changes."
        case .claudeRouting where claudeLive:
            return "Quit Claude to apply its model or provider changes."
        case .mixed where claudeLive || codexLive || vibeLive || antigravityLive,
             .shared where claudeLive || codexLive || vibeLive || antigravityLive:
            return "Quit the desktop sessions using this gateway to apply these changes."
        default: return nil
        }
    }

    func save() async throws {
        await waitForCatalogueRefresh()
        updateClaudeRunning()
        updateCodexRunning()
        updateVibeRunning()
        updateAntigravityRunning()
        let kind = changeKind
        if kind == .unchanged { return }
        if chatBusy && kind != .prefs {
            throw WorkerError(message: "Stop the Chat turn before changing model or provider settings.")
        }
        let claudeLive = claudeRunning && profileActive
        let codexLive = codexRunning && codexRecoveryNeeded
        if activeRequests > 0 || claudeLive || codexLive || vibeLive || antigravityLive {
            // While one desktop session is live, only changes scoped to the
            // idle harness's selection are writable; the launch flow offers a
            // live gateway refresh when the new selection needs a fresh snapshot.
            switch kind {
            case .prefs:
                try await writeSettings()
                return
            case .codexOnly:
                guard !codexLive else {
                    throw WorkerError(message: "Quit Codex / ChatGPT before changing its model catalogue or default.")
                }
            case .vibeOnly:
                guard !vibeLive else {
                    throw WorkerError(message: "Quit Mistral Vibe before changing its model catalogue or default.")
                }
            case .antigravityOnly:
                guard !antigravityLive else {
                    throw WorkerError(message: "Quit Antigravity before changing its model catalogue or default.")
                }
            case .claudeRouting:
                guard !claudeLive else {
                    throw WorkerError(message: "Quit Claude before changing its provider settings.")
                }
            case .mixed:
                guard !claudeLive && !codexLive && !vibeLive && !antigravityLive else {
                    throw WorkerError(message: "Quit the desktop sessions using this gateway before changing both apps' model settings.")
                }
            case .shared:
                // The running gateway listens on the saved port and serves
                // these connections; it must stop before they are written.
                guard !claudeLive && !codexLive && !vibeLive && !antigravityLive else {
                    throw WorkerError(message: "Quit the desktop sessions using this gateway before changing its port or provider connections.")
                }
                throw WorkerError(message: "Wait for the gateway's requests to finish before changing its port or provider connections.")
            case .unchanged:
                return
            }
            try await saveScoped()
            return
        }
        if running { try await checkIdleGateway() }
        if gatewayProcess != nil || gatewayDetached { await stopGateway() }
        try await writeSettings()
    }

    func saveScoped() async throws {
        // Persist a change scoped to the idle harness without disturbing the
        // gateway owned by the live one.
        if running { try await checkIdleGateway() }
        try await writeSettings()
    }

    func writeSettings() async throws {
        let data = try JSONEncoder().encode(settings)
        let result = try await command("save", input: data)
        readCatalogue(result, modelsKey: "models")
        if let raw = result["settings"], let bytes = try? JSONSerialization.data(withJSONObject: raw), let normalized = try? JSONDecoder().decode(RouteSettings.self, from: bytes) { settings = normalized }
        savedSettings = settings
    }

    func gatewayStatus() async throws -> GatewayStatus? {
        var request = try authorizedRequest(path: "/_bridge/status")
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let status = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return GatewayStatus(active: status["active"] as? Int, fingerprint: status["catalogue_fingerprint"] as? String,
                             digest: status["codex_catalogue_digest"] as? String,
                             vibeDigest: status["vibe_catalogue_digest"] as? String,
                             antigravityDigest: status["antigravity_catalogue_digest"] as? String)
    }

    func refreshGateway(_ surface: LaunchSurface, expected: String) async throws -> GatewayStatus? {
        var request = try authorizedRequest(path: "/_bridge/refresh")
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let key = surface.refreshKey
        request.httpBody = try JSONSerialization.data(withJSONObject: [key: expected])
        let (data, response) = try await URLSession.shared.data(for: request)
        let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (response as? HTTPURLResponse)?.statusCode == 200, let value else {
            let error = value?["error"] as? [String: Any]
            throw WorkerError(message: error?["message"] as? String ?? "The gateway could not refresh its selection. Try launching again.")
        }
        return GatewayStatus(active: value["active"] as? Int, fingerprint: value["catalogue_fingerprint"] as? String,
                             digest: value["codex_catalogue_digest"] as? String,
                             vibeDigest: value["vibe_catalogue_digest"] as? String,
                             antigravityDigest: value["antigravity_catalogue_digest"] as? String)
    }

    func refreshDesktopState() {
        let runningApps = Set(NSWorkspace.shared.runningApplications.lazy.filter { !$0.isTerminated }.compactMap(\.bundleIdentifier))
        if claudeRunning != runningApps.contains("com.anthropic.claudefordesktop") { claudeRunning.toggle() }
        if codexRunning != runningApps.contains("com.openai.codex") { codexRunning.toggle() }
        if vibeRunning != runningApps.contains("ai.mistral.lechat.desktop") { vibeRunning.toggle() }
        if antigravityRunning != runningApps.contains("com.google.antigravity") { antigravityRunning.toggle() }
    }

    func checkIdleGateway() async throws {
        let request = try authorizedRequest(path: "/_bridge/status")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let status = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let count = status["active"] as? Int else { throw WorkerError(message: "Could not verify that the gateway is idle.") }
        activeRequests = count
        if count > 0 { throw WorkerError(message: "Wait for active model requests to finish before changing this connection.") }
    }

    func saveFromUI() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do { try await save(); tell("Settings saved. They will be used for your next desktop session.") }
        catch { tell(error.localizedDescription, error: true) }
    }

    func startGateway() async throws {
        if running { return }
        guard !shuttingDown else { throw WorkerError(message: "Provider Hub is closing.") }
        if gatewayState == "Starting" {
            // Code and desktop session recovery can request the same launch.
            return try await withCheckedThrowingContinuation { gatewayWaiters.append($0) }
        }
        guard gatewayProcess == nil else { throw WorkerError(message: "The gateway is still stopping.") }
        guard let python else { throw WorkerError(message: "Provider Hub needs Python 3.11 or newer. Install a supported Python runtime, then reconnect.") }
        let serviceScript = helper.deletingLastPathComponent().appendingPathComponent("gateway_service.py")
        if FileManager.default.fileExists(atPath: serviceScript.path),
           workerEnvironment["PROVIDER_HUB_GATEWAY_PIPE"] != "1" {
            let env = workerEnvironment
            try await withCheckedThrowingContinuation { continuation in
                gatewayWaiters.append(continuation)
                gatewayState = "Starting"
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.workerPreparation.value
                    guard self.gatewayState == "Starting" else { return }
                    do {
                        let expectedBuild = Self.currentAppBuild()
                        let reply: [String: Any]
                        if let live = await Self.probeRunningGateway(environment: env),
                           Self.buildMatches(live["build"], expected: expectedBuild) {
                            reply = live
                        } else {
                            reply = try await Self.runGatewayService(python: python, script: serviceScript.path, action: "ensure", environment: env)
                        }
                        guard self.gatewayState == "Starting" else { return }
                        if reply["ok"] as? Bool == true {
                            self.gatewayDetached = true
                            let mismatch = (reply["build_mismatch"] as? Bool == true)
                                || !Self.buildMatches(reply["build"], expected: expectedBuild)
                            self.gatewayBuildMismatch = mismatch
                            var readyObj: [String: Any] = ["ready": true]
                            if let source = reply["credential_source"] as? String { readyObj["credential_source"] = source }
                            if let data = try? JSONSerialization.data(withJSONObject: readyObj) {
                                self.processBuffer = Data()
                                self.consumeOutput(data + Data([10]))
                            }
                            if mismatch {
                                self.tell("The running gateway is from an older Provider Hub build and still has active requests. Stop and restart the gateway once those requests finish.", error: true)
                            }
                        } else {
                            let message = reply["error"] as? String ?? "The gateway could not start. Check the runtime and gateway port."
                            self.gatewayState = "Error"
                            self.tell(message, error: true)
                            self.completeGatewayStartup(.failure(WorkerError(message: message)))
                        }
                    } catch {
                        guard self.gatewayState == "Starting" else { return }
                        self.gatewayState = "Error"
                        self.tell(error.localizedDescription, error: true)
                        self.completeGatewayStartup(.failure(error))
                    }
                }
            }
            return
        }
        let process = Process()
        try await withCheckedThrowingContinuation { continuation in
            gatewayWaiters.append(continuation)
            gatewayProcess = process
            gatewayState = "Starting"
            Task {
                await workerPreparation.value
                guard gatewayProcess === process, gatewayState == "Starting" else { return }
                launchGateway(process, python: python)
            }
        }
    }

    nonisolated private static func probeRunningGateway(environment: [String: String]) async -> [String: Any]? {
        guard let stateDir = environment["MISTRAL_BRIDGE_STATE_DIR"], !stateDir.isEmpty else { return nil }
        let tokenPath = (stateDir as NSString).appendingPathComponent("gateway-token")
        let fd = Darwin.open(tokenPath, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: 256)
        let n = Darwin.read(fd, &buf, buf.count)
        Darwin.close(fd)
        guard n > 0 else { return nil }
        let token = String(decoding: buf[0..<n], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.count >= 32 else { return nil }
        var port = Int(environment["MISTRAL_BRIDGE_DEFAULT_PORT"] ?? "") ?? 11436
        let settingsPath = (stateDir as NSString).appendingPathComponent("settings.json")
        if let raw = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
           let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
           let savedPort = obj["port"] as? Int, savedPort > 0 {
            port = savedPort
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)/_bridge/status") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 0.8
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              var status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              status["running"] as? Bool == true else { return nil }
        status["ok"] = true
        return status
    }

    nonisolated private static func currentAppBuild() -> (version: String, build: String)? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !build.isEmpty else { return nil }
        return (version, build)
    }

    nonisolated private static func buildMatches(_ remote: Any?, expected: (version: String, build: String)?) -> Bool {
        guard let expected else { return true }
        guard let dict = remote as? [String: Any],
              let remoteVersion = dict["version"] as? String,
              let remoteBuild = dict["build"] as? String else { return false }
        return remoteVersion == expected.version && remoteBuild == expected.build
    }

    nonisolated private static func runGatewayService(python: String, script: String, action: String, extra: [String] = [], environment: [String: String]) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: python)
                process.arguments = [script, action] + extra
                process.environment = environment
                let output = Pipe(), errors = Pipe()
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = errors
                do {
                    try process.run()
                    let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 35, execute: watchdog)
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    _ = errors.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    watchdog.cancel()
                    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        continuation.resume(returning: object)
                    } else if process.terminationStatus == 0 {
                        continuation.resume(returning: ["ok": true])
                    } else {
                        continuation.resume(throwing: WorkerError(message: "The gateway service helper failed."))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func completeGatewayStartup(_ result: Result<Void, Error>) {
        gatewayStartupDeadline?.cancel()
        gatewayStartupDeadline = nil
        let waiters = gatewayWaiters
        gatewayWaiters.removeAll()
        for waiter in waiters { waiter.resume(with: result) }
    }

    private func gatewayExited(_ process: Process) {
        guard gatewayProcess === process, gatewayState != "Stopping" else { return }
        gatewayProcess = nil
        parentPipe = nil
        if gatewayState != "Error" { gatewayState = "Stopped" }
    }

    private func launchGateway(_ process: Process, python: String) {
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [helper.path, "serve", "--parent-pipe"]
        process.environment = workerEnvironment
        let stdout = Pipe(), stderr = Pipe(), stdin = Pipe()
        process.standardOutput = stdout; process.standardError = stderr; process.standardInput = stdin
        parentPipe = stdin; processBuffer = Data()
        let startupError = WorkerError(message: "The gateway could not start. Check the runtime and gateway port.")
        stdout.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { [weak self, weak process] in
                guard let self, let process, self.gatewayProcess === process else { return }
                if data.isEmpty {
                    if self.gatewayState == "Starting" {
                        self.gatewayState = "Error"
                        self.completeGatewayStartup(.failure(startupError))
                        if process.isRunning { process.terminate() }
                    }
                    if !process.isRunning { self.gatewayExited(process) }
                } else if self.gatewayState == "Starting" || self.running {
                    self.consumeOutput(data)
                }
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            // Worker errors are returned as redacted JSON on stdout.
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        process.terminationHandler = { [weak self] process in
            DispatchQueue.main.async {
                // The pipe can still have a startup error to deliver on exit.
                guard let self, self.gatewayState != "Starting" else { return }
                self.gatewayExited(process)
            }
        }
        do { try process.run() }
        catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            gatewayState = "Error"
            gatewayExited(process)
            completeGatewayStartup(.failure(error))
            return
        }
        gatewayStartupDeadline = Task { [weak self, weak process] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, let process, self.gatewayProcess === process, self.gatewayState == "Starting" else { return }
            self.gatewayState = "Error"
            self.completeGatewayStartup(.failure(startupError))
            if process.isRunning { process.terminate() }
        }
    }

    func consumeOutput(_ data: Data) {
        processBuffer.append(data)
        while let range = processBuffer.range(of: Data([10])) {
            let line = processBuffer.subdata(in: 0..<range.lowerBound)
            processBuffer.removeSubrange(0..<range.upperBound)
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if json["ready"] as? Bool == true {
                let announced = running
                gatewayState = "Ready"
                credentialSource = json["credential_source"] as? String ?? credentialSource
                completeGatewayStartup(.success(()))
                // Only the transition to Ready brings Chat and remote access up.
                if !announced { onGatewayStarted?() }
            } else if let error = json["error"] as? String {
                gatewayState = "Error"; tell(error, error: true)
                completeGatewayStartup(.failure(WorkerError(message: error)))
            }
        }
    }

    func stopGateway() async {
        if gatewayDetached {
            gatewayState = "Stopping"
            completeGatewayStartup(.failure(WorkerError(message: "The gateway was stopped during startup.")))
            let serviceScript = helper.deletingLastPathComponent().appendingPathComponent("gateway_service.py")
            if let python, FileManager.default.fileExists(atPath: serviceScript.path) {
                _ = try? await Self.runGatewayService(python: python, script: serviceScript.path, action: "stop", environment: workerEnvironment)
            }
            gatewayDetached = false; gatewayBuildMismatch = false; gatewayState = "Stopped"; activeRequests = 0
            return
        }
        guard let process = gatewayProcess else { return }
        gatewayState = "Stopping"
        completeGatewayStartup(.failure(WorkerError(message: "The gateway was stopped during startup.")))
        try? parentPipe?.fileHandleForWriting.close()
        parentPipe = nil
        for _ in 0..<30 {
            if !process.isRunning { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if process.isRunning { process.terminate() }
        guard gatewayProcess === process else { return }
        gatewayProcess = nil; gatewayState = "Stopped"; activeRequests = 0
    }

    func toggleGateway() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            if running {
                // Chat shares the window that carries this button, so an open
                // Chat cannot be closed first; only a working one blocks.
                if chatBusy { throw WorkerError(message: "Stop the Chat turn before stopping the gateway.") }
                if desktopOwnedHarnessRunning || activeRequests > 0 { throw WorkerError(message: "Close the desktop sessions using this gateway before stopping it.") }
                await stopGateway()
                tell("Gateway stopped. Your model mappings are saved for the next launch.")
            } else {
                try await startGatewayForUse { try await save() }
                tell(changed ? "Gateway ready with saved settings. Your edits remain pending for the next desktop launch."
                             : "Gateway ready. You can test a model or launch a desktop session.")
            }
        } catch { tell(error.localizedDescription, error: true) }
    }

    func authorizedRequest(path: String, method: String = "GET", body: [String: Any]? = nil) throws -> URLRequest {
        let token = try String(contentsOf: root.appendingPathComponent("gateway-token"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        var request = URLRequest(url: URL(string: endpoint + path)!)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 90
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }

    func testRoute(_ slot: String = "claude-fable-5") async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            await waitForCatalogueRefresh()
            if changed { try await save() }
            updateClaudeRunning()
            updateCodexRunning()
            if running && !anyOwnedHarnessRunning {
                try await checkIdleGateway()
                await stopGateway()
            }
            try await startGateway()
            var body: [String: Any] = [
                "model": slot, "max_tokens": 512,
                "messages": [["role": "user", "content": "Reply with exactly: Provider Hub is connected."]]
            ]
            let entry = modelEntry(savedSettings.mappings[slot] ?? slot)
            if entry?.reasoning == false || entry?.effort_modes?.contains("none") == true { body["thinking"] = ["type": "disabled"] }
            else if entry?.effort_modes?.contains("low") == true { body["output_config"] = ["effort": "low"] }
            let request = try authorizedRequest(path: "/v1/messages", method: "POST", body: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            let object = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            if (response as? HTTPURLResponse)?.statusCode != 200 {
                let error = object["error"] as? [String: Any]
                throw WorkerError(message: error?["message"] as? String ?? "The model test failed.")
            }
            let content = object["content"] as? [[String: Any]] ?? []
            let reply = content.compactMap { $0["text"] as? String }.joined()
            guard !reply.isEmpty else { throw WorkerError(message: "The route responded but returned no visible text. Try a different model or reasoning level.") }
            tell("Connected · \(modelLabel(savedSettings.mappings[slot] ?? slot))\n\(reply)")
        } catch { tell(error.localizedDescription, error: true) }
        await refreshStatus()
        if let result = try? await command("inspect") { readCatalogue(result, modelsKey: "catalog") }
    }

    func launchClaude() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        updateClaudeRunning()
        if claudeRunning {
            if profileActive {
                NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.anthropic.claudefordesktop" }?.activate(options: [.activateAllWindows])
            } else { tell("Claude is already open with another profile. Finish your current work and quit Claude, then launch it here.", error: true) }
            return
        }
        do {
            if recoveryNeeded { _ = try await command("restore"); recoveryNeeded = false }
            tell("Preparing the selected models for Claude…")
            let prepared = try await prepareGatewayForLaunch(.claude) {
                let prepared = try await command("prepare-launch")
                readCatalogue(prepared, modelsKey: "models")
                applyCatalogueDiagnostics(prepared)
                return prepared
            }
            _ = try await command("activate")
            profileActive = true; recoveryNeeded = true
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            // Profile isolation uses Claude's native 3P mode. Do not change HOME,
            // Chromium flags, the application bundle, or the user's CLI config.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/Applications/Claude.app"), configuration: configuration) { _, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            lastLaunchTime = Date(); hasObservedOwnedClaude = false
            let base = "Claude is opening with your provider profile. Its previous configuration will be restored after Claude quits."
            if let omitted = omissionSummary(prepared) { tell(base + " " + omitted, warning: true) } else { tell(base) }
        } catch {
            updateClaudeRunning()
            if !claudeRunning && recoveryNeeded {
                _ = try? await command("restore")
                recoveryNeeded = false; profileActive = false
            }
            tell(error.localizedDescription, error: true)
        }
    }

    func restore() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            let result = try await command("restore")
            recoveryNeeded = false; profileActive = false; hasObservedOwnedClaude = false
            await stopGatewayIfUnused()
            let kept = result["preserved_external_changes"] as? Int ?? 0
            tell(kept > 0 ? "Disconnected. Changes made by another app were preserved." : "Restored Claude’s previous configuration. Your conversations remain saved.")
        } catch { tell(error.localizedDescription, error: true) }
    }

    func updateClaudeRunning() {
        claudeRunning = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.anthropic.claudefordesktop" && !$0.isTerminated }
    }

    func poll() async {
        guard !shuttingDown, !polling else { return }
        polling = true; defer { polling = false; reschedulePollTimer() }
        refreshDesktopState()
        if claudeRunning || profileActive || recoveryNeeded || !checkedClaudeMetaOnce {
            checkedClaudeMetaOnce = true
            let metaPath = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Claude-3p/configLibrary/_meta.json")
            if let data = try? Data(contentsOf: metaPath), let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let active = meta["appliedId"] as? String == hubProfileID
                if profileActive != active { profileActive = active }
            }
        }
        if profileActive && claudeRunning { hasObservedOwnedClaude = true }
        let launchFailed = profileActive && !claudeRunning && !hasObservedOwnedClaude && Date().timeIntervalSince(lastLaunchTime) > 20
        if recoveryNeeded && !claudeRunning && (hasObservedOwnedClaude || launchFailed) && !busy && !finishingSession {
            finishingSession = true
            do {
                let finished = try await finishClosedSession(autoStop: savedSettings.auto_stop) {
                    _ = try await command("restore")
                    recoveryNeeded = false; profileActive = false; hasObservedOwnedClaude = false
                }
                if finished { tell("Claude closed. Its previous configuration has been restored.") }
            } catch { tell(error.localizedDescription, error: true) }
            finishingSession = false
        }
        await pollCodexRecovery()
        await pollVibeRecovery()
        await pollAntigravityRecovery()
        let activityChanged = loadActivity()
        if running && !checkingStatus && (needsFastPoll || activityChanged || !idleStatusSynced) {
            await refreshStatus()
            idleStatusSynced = !needsFastPoll && activeRequests == 0
        }
    }

    func refreshStatus() async {
        guard running, !checkingStatus else { return }
        checkingStatus = true; defer { checkingStatus = false }
        do {
            var request = try authorizedRequest(path: "/_bridge/status")
            request.timeoutInterval = 2
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let status = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let active = status["active"] as? Int ?? 0
            let succeeded = status["completed"] as? Int ?? 0
            let failed = status["failed"] as? Int ?? 0
            let input = status["total_input_tokens"] as? Int ?? status["input_tokens"] as? Int ?? 0
            let output = status["output_tokens"] as? Int ?? 0
            if activeRequests != active { activeRequests = active }
            if completed != succeeded { completed = succeeded }
            if failures != failed { failures = failed }
            if inputTokens != input { inputTokens = input }
            if outputTokens != output { outputTokens = output }
        } catch let urlError as URLError where gatewayDetached && urlError.code == .cannotConnectToHost {
            gatewayDetached = false
            gatewayState = "Stopped"
            activeRequests = 0
        } catch { }
    }

    /// Retire idle detached Chat Host and gateway daemons and wait until both
    /// release their locks. Returns an explanatory blocker string if either is
    /// busy or fails to stop, or nil when both are confirmed stopped.
    func stopDetachedServicesIfIdle() async -> String? {
        guard let python else { return nil }
        let workerDir = helper.deletingLastPathComponent()
        let env = workerEnvironment
        let hostScript = workerDir.appendingPathComponent("chat_host.py")
        if FileManager.default.fileExists(atPath: hostScript.path) {
            do {
                let reply = try await Self.runGatewayService(python: python, script: hostScript.path, action: "stop", extra: ["--if-idle"], environment: env)
                if reply["ok"] as? Bool != true {
                    return reply["error"] as? String ?? reply["message"] as? String
                        ?? "Chat Host still has active work. Wait for it to finish, then try again."
                }
            } catch {
                return error.localizedDescription
            }
        }
        let serviceScript = workerDir.appendingPathComponent("gateway_service.py")
        if FileManager.default.fileExists(atPath: serviceScript.path) {
            do {
                let reply = try await Self.runGatewayService(python: python, script: serviceScript.path, action: "stop", extra: ["--if-idle"], environment: env)
                if reply["ok"] as? Bool != true {
                    return reply["error"] as? String
                        ?? "The gateway still has active requests. Wait for them to finish, then try again."
                }
            } catch {
                return error.localizedDescription
            }
        }
        gatewayDetached = false
        gatewayBuildMismatch = false
        if gatewayProcess == nil { gatewayState = "Stopped"; activeRequests = 0 }
        return nil
    }

    // The 2s poll only re-reads the log when the gateway actually rewrote it,
    // and then only the tail: the activity list shows just the newest rows.
    private var activityFileStamp: (size: Int, mtime: Date)?

    @discardableResult
    func loadActivity() -> Bool {
        let url = root.appendingPathComponent("activity.jsonl")
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let mtime = values.contentModificationDate else { return false }
        if let stamp = activityFileStamp, stamp.size == size, stamp.mtime == mtime { return false }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let window = 64 * 1024
        try? handle.seek(toOffset: size > window ? UInt64(size - window) : 0)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return false }
        activityFileStamp = (size, mtime)
        let entries = text.split(separator: "\n").suffix(30).reversed().compactMap { line -> ActivityEntry? in
            guard let raw = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
            return ActivityEntry(time: raw["time"] as? String ?? "", event: raw["event"] as? String ?? "", model: raw["model"] as? String ?? "", status: raw["status"] as? Int,
                                 usage: (raw["usage"] as? [String: Any]).map(HubTokenUsage.init),
                                 credentialMode: raw["credential_mode"] as? String, surface: raw["surface"] as? String)
        }
        // Avoid replacing row identities on every timer tick.
        if entries.count != activity.count || entries.first?.time != activity.first?.time || entries.first?.event != activity.first?.event { activity = entries }
        return true
    }

    // MARK: - Devin agent sessions

    func devinRequest(path: String, method: String = "GET", body: [String: Any]? = nil) throws -> URLRequest {
        try authorizedRequest(path: path, method: method, body: body)
    }

    func devinAgentCall<T: Decodable>(_ type: T.Type, path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> T {
        let request = try devinRequest(path: path, method: method, body: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 300 {
            let object = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let message = (object["error"] as? [String: Any])?["message"] as? String ?? "Devin request failed (HTTP \(http.statusCode))."
            throw WorkerError(message: message)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    func devinFetchCatalogue() async {
        do {
            let catalogue: DevinCatalogue = try await devinAgentCall(DevinCatalogue.self, path: "/v1/agents/catalogue")
            devinModes = catalogue.modes
            devinNotice = catalogue.warnings?.first ?? ""
        } catch {
            devinError = error.localizedDescription
            // Fall back to the static five modes when the gateway is offline.
            if devinModes.isEmpty {
                devinModes = [DevinModeOption(id: "normal"), DevinModeOption(id: "fast"), DevinModeOption(id: "lite"), DevinModeOption(id: "ultra"), DevinModeOption(id: "fusion")]
            }
        }
    }

    func devinLoadSessions() async {
        devinLoading = true; defer { devinLoading = false }
        do {
            let list: DevinSessionListResponse = try await devinAgentCall(DevinSessionListResponse.self, path: "/v1/agents/sessions")
            devinSessions = list.data.sorted { ($0.created_at ?? "") > ($1.created_at ?? "") }
            devinError = ""
        } catch {
            devinError = error.localizedDescription
        }
    }

    func devinCreateSession() async {
        guard !devinSessionTask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            devinError = "Enter a task description first."
            return
        }
        devinLoading = true; defer { devinLoading = false }
        do {
            var body: [String: Any] = ["task": devinSessionTask, "mode": devinSessionMode]
            if !devinOrgId.isEmpty { body["org_id"] = devinOrgId }
            let created: DevinSessionSummary = try await devinAgentCall(DevinSessionSummary.self, path: "/v1/agents/sessions", method: "POST", body: body)
            devinSessionTask = ""
            devinError = ""
            devinNotice = "Session \(created.id) started in \(created.mode ?? devinSessionMode) mode."
            await devinLoadSessions()
        } catch {
            devinError = error.localizedDescription
        }
    }

    func devinCancel(_ session: DevinSessionSummary) async {
        do {
            let request = try devinRequest(path: "/v1/agents/sessions/\(session.id)/cancel", method: "POST")
            _ = try await URLSession.shared.data(for: request)
            devinNotice = "Session \(session.id) cancelled."
            await devinLoadSessions()
        } catch {
            devinError = error.localizedDescription
        }
    }

    func devinArchive(_ session: DevinSessionSummary) async {
        do {
            let request = try devinRequest(path: "/v1/agents/sessions/\(session.id)/archive", method: "POST")
            _ = try await URLSession.shared.data(for: request)
            devinNotice = "Session \(session.id) archived."
            await devinLoadSessions()
        } catch {
            devinError = error.localizedDescription
        }
    }

    func saveKey() async {
        guard !busy, let provider = providerDefinitions.first(where: { $0.id == selectedProvider }), provider.credential_account != nil else { return }
        let providerID = provider.id
        // The active extra account gets its own Keychain item; nil keeps
        // the item every earlier build wrote (see hub_config.keychain_account).
        let account = keychainAccount(providerID, id: settings.providers[providerID]?.key_account)
        let key = secretDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { tell("Enter the provider API key first.", error: true); return }
        busy = true; defer { busy = false }
        await waitForCatalogueRefresh()
        do {
            // Validate the key slot against saved state, independently of any
            // pending model, endpoint, port or desktop configuration edits.
            let inspected = try await command("inspect")
            guard let raw = inspected["settings"],
                  let bytes = try? JSONSerialization.data(withJSONObject: raw),
                  let persisted = try? JSONDecoder().decode(RouteSettings.self, from: bytes) else {
                throw WorkerError(message: "Could not read saved settings before saving the key.")
            }
            var proposed = persisted
            if providerID != "mistral" { proposed.providers[providerID]?.credential_mode = "keychain" }
            proposed.providers[providerID]?.credential_revision += 1
            proposed.providers[providerID]?.key_account = settings.providers[providerID]?.key_account
            proposed.providers[providerID]?.key_accounts = settings.providers[providerID]?.key_accounts
            _ = try await command("validate", input: JSONEncoder().encode(proposed))
            // Invalidate account-scoped metadata before replacing the credential.
            // Even a subsequent settings-write failure cannot reuse the old account's list.
            let cacheName = providerID == "mistral" && proposed.providers[providerID]?.credential_mode != "keychain"
                ? "mistral.keychain.json" : providerID + ".json"
            let cache = root.appendingPathComponent("catalogues/" + cacheName)
            if FileManager.default.fileExists(atPath: cache.path) { try FileManager.default.removeItem(at: cache) }
            if providerID == "mistral" {
                let legacy = root.appendingPathComponent("catalog.json")
                if FileManager.default.fileExists(atPath: legacy.path) { try FileManager.default.removeItem(at: legacy) }
            }
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: hubKeychainService, kSecAttrAccount as String: account]
            let attributes: [String: Any] = [kSecValueData as String: Data(key.utf8)]
            var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                var entry = query; entry.merge(attributes) { _, new in new }
                entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(entry as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw WorkerError(message: "Keychain could not save the key (\(status)).") }
            var metadata: [String: Any] = [:]
            if let id = proposed.providers[providerID]?.key_account { metadata["key_account"] = id }
            else { metadata["key_account"] = NSNull() }
            if let accounts = proposed.providers[providerID]?.key_accounts {
                metadata["key_accounts"] = accounts.map { ["id": $0.id, "label": $0.label] }
            }
            let result: [String: Any]
            do {
                result = try await command("save-key-metadata", provider: providerID, input: JSONSerialization.data(withJSONObject: metadata))
            } catch {
                throw WorkerError(message: "Keychain saved the key, but its settings could not be saved. Click Save key again to retry. " + error.localizedDescription)
            }
            guard let raw = result["settings"], let bytes = try? JSONSerialization.data(withJSONObject: raw),
                  let saved = try? JSONDecoder().decode(RouteSettings.self, from: bytes),
                  let connection = saved.providers[providerID] else {
                throw WorkerError(message: "The key was saved, but settings could not be refreshed. Reconnect to reload them.")
            }
            secretDraft = ""; savedSettings = saved
            if providerID != "mistral" { settings.providers[providerID]?.credential_mode = connection.credential_mode }
            settings.providers[providerID]?.credential_revision = connection.credential_revision
            settings.providers[providerID]?.key_account = connection.key_account
            settings.providers[providerID]?.key_accounts = connection.key_accounts
            if let info = try? await command("inspect") { readCatalogue(info, modelsKey: "catalog") }
            if keyAccountStates[providerID] != nil { await checkKeyAccounts(providerID) }
            do {
                let catalogue = try await command("discover", provider: providerID)
                readCatalogue(catalogue, modelsKey: "models")
                providerRefreshIssues.removeValue(forKey: providerID)
                let count = availableModels.filter { $0.provider_id == providerID }.count
                tell("Key saved. \(count) \(provider.name) models are ready to choose. Active calls continue; existing API routes use the replacement on their next call. New desktop model selections apply on the next launch.")
            } catch {
                providerRefreshIssues[providerID] = error.localizedDescription
                tell("Key saved. Model discovery needs attention: " + error.localizedDescription, error: true)
            }
        } catch { tell(error.localizedDescription, error: true) }
    }

    func openVibe() {
        let connection = settings.providers["mistral"]
        let folder = connection?.cli_accounts?.first { $0.id == connection?.cli_account }?.config_dir
        openVibeAccount(folder: folder, setup: false)
    }

    private func openVibeAccount(folder: String?, setup: Bool) {
        Task {
            do {
                guard let executable = Self.findVibe() else { throw WorkerError(message: "Mistral Vibe was not found. Install Vibe, then try again.") }
                var script = shellQuote(executable) + (setup ? " --setup" : "")
                if let folder {
                    let prepared = try await command("prepare-vibe-account", provider: "mistral",
                                                     input: try JSONSerialization.data(withJSONObject: ["config_dir": folder, "setup": setup]))
                    guard let home = prepared["config_dir"] as? String, let key = prepared["key_name"] as? String else {
                        throw WorkerError(message: "The Vibe account folder could not be prepared.")
                    }
                    script = "export VIBE_HOME=\(shellQuote(home)) && unset MISTRAL_API_KEY \(shellQuote(key)) && cd \"$VIBE_HOME\" && " + script
                }
                openCliAccountTerminal(script)
            } catch { tell(error.localizedDescription, error: true) }
        }
    }

    // MARK: extra API keys

    /// Keychain account name for one of a provider's key slots; nil id is the
    /// default slot. Mirrors hub_config.keychain_account so the gateway reads
    /// the item the app wrote.
    func keychainAccount(_ provider: String, id: String?) -> String {
        let base = providerDefinitions.first { $0.id == provider }?.credential_account ?? provider.uppercased() + "_API_KEY"
        return id.map { base + "." + $0 } ?? base
    }

    /// Ask Keychain which of a provider's key slots hold a key. Sends the
    /// pane's current settings, so a just-added account shows up unsaved.
    func checkKeyAccounts(_ provider: String) async {
        guard !keyAccountsChecking.contains(provider) else { return }
        keyAccountsChecking.insert(provider); defer { keyAccountsChecking.remove(provider) }
        do {
            let result = try await command("key-accounts", provider: provider, input: try JSONEncoder().encode(settings))
            keyAccountStates[provider] = (result["accounts"] as? [[String: Any]] ?? []).map {
                KeyAccountState(id: $0["id"] as? String, label: $0["label"] as? String ?? "",
                                active: $0["active"] as? Bool ?? false, found: $0["found"] as? Bool ?? false)
            }
        } catch { tell(error.localizedDescription, error: true) }
    }

    /// Add an empty key slot and make it active, so the next pasted key
    /// lands in it. The name is edited inline.
    func addKeyAccount(_ provider: String) {
        var accounts = settings.providers[provider]?.key_accounts ?? []
        guard accounts.count < 8 else { return }
        var number = accounts.count + 2
        while accounts.contains(where: { $0.id == "account-\(number)" }) { number += 1 }
        let account = KeyAccount(id: "account-\(number)", label: "Account \(number)")
        accounts.append(account)
        settings.providers[provider]?.key_accounts = accounts
        settings.providers[provider]?.key_account = account.id
        keyAccountStates[provider]?.append(KeyAccountState(id: account.id, label: account.label, active: true, found: false))
    }

    /// Apply key-account metadata without saving unrelated pending edits or
    /// interrupting calls. The worker checks the primary slot already has a key.
    func saveKeyAccounts(_ provider: String) async {
        guard !busy, keyAccountProviders.contains(provider) else { return }
        busy = true; defer { busy = false }
        do {
            var metadata: [String: Any] = [:]
            if let id = settings.providers[provider]?.key_account { metadata["key_account"] = id }
            else { metadata["key_account"] = NSNull() }
            metadata["key_accounts"] = (settings.providers[provider]?.key_accounts ?? []).map { ["id": $0.id, "label": $0.label] }
            let result = try await command("save-key-accounts", provider: provider,
                                           input: JSONSerialization.data(withJSONObject: metadata))
            guard let raw = result["settings"], let bytes = try? JSONSerialization.data(withJSONObject: raw),
                  let persisted = try? JSONDecoder().decode(RouteSettings.self, from: bytes),
                  let connection = persisted.providers[provider] else {
                throw WorkerError(message: "Account settings were saved but could not be refreshed. Reconnect to reload them.")
            }
            savedSettings = persisted
            settings.providers[provider]?.key_account = connection.key_account
            settings.providers[provider]?.key_accounts = connection.key_accounts
            await checkKeyAccounts(provider)
            if connection.credential_mode == "keychain" {
                do {
                    let catalogue = try await command("discover", provider: provider)
                    readCatalogue(catalogue, modelsKey: "models")
                    providerRefreshIssues.removeValue(forKey: provider)
                } catch {
                    providerRefreshIssues[provider] = error.localizedDescription
                    tell("Primary key saved. Refresh its catalogue when available: " + error.localizedDescription, error: true)
                    return
                }
            }
            tell("Primary key saved. Existing API calls continue; the next call uses this key. Chat keeps its independently selected account.")
        } catch { tell(error.localizedDescription, error: true) }
    }

    /// Forget an extra key slot and delete its Keychain item; the default
    /// slot cannot be removed.
    func removeKeyAccount(_ provider: String, id: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: hubKeychainService,
                                    kSecAttrAccount as String: keychainAccount(provider, id: id)]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { tell("Keychain could not remove that key (\(status)).", error: true); return }
        var accounts = settings.providers[provider]?.key_accounts ?? []
        accounts.removeAll { $0.id == id }
        settings.providers[provider]?.key_accounts = accounts.isEmpty ? nil : accounts
        if settings.providers[provider]?.key_account == id { settings.providers[provider]?.key_account = nil }
        keyAccountStates[provider]?.removeAll { $0.id == id }
    }

    /// Ask each of a provider's CLI logins whether it is signed in. Sends the
    /// pane's current settings, so an account added but not yet saved is
    /// checked too.
    func checkCliAccounts(_ provider: String) async {
        guard !cliAccountsChecking.contains(provider) else { return }
        cliAccountsChecking.insert(provider); defer { cliAccountsChecking.remove(provider) }
        do {
            let result = try await command("cli-accounts", provider: provider, input: try JSONEncoder().encode(settings))
            cliAccountStates[provider] = (result["accounts"] as? [[String: Any]] ?? []).map {
                CliAccountState(id: $0["id"] as? String, label: $0["label"] as? String ?? "",
                                config_dir: $0["config_dir"] as? String, active: $0["active"] as? Bool ?? false,
                                state: $0["state"] as? String ?? "unknown", detail: $0["detail"] as? String ?? "")
            }
        } catch {
            tell(error.localizedDescription, error: true)
        }
    }

    /// Pick (or create) the config folder for another CLI login. The CLI signs
    /// in to it itself; the hub only stores the path.
    func addCliAccount(_ provider: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.showsHiddenFiles = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.message = provider == "mistral"
            ? "Choose or create a folder for this Mistral Vibe account, e.g. ~/.vibe-work. Use an empty folder for a new, separate login."
            : provider == "antigravity"
            ? "Choose or create a separate home for this Antigravity account, e.g. ~/.antigravity-work. Use an empty folder; the CLI will create .gemini inside it."
            : provider == "claude"
            ? "Choose or create a folder for this Claude account, e.g. ~/.claude-work. Claude Code keeps that account's login there."
            : provider == "devin-cli"
            ? "Choose or create an XDG data folder for this Devin account, e.g. ~/.devin-work. Devin keeps that account's login under <folder>/devin."
            : "Choose or create a folder for this Codex account, e.g. ~/.codex-lite. Codex keeps that account's login there."
        panel.prompt = "Use Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var accounts = settings.providers[provider]?.cli_accounts ?? []
        guard !accounts.contains(where: { $0.config_dir == url.path }) else {
            tell("That folder is already one of this provider’s accounts.", error: true); return
        }
        let name = url.lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let label = name.isEmpty ? "Account \(accounts.count + 2)" : String(name.prefix(60))
        let base = String(label.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
            .drop { $0 == "-" }.prefix(24))
        var id = base.isEmpty ? "account" : base
        var suffix = 2
        while accounts.contains(where: { $0.id == id }) { id = (base.isEmpty ? "account" : base) + "-\(suffix)"; suffix += 1 }
        accounts.append(CliAccount(id: id, label: label, config_dir: url.path))
        settings.providers[provider]?.cli_accounts = accounts
    }

    func removeCliAccount(_ provider: String, id: String) {
        var accounts = settings.providers[provider]?.cli_accounts ?? []
        accounts.removeAll { $0.id == id }
        settings.providers[provider]?.cli_accounts = accounts.isEmpty ? nil : accounts
        if settings.providers[provider]?.cli_account == id { settings.providers[provider]?.cli_account = nil }
        cliAccountStates[provider]?.removeAll { $0.id == id }
    }

    /// Open Terminal on the CLI's own browser sign-in, pointed at the
    /// account's folder. The CLI owns the whole OAuth flow and the login it
    /// leaves behind; nothing passes through the hub.
    func signInCliAccount(_ provider: String, folder: String?) {
        if provider == "antigravity" {
            Task {
                do {
                    let input = try JSONSerialization.data(withJSONObject: folder.map { ["config_dir": $0] } ?? [:])
                    let prepared = try await command("prepare-antigravity-account", provider: provider, input: input)
                    guard let script = prepared["script"] as? String else {
                        throw WorkerError(message: "Antigravity sign-in could not be prepared.")
                    }
                    openCliAccountTerminal(script)
                } catch { tell(error.localizedDescription, error: true) }
            }
            return
        }
        if provider == "mistral" {
            openVibeAccount(folder: folder, setup: true)
            return
        }
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let variable: String
        let login: String
        switch provider {
        case "claude":
            variable = "CLAUDE_CONFIG_DIR"
            login = "claude auth login && claude auth status"
        case "devin-cli":
            variable = "XDG_DATA_HOME"
            login = "devin auth login && devin auth status"
        default:
            variable = "CODEX_HOME"
            // Codex turns read the login from auth.json (see codex_cli_agent's
            // credentials-store override), so the sign-in stores it there too.
            login = "codex login -c " + quote("cli_auth_credentials_store=\"file\"") + " && codex login status"
        }
        let script = folder.map { "export \(variable)=\(quote($0)) && mkdir -p \"$\(variable)\" && " + login } ?? login
        openCliAccountTerminal(script)
    }

    private func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private func openCliAccountTerminal(_ script: String) {
        let escaped = script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if error != nil { tell("Terminal could not open. Run this yourself, then check again: " + script, error: true) }
    }
}

struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 18) { content }
            .padding(22).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.07), lineWidth: 1))
    }
}

struct StatusPill: View {
    let text: String
    var good: Bool
    var body: some View {
        HStack(spacing: 6) { Circle().fill(good ? Color.green : Color.secondary).frame(width: 6, height: 6); Text(text).font(.system(size: 11, weight: .medium)) }
            .padding(.horizontal, 10).padding(.vertical, 6).background(Color.white.opacity(0.055), in: Capsule())
    }
}

struct BridgeWindow: View {
    @ObservedObject var model: BridgeModel
    @State private var clientSelection: HubClientSelection = .both
    @State private var windowWidth: CGFloat = 1200
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 28) {
                HStack(spacing: 10) {
                    Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 27, weight: .semibold)).foregroundStyle(bridgeOrange)
                    VStack(alignment: .leading, spacing: 2) { Text("Provider").font(.system(size: 18, weight: .semibold)); Text("HUB PREVIEW").font(.system(size: 10, weight: .semibold)).tracking(2).foregroundStyle(.secondary) }
                }.padding(.top, 12)
                VStack(spacing: 5) {
                    ForEach(Page.allCases) { page in
                        Button { model.page = page } label: {
                            HStack(spacing: 11) { Image(systemName: page.icon).frame(width: 18); Text(page.rawValue).lineLimit(1); Spacer() }
                                .font(.system(size: 13, weight: model.page == page ? .semibold : .regular))
                                .padding(.horizontal, 12).padding(.vertical, 10)
                                .background(model.page == page ? Color.white.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain).foregroundStyle(model.page == page ? .primary : .secondary)
                    }
                }
                Spacer()
                VStack(alignment: .leading, spacing: 9) {
                    StatusPill(text: model.running ? "Gateway ready" : model.gatewayState, good: model.running)
                    Text("\(hubVersion) · PROVIDER HUB").font(.system(size: 9, weight: .medium)).tracking(1).foregroundStyle(.tertiary)
                }
            }.padding(20).frame(width: 200).background(Color.black.opacity(0.15))
            Rectangle().fill(Color.white.opacity(0.07)).frame(width: 1)
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        header
                        switch model.page {
                        case .connection: ProviderPage(model: model)
                        case .models, .config:
                            HubClientWorkspace(model: model, selection: $clientSelection, allowsSplit: windowWidth >= 1080, configuration: model.page == .config)
                        case .activity: activityPage
                        }
                    }.padding(30).disabled(model.busy)
                }
                if model.page == .models || model.page == .config { settingsSaveBar }
                if !model.notice.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: model.noticeIsError ? "exclamationmark.circle" : (model.noticeIsWarning ? "exclamationmark.triangle" : "checkmark.circle"))
                            .foregroundStyle(model.noticeIsError ? Color.orange : (model.noticeIsWarning ? Color.yellow : .green))
                        Text(model.notice).font(.system(size: 12)).lineSpacing(3).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        Button { model.notice = "" } label: { Image(systemName: "xmark").font(.system(size: 10)) }.buttonStyle(.plain).foregroundStyle(.secondary)
                    }.padding(16).background(Color.white.opacity(0.045)).overlay(alignment: .top) { Divider() }
                }
            }.frame(maxWidth: .infinity)
        }.background(Color(red: 0.095, green: 0.098, blue: 0.102)).accentColor(bridgeOrange)
            .frame(minWidth: 870, idealWidth: 1200, minHeight: 680, idealHeight: 820)
            .background(GeometryReader { proxy in
                Color.clear.onAppear { windowWidth = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, width in windowWidth = width }
            })
    }

    private var settingsSaveBar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.changed ? "Unsaved changes" : "All changes saved").font(.system(size: 12, weight: .medium))
                Text(model.settingsSaveBlocker ?? "App preferences apply on the next launch.")
                    .font(.system(size: 11)).foregroundStyle(model.settingsSaveBlocker == nil ? Color.secondary : Color.orange)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button {
                Task { await model.saveFromUI() }
            } label: {
                Text("Save changes").foregroundStyle(HubTheme.Control.ink)
            }
                .buttonStyle(.borderedProminent)
                .tint(HubTheme.Accent.brand)
                .disabled(model.busy || !model.changed || model.settingsSaveBlocker != nil)
        }.padding(.horizontal, 24).padding(.vertical, 13)
            .background(Color.white.opacity(0.045)).overlay(alignment: .top) { Divider() }
    }

    var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 7) {
                Text(model.page.rawValue).font(.system(size: 27, weight: .semibold))
                Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer()
            if model.busy { ProgressView().controlSize(.small).padding(.top, 8) }
        }.padding(.bottom, 2)
    }

    var subtitle: String {
        switch model.page {
        case .connection: return "Connect model providers for your desktop apps."
        case .models: return "Choose what appears in each desktop app."
        case .config: return "Set up each app and your shared gateway."
        case .activity: return "Requests through your local gateway."
        }
    }

    var activityPage: some View {
        VStack(spacing: 18) {
            HStack(spacing: 12) { metric("Completed", model.completed); metric("In progress", model.activeRequests); metric("Tokens used", model.inputTokens + model.outputTokens) }
            Panel {
                HStack { Text("Recent requests").font(.headline); Spacer(); Text("Content stays out of logs").font(.caption).foregroundStyle(.secondary) }
                if model.activity.isEmpty {
                    VStack(spacing: 12) { Image(systemName: "waveform.path").font(.system(size: 35, weight: .light)).foregroundStyle(.tertiary); Text("Ready for your first request").font(.system(size: 14, weight: .medium)); Text("Test a model or launch a desktop session to see activity here.").font(.caption).foregroundStyle(.secondary) }.frame(maxWidth: .infinity).padding(.vertical, 44)
                } else {
                    ForEach(model.activity) { entry in
                        HStack(spacing: 10) {
                            Image(systemName: entry.event == "completed" ? "checkmark.circle.fill" : entry.event == "cancelled" ? "stop.circle" : entry.event == "compacted" ? "arrow.down.circle" : "exclamationmark.circle").foregroundStyle(entry.event == "completed" ? Color.green : entry.event == "compacted" ? Color.blue : .orange)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(model.modelLabel(entry.model)).font(.system(size: 12, weight: .medium)).help(entry.model)
                                Text(entry.event.capitalized + (entry.status.map { " · HTTP \($0)" } ?? "")).font(.caption).foregroundStyle(.secondary)
                                if let usage = entry.usage {
                                    Text(entry.sourceSummary).font(.caption).foregroundStyle(.secondary)
                                    Text(usage.summary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(); Text(String(entry.time.dropFirst(11).prefix(8))).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            HStack { Text("Counters cover this gateway run. Usage is reported by each provider.").font(.caption).foregroundStyle(.secondary); Spacer(); Button("Open data folder") { NSWorkspace.shared.open(model.root) } }
        }
    }

    func metric(_ label: String, _ number: Int) -> some View {
        VStack(alignment: .leading, spacing: 9) { Text(label).font(.caption).foregroundStyle(.secondary); Text(number.formatted()).font(.system(size: 25, weight: .medium, design: .rounded)) }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading).background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    var model: BridgeModel!
    var statusItem: NSStatusItem!
    /// The one window, with a part each for Code (Chat), Tasks, Lanes and Settings (the Hub).
    var window: NSWindow!
    var content: HubWindowContent!
    var tabs: HubWindowTabs!
    /// Which Settings section shows; Providers is its first.
    let settingsNavigation = HubSettingsNavigation()
    var chatModel: ChatModel!
    /// The Tasks board over Code's chats (ChatTasksModel.swift); it talks to
    /// the same worker through chatModel.
    var tasksModel: ChatTasksModel!
    var readyToQuit = false
    /// From showing the window until it closes; minimising keeps it open.
    var windowOpen = false
    /// Chat counts as open, for the gateway's keep-alive rules, from the first
    /// time Code shows until the window closes, as the Chat window did while
    /// it stayed open behind the Hub.
    var chatOpen = false { didSet { model.chatWindowOpen = chatOpen } }
    var tabMenuItems: [HubWindowTab: NSMenuItem] = [:]
    /// File › New Window's extra Code windows, each its own Chat Host client.
    var codeWindows: [HubCodeWindowController] = []
    let projectRequest = HubProjectRequest()
    static let frameName = "ProviderHubWindow"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        ChatSkySettings.migrateDefaults()
        HubTheme.Appearance.apply()
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: hubName)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self; appMenu.addItem(settingsItem); appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit " + hubName, action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem); appItem.submenu = appMenu; mainMenu.addItem(appItem)
        let fileItem = NSMenuItem()
        fileItem.submenu = HubFileMenu.menu(target: self); mainMenu.addItem(fileItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            editMenu.addItem(NSMenuItem(title: title, action: Selector(action), keyEquivalent: key))
        }
        editItem.submenu = editMenu; mainMenu.addItem(editItem)
        let viewItem = NSMenuItem()
        let viewMenu = ChatZoomCommands.shared.menu()
        // ⌘1, ⌘2 and ⌘3 do what the switch at the top of the sidebar does; ⌘,
        // (in the app menu) opens Settings.
        for (index, tab) in HubWindowTab.switchable.enumerated() {
            let item = NSMenuItem(title: tab.title, action: #selector(chooseTab(_:)), keyEquivalent: String(index + 1))
            item.target = self; item.representedObject = tab.rawValue
            viewMenu.insertItem(item, at: index); tabMenuItems[tab] = item
        }
        viewMenu.insertItem(.separator(), at: HubWindowTab.switchable.count)
        viewItem.submenu = viewMenu; mainMenu.addItem(viewItem)
        NSApp.mainMenu = mainMenu
        model = BridgeModel()
        chatModel = ChatModel(bridge: model)
        // onActivity fires on every hasActiveWork transition; a surface
        // change re-reads it so work left in another chat still counts.
        let mirrorActivity: (Bool) -> Void = { [weak self] working in
            self?.model.chatWorking = working
            self?.model.chatHasActiveWork = working
            self?.model.noteActivityChange()
        }
        chatModel.onActivity = mirrorActivity
        chatModel.onSurfaceChange = { [weak self] in
            guard let self else { return }
            // Re-read on surface change so a session switch that leaves
            // active work behind still flips the slot.
            self.model.chatHasActiveWork = self.chatModel.hasActiveWork
            self.model.noteActivityChange()
            self.applyWindowStyle()
        }
        // A chat is seen only while the window shows Code or Lanes in front
        // of the user. What a chat raises out of sight becomes a
        // notification, and a click on one comes back to that chat.
        chatModel.isFrontmost = { [weak self] in
            guard let self, let window = self.window else { return false }
            return NSApp.isActive && window.occlusionState.contains(.visible) && self.tabs?.current.showsChat == true
        }
        chatModel.onAttention = { ChatNotifications.shared.post($0) }
        ChatNotifications.shared.open = { [weak self] chat in
            guard let self else { return }
            // Lanes shows what a chat wants of its user as well as Code does,
            // so someone working there stays there.
            if self.tabs.current != .lanes { self.tabs.select(.code) }
            self.present(); self.chatModel.select(chat)
        }
        tasksModel = ChatTasksModel(chat: chatModel)
        // "Open in Code" on the board: the same way back as a notification's.
        tasksModel.openInCode = { [weak self] chat in
            guard let self else { return }
            self.tabs.select(.code); self.present(); self.chatModel.select(chat)
        }
        model.onGatewayStarted = { [weak self] in
            guard let self else { return }
            self.model.noteActivityChange()
            Task { @MainActor in
                await self.chatModel.start()
                self.chatModel.autoStartRemoteIfConfigured()
            }
        }
        tabs = HubWindowTabs()
        // Overlap persistent ChatHost socket attach and detached gateway probe with
        // AppKit/SwiftUI window setup when launching directly into a part that uses it.
        if tabs.current.usesChat {
            chatOpen = true
            Task { @MainActor in await self.chatModel.start() }
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: hubName)
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.toolTip = hubName
        let menu = NSMenu(); menu.delegate = self; statusItem.menu = menu
        // Both halves draw their own title row in the hidden title bar's band.
        window = HubWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 700),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        window.title = hubName; window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        content = HubWindowContent()
        window.contentView = content
        tabs.onSelect = { [weak self] tab in
            guard let self else { return }
            self.applyTab()
            // Tasks and Lanes draw Code's chats from the same worker, so they
            // bring Chat up exactly as Code does.
            if tab.usesChat { self.openChat() }
        }
        applyTab()
        // One remembered frame. The first launch after the merge takes the
        // Chat window's, the only one saved before.
        if !window.setFrameUsingName(Self.frameName), !window.setFrameUsingName("ProviderHubChat") { window.center() }
        window.setFrameAutosaveName(Self.frameName)
        growToMinimum()
        present()
        HubPlanLimits.shared.connect(root: model.root, showing: { [weak self] in
            self?.window?.occlusionState.contains(.visible) == true
        }, run: { [weak self] input in _ = try await self?.model.command("plan-limits", input: input) })
        Task { await HubPlanLimits.shared.follow() }
        HubUpdater.shared.start(python: model.python, worker: model.helper.deletingLastPathComponent(), root: model.root) { [weak self] in
            guard let self else { return "Provider Hub is closing." }
            return self.updateRestartBlocker()
        }
    }

    func updateRestartBlocker() -> String? {
        let desktopIDs: Set<String> = ["com.openai.codex", "com.openai.chat", "com.anthropic.claudefordesktop"]
        return HubUpdateRestartPolicy.blocker(
            desktopOpen: NSWorkspace.shared.runningApplications.contains { !$0.isTerminated && desktopIDs.contains($0.bundleIdentifier ?? "") },
            activeWork: model.activeRequests > 0 || model.busy || model.chatWorking || chatModel.hasBackgroundDaemonWork,
            unsavedSettings: model.changed, drafts: chatModel.hasUnsentDrafts)
    }

    /// What every part needs from the window: the switch, the hub model for
    /// its title-row controls, and the way into Settings.
    var windowContext: HubWindowContext {
        HubWindowContext(tabs: tabs, hub: model, tasks: tasksModel, settings: settingsNavigation,
                         attention: { [weak self] in self?.noticeAttention() })
    }

    /// Show the selected part. Each part is built the first time it is
    /// needed and kept from then on, like the Chat window Code replaces; a
    /// part is always installed before it shows, so the window is never blank.
    func applyTab() {
        let tab = tabs.current
        if tab == .settings, !content.has(.settings) {
            content.install(HubSettingsPart(tabs: tabs, navigation: settingsNavigation, hub: model, chat: chatModel)
                .environment(\.hubWindow, windowContext), for: .settings)
        }
        // Lanes runs Code's threads, so Code is installed behind it: Code's
        // browser answers a lane's tools, and Open in Code is immediate.
        if tab.showsChat, !content.has(.code) {
            content.install(ChatWindow(model: chatModel).modifier(HubNewProjectSheet(request: projectRequest, model: chatModel))
                .environment(\.hubWindow, windowContext), for: .code)
        }
        if tab == .tasks, !content.has(.tasks) {
            content.install(ChatTasksPart(model: tasksModel, chat: chatModel).environment(\.hubWindow, windowContext), for: .tasks)
        }
        if tab == .lanes, !content.has(.lanes) {
            content.install(ChatLanesPart(model: chatModel).environment(\.hubWindow, windowContext), for: .lanes)
        }
        content.show(tab)
        chatModel.lanesInFront = tab == .lanes
        if tab.showsChat {
            chatModel.markFrontChatRead()
            // The other part's composer holds the same draft.
            chatModel.resyncComposers()
        }
        // The zoom commands act on Chat's text, so only while it shows, and
        // the pane commands on Code's panes.
        ChatZoomCommands.shared.window = tab.showsChat ? window : nil
        ChatPaneCommands.shared.showing = tab == .code
        for (item, menuItem) in tabMenuItems { menuItem.state = item == tab ? .on : .off }
        window.minSize = minimumSize
        growToMinimum()
        applyWindowStyle()
    }

    /// Each part's own minimum, including the band that holds the switch:
    /// Code's narrow layout hides its rail, and Settings needs a little more
    /// width for its sidebar beside the provider cards.
    var minimumSize: NSSize {
        if tabs.current == .code { return NSSize(width: 720, height: 536) }
        // The board's narrow layout hides the Inbox, as Code hides its rail.
        if tabs.current == .tasks { return NSSize(width: 720, height: 536) }
        if tabs.current == .lanes { return NSSize(width: 720, height: 536) }
        return NSSize(width: 760, height: 536)
    }

    /// A switch to a half with a larger minimum grows the window from its
    /// top-left corner, which keeps the switch where it was.
    func growToMinimum() {
        var frame = window.frame
        guard frame.width < window.minSize.width || frame.height < window.minSize.height else { return }
        let top = frame.maxY
        frame.size = NSSize(width: max(frame.width, window.minSize.width), height: max(frame.height, window.minSize.height))
        frame.origin.y = top - frame.height
        window.setFrame(frame, display: true)
    }

    /// One surface preference for every part.
    func applyWindowStyle() {
        guard let window, tabs != nil else { return }
        let glass = HubTheme.WindowStyle.mode == .glass
        window.isOpaque = !glass
        window.backgroundColor = glass ? .clear : .windowBackgroundColor
        for extra in codeWindows { extra.applyWindowStyle() }
    }

    @objc func showQuickComposer() { model.quickPanel.show() }

    @objc func chooseSystemAppearance() { chooseAppearance(.system) }
    @objc func chooseLightAppearance() { chooseAppearance(.light) }
    @objc func chooseDynamicAppearance() { chooseAppearance(.dynamic) }
    @objc func chooseDarkAppearance() { chooseAppearance(.dark) }
    func chooseAppearance(_ mode: HubTheme.Appearance.Mode) {
        HubTheme.Appearance.mode = mode
        HubTheme.Appearance.apply()
    }

    /// Bring the window forward on whichever half it shows. The app lives in
    /// the menu bar (LSUIElement); while its window is open it joins the Dock
    /// with the real icon, and windowWillClose returns it to the menu bar.
    func present() {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        windowOpen = true
        if tabs.current.usesChat { openChat() }
    }
    /// Providers & Settings: Settings, on its Providers section.
    @objc func showWindow() { settingsNavigation.section = .providers; tabs.select(.settings); present() }
    /// ⌘,: Settings, on the section it was left at.
    @objc func showSettings() { tabs.select(.settings); present() }
    /// Where a launch or gateway notice is seen. Both halves show hub notices,
    /// so an open window keeps its half and is not brought forward over the
    /// app a launch just opened; a closed window reopens where it was left.
    func noticeAttention() {
        guard !windowOpen else { return }
        present()
    }
    /// Chat with Model: the Code half. Asking again while Chat is already
    /// open reconnects it, as reopening the Chat window always did.
    @objc func showChat() {
        let reconnect = chatOpen
        tabs.select(.code); present()
        if reconnect { Task { await chatModel.start() } }
    }
    /// File › New Chat: a new chat in the Code window in front, the main one
    /// unless an extra Code window is key. Lanes starts its own.
    @objc func newChatFromMenu() {
        if let extra = codeWindows.first(where: { $0.window.isKeyWindow }) { extra.model.newChat(); return }
        if tabs.current != .lanes { tabs.select(.code) }
        present(); chatModel.newChat()
    }
    /// File › New Window: another Code window on the same Chat Host.
    @objc func newCodeWindow() {
        let extra = HubCodeWindowController(
            hub: model, tasks: tasksModel, settings: settingsNavigation,
            cascadeFrom: codeWindows.last?.window ?? (windowOpen ? window : nil),
            route: { [weak self] tab in self?.tabs.select(tab); self?.present() },
            attention: { [weak self] in self?.noticeAttention() })
        extra.onClose = { [weak self] closed in
            guard let self else { return }
            self.codeWindows.removeAll { $0 === closed }
            if !self.windowOpen && self.codeWindows.isEmpty { NSApp.setActivationPolicy(.accessory) }
        }
        codeWindows.append(extra)
        extra.show()
    }
    /// File › New Project…: Code's New Project sheet in the main window.
    @objc func newProjectFromMenu() {
        tabs.select(.code); present()
        projectRequest.showing = true
    }
    /// The Code window File › Open Check Report… acts on, and its chat.
    private var checkReportModel: ChatModel { codeWindows.first { $0.window.isKeyWindow }?.model ?? chatModel }
    /// File › Open Check Report…: a visual-verify report beside the chat on
    /// screen. The way in for a workspace with no Checks tab yet.
    @objc func openCheckReport() {
        let target = checkReportModel
        if target === chatModel { tabs.select(.code); present() }
        if let url = ChatEvidencePicker.choose(in: target.selected?.workspace) { target.openCheckReport(url) }
    }
    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(openCheckReport) else { return true }
        let target = checkReportModel
        return !target.atHome && target.checkReportKey != nil
    }
    /// File › Preferences…: Settings › General.
    @objc func showPreferences() { settingsNavigation.section = .general; tabs.select(.settings); present() }
    /// File › Model Usage…: Settings › Model Usage.
    @objc func showModelUsage() { settingsNavigation.section = .modelUsage; tabs.select(.settings); present() }
    @objc func chooseTab(_ sender: NSMenuItem) {
        guard let tab = (sender.representedObject as? String).flatMap(HubWindowTab.init(rawValue:)) else { return }
        tabs.select(tab); present()
    }
    /// Code's first showing in an open window brings Chat and the gateway up,
    /// as opening the Chat window did. Later switches leave both alone, so a
    /// gateway stopped from either half stays stopped.
    func openChat() {
        guard windowOpen, !chatOpen else { return }
        chatOpen = true
        Task { await chatModel.start() }
    }
    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        windowOpen = false; chatOpen = false
        if codeWindows.isEmpty { NSApp.setActivationPolicy(.accessory) }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { present() }
        return true
    }
    /// Back in front of the window, the user has seen the chat it shows:
    /// when the app comes forward, and when its window comes into view.
    func applicationDidBecomeActive(_ notification: Notification) {
        HubTheme.Appearance.apply()
        chatModel?.markFrontChatRead()
    }
    func windowDidChangeOcclusionState(_ notification: Notification) { chatModel?.markFrontChatRead() }
    @objc func launchClaude() { model.perform({ await self.model.launchClaude() }, attention: { [weak self] in self?.noticeAttention() }) }
    @objc func launchCodex() { model.perform({ await self.model.launchCodex() }, attention: { [weak self] in self?.noticeAttention() }) }
    @objc func launchVibe() { model.perform({ await self.model.launchVibe() }, attention: { [weak self] in self?.noticeAttention() }) }
    @objc func toggleGateway() { Task { await model.toggleGateway() } }
    @objc func openVibe() { model.openVibe() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func restore() { Task { await model.restore() } }

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()
        let title = NSMenuItem(title: "\(hubName) · \(model.gatewayState)", action: nil, keyEquivalent: ""); title.isEnabled = false; menu.addItem(title)
        menu.addItem(.separator())
        add(menu, "Launch Claude…", #selector(launchClaude), "l")
        add(menu, "Launch Codex / ChatGPT…", #selector(launchCodex), "")
        add(menu, "Launch Vibe…", #selector(launchVibe), "")
        add(menu, "Chat with Model…", #selector(showChat), "k")
        if model.settings.codex_quick_composer && model.codexAccentInput != nil {
            add(menu, "Recent chats…", #selector(showQuickComposer), "")
        }
        add(menu, "Providers & Settings…", #selector(showWindow), ",")
        let appearanceItem = NSMenuItem(title: "Appearance", action: nil, keyEquivalent: "")
        let appearanceMenu = NSMenu(title: "Appearance")
        for (mode, action) in [(HubTheme.Appearance.Mode.system, #selector(chooseSystemAppearance)),
                               (.light, #selector(chooseLightAppearance)), (.dark, #selector(chooseDarkAppearance)),
                               (.dynamic, #selector(chooseDynamicAppearance))] {
            let item = NSMenuItem(title: mode.title, action: action, keyEquivalent: ""); item.target = self
            item.state = HubTheme.Appearance.mode == mode ? .on : .off; appearanceMenu.addItem(item)
        }
        appearanceItem.submenu = appearanceMenu; menu.addItem(appearanceItem)
        add(menu, "Open Mistral Vibe", #selector(openVibe), "")
        menu.addItem(.separator())
        add(menu, model.running ? "Stop Gateway" : "Start Gateway", #selector(toggleGateway), "")
        if model.recoveryNeeded { add(menu, "Restore Previous Claude Setup", #selector(restore), "") }
        menu.addItem(.separator())
        add(menu, "Quit " + hubName, #selector(quit), "q")
    }

    func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; menu.addItem(item)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if readyToQuit { return .terminateNow }
        if HubUpdater.shared.working { return .terminateCancel }
        if HubUpdater.shared.restartRequested, let reason = updateRestartBlocker() {
            HubUpdater.shared.deferRestart(reason)
            return .terminateCancel
        }
        model.updateClaudeRunning()
        model.updateCodexRunning()
        if model.desktopOwnedHarnessRunning {
            let alert = NSAlert()
            alert.messageText = "A desktop session is using " + hubName
            alert.informativeText = "Quit the desktop sessions using this gateway so their previous configuration can be restored and active work can finish."
            alert.addButton(withTitle: "Keep Provider Hub Open")
            alert.runModal()
            return .terminateCancel
        }
        let persistentHost = chatModel.attachedToPersistentHost
        let hasActiveWork = model.activeRequests > 0 || model.chatWorking || chatModel.hasBackgroundDaemonWork
        if model.busy || (!persistentHost && hasActiveWork) {
            model.tell("Wait for the current operation to finish before quitting.", error: true); showWindow(); return .terminateCancel
        }
        var keepDaemonsRunning = false
        if persistentHost && hasActiveWork && !HubUpdater.shared.restartRequested {
            let alert = NSAlert()
            alert.messageText = "Active work is still running"
            alert.informativeText = "Chat runs, approvals, questions, background processes, or gateway requests are still active. You can quit Provider Hub while the background Chat Host finishes them, or keep Provider Hub open."
            alert.addButton(withTitle: "Keep Provider Hub Open")
            alert.addButton(withTitle: "Quit and Keep Chats Running")
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
            keepDaemonsRunning = true
        }
        // When quitting while idle, idle daemons are stopped cleanly so Quit
        // truly exits; warn about banked scheduled messages just as before.
        let banked = keepDaemonsRunning ? 0 : chatModel.chats.reduce(0) { $0 + ($1.scheduledCount ?? 0) }
        if banked > 0, !HubUpdater.shared.restartRequested, !UserDefaults.standard.bool(forKey: "chatScheduledQuitNoteHidden") {
            let alert = NSAlert()
            alert.messageText = banked == 1 ? "A scheduled message is waiting" : "\(banked) scheduled messages are waiting"
            alert.informativeText = "Provider Hub sends scheduled messages only while it is running. One that falls due while it is quit is sent as soon as it opens again."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Keep Open")
            alert.showsSuppressionButton = true
            let answer = alert.runModal()
            if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: "chatScheduledQuitNoteHidden") }
            if answer != .alertFirstButtonReturn { return .terminateCancel }
        }
        model.shuttingDown = true
        if persistentHost { chatModel.detach() } else { chatModel.shutdown() }
        for extra in codeWindows { extra.detach() }
        Task {
            if model.codexRecoveryNeeded && !model.codexRunning {
                do { _ = try await model.command("codex-restore"); model.codexRecoveryNeeded = false }
                catch {
                    model.shuttingDown = false
                    if HubUpdater.shared.restartRequested { HubUpdater.shared.deferRestart("Click Restart to retry after recovery.") }
                    if persistentHost { Task { await self.chatModel.start() } }
                    model.tell(error.localizedDescription, error: true); showWindow(); NSApp.reply(toApplicationShouldTerminate: false); return
                }
            }
            if model.recoveryNeeded && !model.claudeRunning {
                do { _ = try await model.command("restore"); model.recoveryNeeded = false }
                catch {
                    model.shuttingDown = false
                    if HubUpdater.shared.restartRequested { HubUpdater.shared.deferRestart("Click Restart to retry after recovery.") }
                    if persistentHost { Task { await self.chatModel.start() } }
                    model.tell(error.localizedDescription, error: true); showWindow(); NSApp.reply(toApplicationShouldTerminate: false); return
                }
            }
            if HubUpdater.shared.restartRequested {
                // Never replace the bundle while a detached Host or gateway is still
                // running from it: both must retire cleanly while idle before launchInstaller().
                if let blocker = await model.stopDetachedServicesIfIdle() {
                    model.shuttingDown = false
                    HubUpdater.shared.deferRestart(blocker)
                    if persistentHost { Task { await self.chatModel.start() } }
                    model.tell(blocker, error: true); showWindow()
                    NSApp.reply(toApplicationShouldTerminate: false); return
                }
                if model.gatewayProcess != nil { await model.stopGateway() }
            } else if keepDaemonsRunning {
                // User explicitly chose to quit the UI window while keeping active runs alive.
            } else if persistentHost || model.gatewayDetached {
                // Normal idle Quit stops idle daemons so Quit leaves no background processes.
                // Using --if-idle still protects any concurrent external client request.
                _ = await model.stopDetachedServicesIfIdle()
                if model.gatewayProcess != nil { await model.stopGateway() }
            } else {
                await model.stopGateway()
            }
            do { try HubUpdater.shared.launchInstaller() }
            catch {
                model.shuttingDown = false
                HubUpdater.shared.deferRestart("Click Restart to retry.")
                if persistentHost { Task { await self.chatModel.start() } }
                model.tell(error.localizedDescription, error: true); showWindow()
                NSApp.reply(toApplicationShouldTerminate: false); return
            }
            readyToQuit = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct MistralBridgeMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
