import AppKit
import SwiftUI

let hubVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.5.4"
let hubName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Provider Hub"
let hubProfileID = Bundle.main.object(forInfoDictionaryKey: "BridgeProfileID") as? String ?? "14c58c94-d7e8-4a15-96b8-81668956e474"
let hubKeychainService = Bundle.main.object(forInfoDictionaryKey: "BridgeKeychainService") as? String ?? "com.mistralbridge.providerhub"
let hubDefaultPort = Bundle.main.object(forInfoDictionaryKey: "BridgeDefaultPort") as? Int ?? 11438

struct ProviderConnection: Codable, Equatable {
    var region: String
    var base_url: String
    var credential_mode: String
    var credential_revision = 0
    /// Ollama only: how long a model the hub ran stays resident after its
    /// turn. Optional so it encodes as an omitted key rather than a null:
    /// absent takes the gateway's own default, and no other provider's
    /// saved connection grows a field its daemon-less routes ignore.
    var idle_unload_seconds: Int?
    /// Claude and Codex CLI logins beyond the CLI's default one: each is a
    /// config folder (CLAUDE_CONFIG_DIR / CODEX_HOME) the CLI itself signed
    /// in to. `cli_account` names the active one; nil is the default login.
    /// Both stay omitted until used, like idle_unload_seconds.
    var cli_accounts: [CliAccount]?
    var cli_account: String?
    /// Extra API keys for one provider (work, personal…): each is its own
    /// Keychain item named `<credential_account>.<id>`; `key_account` names
    /// the active one and nil is the pre-accounts item. Omitted until used.
    var key_accounts: [KeyAccount]?
    var key_account: String?
    /// Chat lists this provider's other credential source beside the active
    /// one (the Keychain key while the CLI is active, the CLI otherwise).
    /// Claude Desktop and Codex keep following `credential_mode`. Omitted
    /// until turned on; the worker drops an explicit false.
    var chat_both_sources: Bool?
}
struct KeyAccount: Codable, Equatable, Identifiable {
    var id: String
    var label: String
}
/// One row of the worker's `key-accounts` answer: whether Keychain holds a key.
struct KeyAccountState: Identifiable {
    var id: String?
    var label: String
    var active: Bool
    var found: Bool
}
struct CliAccount: Codable, Equatable, Identifiable {
    var id: String
    var label: String
    var config_dir: String
}
/// One row of the worker's `cli-accounts` answer: a sign-in probe per login.
struct CliAccountState: Identifiable {
    var id: String?
    var label: String
    var config_dir: String?
    var active: Bool
    var state: String
    var detail: String
}
struct BrandLogo: Codable, Hashable {
    var light: String
    var dark: String?
    var scale: Double?
    var leadingMarkAspectRatio: Double?
    var trailingMarkAspectRatio: Double?
    var template: Bool?
    var tint: String?
}
struct BrandOverride: Codable, Equatable {
    var displayProvider: String?
    var hueKey: String?
    var accent: String?
    var shortCode: String?
    var modelLabels: [String: String]?
    var logo: BrandLogo?
}
struct ProviderPresentation: Decodable, Hashable {
    var runtimeProvider: String
    var displayProvider: String
    var hueKey: String
    var accent: String
    var shortCode: String
    var modelLabel: String?
    var logo: BrandLogo?
    var color: Color { Self.mark?(Color(hex: accent)) ?? Color(hex: accent) }
    /// Set at launch (HubTheme.Semantic.mark): this file compiles without the theme.
    nonisolated(unsafe) static var mark: ((Color) -> Color)?
}
struct ProviderDefinition: Decodable, Identifiable {
    var id: String
    var name: String
    var protocolName: String
    var regions: [String: String]
    var credential_account: String?
    var credential_env: String?
    /// Credential sources this provider offers, picker order, from Python's
    /// hub_config.credential_modes. Optional so an older worker's payload
    /// still decodes; the picker falls back to its hardcoded set then.
    var credential_modes: [String]?
    var setup_url: String
    var presentation: ProviderPresentation
    enum CodingKeys: String, CodingKey {
        case id, name, regions, credential_account, credential_env, credential_modes, setup_url, presentation
        case protocolName = "protocol"
    }
}
struct ProviderState: Decodable {
    var credential_found: Bool
    var credential_source: String
    var credential_error: String?
}
struct ProviderSummary: Decodable {
    var needs_refresh: Bool?
    var model_count: Int?
    var source: String?
    var warnings: [String]?
    var fetched_at: String?
}
/// Opt-in Claude Desktop third-party profile features; each maps to a profile
/// field written at launch (see bridge_core.ClaudeProfile.prepare).
struct ClaudeFeatures: Codable, Equatable {
    var dictation = false
    var builtin_browser = false
    var claude_in_chrome = false
    var scheduled_tasks = false
    var cowork_tab = false
}

