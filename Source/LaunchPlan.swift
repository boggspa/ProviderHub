// The Hub's launch orchestration for the shared gateway: which pending
// settings may be written while peers are served, when the gateway must be
// refreshed, and when an idle gateway may stop. Claude Desktop, Codex /
// ChatGPT Desktop and Chat share one gateway, so a launch must not refuse
// an adjacent app merely because a peer is busy, must never stop the gateway
// under in-flight work, and must never rewrite a live
// app's profile.
//
// This file holds the production code paths themselves. BridgeModel conforms
// to LaunchHost and supplies the AppKit/worker primitives; test_launch_plan.py
// compiles this file against a scripted host and drives the same methods.

import Foundation

/// The category of a pending settings change, which decides who must be idle
/// before it is written.
enum ChangeKind: String, Equatable {
    case unchanged
    /// Read live or at the next activation; never needs a gateway restart.
    case prefs
    /// Only Codex / ChatGPT's selection or desktop preferences.
    case codexOnly
    /// Only Vibe's selection.
    case vibeOnly
    /// Only Antigravity's selection.
    case antigravityOnly
    /// Claude's model selection (mappings, catalogue, branding).
    case claudeRouting
    /// More than one selection.
    case mixed
    /// The port or a provider connection. The running gateway listens on the
    /// saved port; a launch defers a port edit while the listener is running.
    /// Provider connection changes can be loaded by a routing refresh.
    case shared
}

/// Providers whose connection differs, by the same rule as `classifyChange`:
/// the CLI accounts are read on every turn, so a change there is not one.
func changedConnections(_ settings: RouteSettings, from saved: RouteSettings) -> Set<String> {
    Set(Set(settings.providers.keys).union(saved.providers.keys).filter { id in
        var mine = settings.providers[id]
        mine?.cli_accounts = saved.providers[id]?.cli_accounts
        mine?.cli_account = saved.providers[id]?.cli_account
        return mine != saved.providers[id]
    })
}

func classifyChange(_ settings: RouteSettings, from saved: RouteSettings) -> ChangeKind {
    if settings == saved { return .unchanged }
    // The gateway re-reads the active CLI account on every turn, so adding,
    // renaming or switching accounts is a preference, not a connection.
    var connections = settings.providers
    for id in connections.keys {
        connections[id]?.cli_accounts = saved.providers[id]?.cli_accounts
        connections[id]?.cli_account = saved.providers[id]?.cli_account
    }
    if settings.port != saved.port || connections != saved.providers { return .shared }
    var mine = settings
    mine.codex_model = saved.codex_model
    mine.codex_catalogue = saved.codex_catalogue
    mine.codex_chatgpt_account = saved.codex_chatgpt_account
    mine.codex_apply_patch_all = saved.codex_apply_patch_all
    mine.codex_apply_patch = saved.codex_apply_patch
    mine.codex_apply_patch_exclude = saved.codex_apply_patch_exclude
    mine.codex_accent_slider = saved.codex_accent_slider
    mine.codex_quick_composer = saved.codex_quick_composer
    mine.codex_quick_composer_window = saved.codex_quick_composer_window
    mine.codex_hide_usage_banner = saved.codex_hide_usage_banner
    mine.codex_unlock_composer = saved.codex_unlock_composer
    mine.codex_goal_budget = saved.codex_goal_budget
    mine.codex_subagent_rank = saved.codex_subagent_rank
    mine.codex_subagent_route = saved.codex_subagent_route
    let codexChanged = mine != settings
    var withoutVibe = mine
    withoutVibe.vibe_catalogue = saved.vibe_catalogue
    withoutVibe.vibe_model = saved.vibe_model
    withoutVibe.vibe_accent = saved.vibe_accent
    let vibeChanged = withoutVibe != mine
    var withoutAntigravity = withoutVibe
    withoutAntigravity.antigravity_catalogue = saved.antigravity_catalogue
    withoutAntigravity.antigravity_model = saved.antigravity_model
    withoutAntigravity.antigravity_accent = saved.antigravity_accent
    let antigravityChanged = withoutAntigravity != withoutVibe
    var prefsOnly = withoutAntigravity
    prefsOnly.providers = saved.providers  // only CLI accounts can differ here
    prefsOnly.auto_stop = saved.auto_stop
    prefsOnly.auto_mode = saved.auto_mode
    prefsOnly.claude_features = saved.claude_features
    prefsOnly.claude_code_settings = saved.claude_code_settings
    prefsOnly.claude_workflows = saved.claude_workflows
    // The Code tab reads its helper models from the file on each delegation.
    prefsOnly.chat_subagents = saved.chat_subagents
    if prefsOnly == saved {
        let changed = [codexChanged, vibeChanged, antigravityChanged].filter { $0 }
        if changed.count > 1 { return .mixed }
        if codexChanged { return .codexOnly }
        if vibeChanged { return .vibeOnly }
        if antigravityChanged { return .antigravityOnly }
        return .prefs
    }
    return (codexChanged || vibeChanged || antigravityChanged) ? .mixed : .claudeRouting
}