struct RouteSettings: Codable, Equatable {
    var schema_version = 3
    var port = hubDefaultPort
    var mappings = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, "mistral/mistral-vibe-cli-latest") })
    var mapping_options: [String: MappingOptions] = [:]
    var providers: [String: ProviderConnection] = [:]
    var branding_overrides: [String: BrandOverride] = [:]
    var auto_stop = true
    var auto_mode = false
    var claude_features = ClaudeFeatures()
    // Curated Claude catalogue; nil keeps the five slot mappings.
    var claude_catalogue: [ClaudeCatalogueEntry]?
    // Claude tab: teach Claude Code the catalogue ids (behavesAs rows) and
    // enable its dynamic workflows while the profile is active.
    var claude_code_settings = true
    var claude_workflows = false
    // Vibe tab: the route Vibe opens on, and the rows its picker offers.
    // A nil catalogue serves every compatible route.
    var vibe_catalogue: [String]?
    var vibe_model: String?
    // Launch Vibe through the DevTools-pipe helper that paints provider
    // accents and logos in its picker and tool steps (see vibe_accent.py).
    // On by default; off launches Vibe through LaunchServices.
    var vibe_accent = true
    // Antigravity tab: the route Antigravity opens on, and the rows its
    // picker offers. A nil catalogue serves every compatible route.
    var antigravity_catalogue: [String]?
    var antigravity_model: String?
    // Provider logos and colours in the picker, composer and tool groups.
    var antigravity_accent = true
    var codex_model: String?
    var codex_catalogue: [String]?
    var codex_chatgpt_account = false
    // Codex tab: launch the desktop app through the DevTools-pipe helper
    // that tints its power slider per model (see codex_accent.py).
    var codex_accent_slider = false
    // Add a recent-thread prompt popover to the desktop masthead. Uses the
    // same private helper independently of provider colouring.
    var codex_quick_composer = false
    // Open that popover as a window of its own (Provider Hub's floating panel
    // while the hub runs, else a window the helper owns over the pipe) instead
    // of an overlay inside Codex's window. On by default.
    var codex_quick_composer_window = true
    // With that helper on, also hide the app's ChatGPT usage banner
    // ("You're out of Codex and Work usage") in its windows.
    var codex_hide_usage_banner = false
    // With that helper on, also keep the composer's send button usable for hub
    // routes once the ChatGPT plan's usage is exhausted (see codex_accent.py).
    var codex_unlock_composer = false
    // Leave the optional token budget on Codex's create_goal / update_goal
    // tools. Off - the default - deletes the property so a goal starts
    // unlimited on every route (see responses_tools.strip_goal_budget).
    var codex_goal_budget = false
    // Codex tab apply_patch switch plus the hand-edited per-route lists it
    // preserves across saves (see codex_catalogue.apply_patch_qualified).
    var codex_apply_patch_all = false
    var codex_apply_patch: [String]?
    var codex_apply_patch_exclude: [String]?
    // Which routes Codex offers as sub-agent model overrides, rank 1 first.
    // Codex reads one priority per catalogue row and takes the top five, so
    // this is a position in one global ordering rather than a per-model
    // allocation; a route with no rank is simply not offered.
    var codex_subagent_rank: [String: Int]?
    // The model a spawned sub-agent runs on when the parent names none.
    // Codex's own default_subagent_model is inert on 26.908, so the gateway
    // writes this into the spawn call's `model` argument instead.
    var codex_subagent_route: String?
    // The Code tab's helper models (chat_subagents.py); nil keeps every
    // helper on its parent's model.
    var chat_subagents: ChatSubagents?
}

/// The Code tab's helper models (hub_config.normalize_chat_subagents): up to
/// eight Chat model choices in priority order, each tagged with the jobs it
/// is preferred for. Read live by the Code tab, so saving it needs no
/// gateway refresh or relaunch.
struct ChatSubagents: Codable, Equatable {
    static let limit = 8
    /// Mirrors hub_config.CHAT_SUBAGENT_ROLES; the delegate tool offers the same set.
    static let roles = ["explore", "work", "background", "review", "design", "browser"]

    struct Slot: Codable, Equatable {
        /// A Chat model row id: "route|account".
        var model: String
        var roles: [String] = []
        var effort = ""