enum LaunchSurface {
    case claude, codex, vibe, antigravity

    var label: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex / ChatGPT"
        case .vibe: return "Vibe"
        case .antigravity: return "Antigravity"
        }
    }
    var otherLabel: String {
        switch self {
        case .claude: return "Codex / ChatGPT"
        case .codex: return "Claude"
        case .vibe: return "Claude and Codex / ChatGPT"
        case .antigravity: return "Claude, Codex / ChatGPT and Vibe"
        }
    }
    /// The prepare command's result key for the snapshot this surface needs,
    /// and the gateway's own value for it.
    var preparedKey: String { self == .claude ? "catalogue_fingerprint" : "catalogue_digest" }
    /// The key the gateway's refresh endpoint checks this surface's snapshot
    /// against. It is the gateway's own name for the digest, not the prepare
    /// command's.
    var refreshKey: String {
        switch self {
        case .claude: return "catalogue_fingerprint"
        case .codex: return "codex_catalogue_digest"
        case .vibe: return "vibe_catalogue_digest"
        case .antigravity: return "antigravity_catalogue_digest"
        }
    }
    func serving(_ status: GatewayStatus) -> String? {
        switch self {
        case .claude: return status.fingerprint
        case .codex: return status.digest
        case .vibe: return status.vibeDigest
        case .antigravity: return status.antigravityDigest
        }
    }
}

/// The parts of `/_bridge/status` the launch flow reads. `active` is the
/// gateway's global in-flight count; it is not attributed to any one app.
struct GatewayStatus {
    var active: Int?
    var fingerprint: String?
    var digest: String?
    var vibeDigest: String? = nil
    var antigravityDigest: String? = nil
}

struct LaunchRefusal: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
protocol LaunchHost: AnyObject {
    var busy: Bool { get set }
    var running: Bool { get }
    var activeRequests: Int { get set }
    var settings: RouteSettings { get set }
    var savedSettings: RouteSettings { get set }
    var chatWindowOpen: Bool { get }
    var chatWorking: Bool { get }
    var chatHasActiveWork: Bool { get }
    /// The providers Chat's working turns run on; nil when that is not known.
    var chatProviders: Set<String>? { get }
    /// Running on the profile the Hub activated for this gateway.
    var claudeLive: Bool { get }
    var codexLive: Bool { get }
    var vibeLive: Bool { get }
    var antigravityLive: Bool { get }
    func refreshDesktopState()
    func waitForCatalogueRefresh() async
    /// Persist `settings` and make it the saved state.
    func writeSettings() async throws
    /// nil when the gateway answered but not with a readable status.
    func gatewayStatus() async throws -> GatewayStatus?
    func startGateway() async throws
    func stopGateway() async
    func refreshGateway(_ surface: LaunchSurface, expected: String) async throws -> GatewayStatus?
    /// Have the running gateway load the saved settings for new requests.
    func reloadGateway() async throws
}

extension LaunchHost {
    var changeKind: ChangeKind { classifyChange(settings, from: savedSettings) }
    var chatBusy: Bool { chatWorking || chatHasActiveWork }

    /// Starting a service must not inherit Save's activity restrictions. While
    /// sessions are active, serve the saved endpoint and leave edits pending.
    func startGatewayForUse(save: () async throws -> Void) async throws {
        guard !running else { return }
        refreshDesktopState()
        if !(chatBusy || activeRequests > 0 || claudeLive || codexLive || vibeLive || antigravityLive) { try await save() }
        try await startGateway()
    }

    /// No surface is keeping the gateway alive and nothing is in flight.
    func mayStopGateway() -> Bool {
        !(claudeLive || codexLive || vibeLive || antigravityLive || chatWindowOpen || chatBusy) && activeRequests == 0
    }

    /// A live app's profile is never rewritten from under it.
    func liveProfileRefusal(_ kind: ChangeKind) -> String? {
        switch kind {
        case .codexOnly where codexLive:
            return "Quit Codex / ChatGPT before changing its model catalogue or default."
        case .vibeOnly where vibeLive:
            return "Quit Vibe before changing its model catalogue or default."
        case .antigravityOnly where antigravityLive:
            return "Quit Antigravity before changing its model catalogue or default."
        case .claudeRouting where claudeLive:
            return "Quit Claude before changing its model or provider settings."
        case .mixed where claudeLive || codexLive || vibeLive || antigravityLive:
            return "Quit the desktop sessions using this gateway before changing the apps' model settings."
        default:
            return nil
        }
    }

    /// Why the pending settings cannot be saved yet, or nil. Requests in flight
    /// keep the routing they started with, so they block only a port change.
    func saveRefusal() -> String? {
        let kind = changeKind
        if kind == .unchanged || kind == .prefs { return nil }
        if let refusal = liveProfileRefusal(kind) { return refusal }
        guard kind == .shared else { return nil }
        if claudeLive || codexLive || vibeLive || antigravityLive {
            return "Quit the desktop sessions using this gateway before changing its port or provider connections."
        }
        if running && settings.port != savedSettings.port && (chatBusy || activeRequests > 0) {
            return "Wait for the gateway's requests to finish before changing its port."
        }
        // A turn is tied to the connection it started on: its next request
        // would be refused if that connection changed underneath it.
        let connections = changedConnections(settings, from: savedSettings)
        if chatBusy, !connections.isEmpty, chatProviders.map({ !$0.isDisjoint(with: connections) }) ?? true {
            return "Let the Chat turn using this provider finish, or stop it, before changing the provider's connection."
        }
        return nil
    }

    /// Save the pending settings and leave the gateway as it was found: a
    /// running one keeps running and loads them. Only a new port needs a
    /// restart. Returns a warning when the settings are saved but the running
    /// gateway could not load them for the desktop apps.
    @discardableResult
    func saveSettings() async throws -> String? {
        await waitForCatalogueRefresh()
        refreshDesktopState()
        let kind = changeKind
        if kind == .unchanged { return nil }
        if let refusal = saveRefusal() { throw LaunchRefusal(message: refusal) }
        if running && settings.port != savedSettings.port {
            // The poll's cached count may be stale, so read it live.
            guard let active = try await gatewayStatus()?.active else {
                throw LaunchRefusal(message: "Could not verify that the gateway is idle.")
            }
            activeRequests = active
            if let refusal = saveRefusal() { throw LaunchRefusal(message: refusal) }
            await stopGateway()
            do { try await writeSettings() }
            catch { try? await startGateway(); throw error }
            do { try await startGateway() }
            catch { throw LaunchRefusal(message: "Settings saved, but the gateway did not start on its new port. " + error.localizedDescription) }
            return nil
        }
        try await writeSettings()
        guard running, kind != .prefs else { return nil }
        do { try await reloadGateway(); return nil }
        catch { return "The running gateway could not load them for the desktop apps yet; launching one tries again. " + error.localizedDescription }
    }