        init(model: String, roles: [String] = [], effort: String = "") {
            self.model = model; self.roles = roles; self.effort = effort
        }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            model = try values.decode(String.self, forKey: .model)
            roles = try values.decodeIfPresent([String].self, forKey: .roles) ?? []
            effort = try values.decodeIfPresent(String.self, forKey: .effort) ?? ""
        }
    }

    var slots: [Slot] = []
    /// "order": helpers without a matching role take slot 1 first.
    /// "spread": they rotate through the list, so lanes differ.
    var unassigned = "order"
    /// Refuse a helper model the parent names outside the list.
    var strict = false

    init() {}
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        slots = try values.decodeIfPresent([Slot].self, forKey: .slots) ?? []
        unassigned = try values.decodeIfPresent(String.self, forKey: .unassigned) ?? "order"
        strict = try values.decodeIfPresent(Bool.self, forKey: .strict) ?? false
    }
}
struct ModelEntry: Decodable, Identifiable {
    /// One speed beyond Standard a route offers, with its usage detail.
    struct SpeedOption: Decodable, Hashable { var id: String; var label: String; var detail: String }
    var id: String
    var model_id: String?
    var provider_id: String?
    var canonical_id: String?
    var display_name: String?
    var context: Int?
    var context_options: [Int]?
    var runtime_context: Int?
    var max_input: Int?
    var max_output: Int?
    var tools: Bool?
    var vision: Bool?
    var reasoning: Bool?
    var effort_modes: [String]?
    var fast_mode: Bool?
    /// Speeds beyond Standard (Fast, Ultrafast) with their usage detail.
    var speed_options: [SpeedOption]?
    var speed_tier: String?
    var web_search: Bool?
    var aliases: [String]?
    var inference_status: String?
    var last_success: String?
    var discovery_source: String?
    var presentation: ProviderPresentation?
}
extension Color {
    init(hex: String) {
        let value = UInt64(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x986781
        self.init(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
    }
}
/// Decoded provider artwork, shared by every mark. `ProviderMark.body` runs on
/// each window update (sidebar rows, transcript speakers, roster chips), and
/// reading the PNG from the bundle there took a quarter of the main thread
/// while a Team streamed. Bundle files never change while the app runs, so a
/// missing file is remembered too.
enum ProviderMarkImages {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: NSImage?] = [:]

    static func image(named file: String) -> NSImage? {
        lock.lock()
        if let hit = cache[file] { lock.unlock(); return hit }
        lock.unlock()
        let image = Bundle.main.resourceURL
            .map { $0.appendingPathComponent("worker").appendingPathComponent(file) }
            .flatMap { NSImage(contentsOf: $0) }
        lock.lock(); cache[file] = image; lock.unlock()
        return image
    }
}

struct ProviderMark: View {
    @Environment(\.colorScheme) private var colorScheme
    var presentation: ProviderPresentation
    var size: CGFloat = 28
    var accentSilhouette = false
    var body: some View {
        Group {
            if let logo = presentation.logo, let image = ProviderMarkImages.image(named: logoFileName(logo)) {
                if accentSilhouette || logo.tint == "accent" {
                    artwork(image, logo: logo).foregroundStyle(presentation.color).scaleEffect(logo.scale ?? 1)
                } else {
                    artwork(image, logo: logo).foregroundStyle(.primary).scaleEffect(logo.scale ?? 1)
                }
            } else {
                Text(presentation.shortCode).font(.system(size: size * 0.31, weight: .bold, design: .rounded)).foregroundStyle(presentation.color)
            }
        }.frame(width: size, height: size).accessibilityLabel(presentation.displayProvider)
    }

    // Pick the artwork variant that matches the ambient colour scheme instead
    // of always taking the dark file: light uses `logo.light`, and dark keeps
    // the historical `logo.dark ?? logo.light` preference exactly. `light` is
    // non-optional in BrandLogo, so the light branch needs no dark fallback.
    private func logoFileName(_ logo: BrandLogo) -> String {
        colorScheme == .light ? logo.light : (logo.dark ?? logo.light)
    }

    @ViewBuilder
    private func artwork(_ image: NSImage, logo: BrandLogo) -> some View {
        let artwork = Image(nsImage: image).resizable()
            .renderingMode(accentSilhouette || logo.template == true ? .template : .original)
        if let markRatio = logo.leadingMarkAspectRatio ?? logo.trailingMarkAspectRatio {
            // Keep the source wordmark intact and show its complete leading
            // (or trailing, for MiMo's ring) glyph, fitting wide marks such
            // as Meta's loop inside the slot.
            let height = size / max(markRatio, 1)
            artwork.frame(width: height * image.size.width / image.size.height, height: height)
                .frame(width: height * markRatio, height: height, alignment: logo.leadingMarkAspectRatio != nil ? .leading : .trailing)
                .clipped()
        } else {
            artwork.scaledToFit()
        }
    }
}

// MARK: - Devin agent-session models

struct DevinSessionSummary: Decodable, Identifiable, Equatable {
    var id: String
    var org_id: String?
    var task: String?
    var mode: String?
    var state: String?
    var created_at: String?
    var updated_at: String?
    var completed_at: String?
    var error: String?
    var tags: [String]?
    var metadata: [String: String]?

    var displayTitle: String { task ?? id }
    var isActive: Bool { state == "pending" || state == "running" }
}

struct DevinModeOption: Decodable, Identifiable, Equatable {
    var id: String
    var display_name: String?
    var description: String?
    var capabilities: [String: Bool]?

    var title: String { display_name ?? id }
}

struct DevinOrganizationOption: Decodable, Identifiable, Equatable {
    var id: String
    var name: String?
    var slug: String?

    var title: String { name ?? slug ?? id }
}

struct DevinCatalogue: Decodable {
    var provider_id: String?
    var modes: [DevinModeOption]
    var warnings: [String]?
    var documentation: String?
}

struct DevinSessionListResponse: Decodable {
    var data: [DevinSessionSummary]
    var cursor: String?
}