    /// Save pending settings, prepare `surface`, and leave the gateway serving
    /// the prepared snapshot. Live refresh preserves each in-flight request.
    /// A pending port change stays pending while the existing listener runs.
    /// When the launch fails
    /// before the gateway reloads, the saved settings are rolled back and the
    /// edits stay pending, so a refused or cancelled launch changes nothing.
    func prepareGatewayForLaunch(_ surface: LaunchSurface,
                                 prepare: () async throws -> [String: Any]) async throws -> [String: Any] {
        await waitForCatalogueRefresh()
        refreshDesktopState()
        let previous = savedSettings, draft = settings
        let deferredPort = running && settings.port != savedSettings.port ? settings.port : nil
        if deferredPort != nil { settings.port = savedSettings.port }
        defer { if let deferredPort { settings.port = deferredPort } }
        let kind = changeKind
        if let refusal = liveProfileRefusal(kind) { throw LaunchRefusal(message: refusal) }
        var writing = false, wrote = false, reloaded = false
        do {
            // Selection changes are safe to write while peers are served: the
            // running requests keep the snapshot they started with, and
            // the live app (refused above) is never the one being changed.
            if kind != .unchanged { writing = true; try await writeSettings(); wrote = true }
            let prepared = try await prepare()
            if !running { try await startGateway(); reloaded = true }
            try await ensureGatewaySnapshot(surface, expected: prepared[surface.preparedKey] as? String, reloaded: &reloaded)
            return prepared
        } catch {
            guard !reloaded else { throw error }
            // Put back what was saved before this launch. A write that threw
            // may still have reached the disk, so roll back after any attempt.
            var reverted = true, keptNew = false
            if writing {
                let pending = settings
                settings = previous
                do { try await writeSettings(); settings = draft }
                catch _ { settings = pending; reverted = false; keptNew = wrote }
            }
            var message = error.localizedDescription
            if keptNew {
                message += " The new settings stay saved but are not loaded yet."
            } else if !reverted {
                message += " Provider Hub could not confirm which settings are saved."
            } else if writing {
                message += " Your settings changes were not saved; they are still pending."
            }
            if message == error.localizedDescription { throw error }
            throw LaunchRefusal(message: message)
        }
    }

    /// Refresh only when preparation changed the serving snapshot. Activity
    /// does not block launches: the gateway pins routing per request.
    func ensureGatewaySnapshot(_ surface: LaunchSurface, expected: String?, reloaded: inout Bool) async throws {
        guard running, let expected else { return }
        let status = try await gatewayStatus()
        if let active = status?.active { activeRequests = active }
        if let status, surface.serving(status) == expected { return }
        let refreshed = try await refreshGateway(surface, expected: expected)
        reloaded = true
        guard let refreshed, surface.serving(refreshed) == expected else {
            throw LaunchRefusal(message: "The gateway did not load the prepared selection. Try launching again.")
        }
        if let active = refreshed.active { activeRequests = active }
    }

    /// Stop the gateway when nothing uses it, checking the live in-flight
    /// count first. A gateway whose status cannot be read is left running.
    func stopGatewayIfUnused() async {
        // The poll's cached count may be stale either way, so read it live.
        guard !(claudeLive || codexLive || chatWindowOpen || chatBusy) else { return }
        if running {
            guard let active = (try? await gatewayStatus())?.active else { return }
            activeRequests = active
        }
        guard mayStopGateway() else { return }
        await stopGateway()
    }

    /// Restore a desktop app that quit on its own. Holds `busy` so a launch
    /// cannot start while the restore and auto-stop run, and does nothing
    /// while another Hub operation holds it.
    @discardableResult
    func finishClosedSession(autoStop: Bool, restore: () async throws -> Void) async throws -> Bool {
        guard !busy else { return false }
        busy = true; defer { busy = false }
        try await restore()
        if autoStop { await stopGatewayIfUnused() }
        return true
    }
}
