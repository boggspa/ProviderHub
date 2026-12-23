import AppKit
import SwiftUI

// Settings › Providers and Settings › Desktop Apps: one pane each, a column of
// expandable cards in titled groups (the shape of Devin's integration
// settings). A provider card's header names the provider and how it is
// connected; open, it carries the credential, the provider's actions and its
// models, each with the CL/CX/ML/AG chips that list it in an app, and a model
// opens in place to set its Claude tier, the apps that list it and its
// subagent priority. An app card launches the app from its header and, open,
// holds its catalogue and preferences. Both bind to the same BridgeModel as
// before, so unsaved edits, Save and launches behave as they always did.

enum Chroma {
    static let one = HubTheme.Semantic.mark(Color(red: 0x5a / 255, green: 0x8c / 255, blue: 0xff / 255))
    static let two = HubTheme.Semantic.mark(Color(red: 0xbf / 255, green: 0x7c / 255, blue: 0xff / 255))
    static let three = HubTheme.Semantic.mark(Color(red: 0x41 / 255, green: 0xc7 / 255, blue: 0xe5 / 255))
    static let claude = HubTheme.Semantic.mark(Color(red: 0xd9 / 255, green: 0x7b / 255, blue: 0x3a / 255))
    static let codex = HubTheme.Semantic.mark(Color(red: 0x70 / 255, green: 0x5a / 255, blue: 0xff / 255))
    static let vibe = HubTheme.Semantic.mark(Color(red: 0xf7 / 255, green: 0x6a / 255, blue: 0x2c / 255))
    static let antigravity = HubTheme.Semantic.mark(Color(red: 0x4f / 255, green: 0x7c / 255, blue: 0xf6 / 255))
    static let ok = HubTheme.Semantic.mark(Color(red: 0x3e / 255, green: 0xcf / 255, blue: 0x8e / 255))
    static let warn = HubTheme.Semantic.mark(Color(red: 0xf5 / 255, green: 0xb6 / 255, blue: 0x42 / 255))
    static let bad = HubTheme.Semantic.mark(Color(red: 1, green: 0x5d / 255, blue: 0x5d / 255))
    static let tiers: [String: Color] = ["fable": two, "opus": HubTheme.Accent.brand, "sonnet": one, "haiku": three]
}

/// Shorthands for the semantic colours the cards lay over the glass.
private typealias Semantic = HubTheme.Semantic

private let subscriptionProviders: Set<String> = ["claude", "codex", "antigravity", "devin", "devin-cli"]
private let cliAccountProviders: Set<String> = ["codex", "claude", "antigravity", "devin-cli"]
/// Providers with both an API-key source and an installed-CLI source, which
/// Chat can list side by side. Mirrors `hub_config.CHAT_SOURCE_PROVIDERS`.
private let chatSourceProviders: Set<String> = ["codex", "claude", "mistral", "muse", "grok"]
private let tierOrder = ["fable", "opus", "sonnet", "haiku"]

// MARK: - Model helpers

extension BridgeModel {
    var codexCuratedRoutes: [String] {
        if let curated = settings.codex_catalogue { return curated }
        var routes = codexModels.map(\.id)
        if let starting = settings.codex_model, !routes.contains(starting) { routes.append(starting) }
        return routes
    }
    func codexMaterialise() {
        if settings.codex_catalogue == nil && !codexCuratedRoutes.isEmpty { settings.codex_catalogue = codexCuratedRoutes }
    }
    private func codexPrune(to routes: [String]) {
        let kept = (settings.codex_subagent_rank ?? [:]).filter { routes.contains($0.key) }
        settings.codex_subagent_rank = kept.isEmpty ? nil : kept
        if let route = settings.codex_subagent_route, !routes.contains(route) { settings.codex_subagent_route = nil }
    }
    func codexSetListed(_ route: String, _ listed: Bool) {
        if listed {
            guard !codexCuratedRoutes.contains(route) else { return }
            settings.codex_catalogue = codexCuratedRoutes + [route]
            if settings.codex_model == nil { settings.codex_model = route }
        } else {
            guard codexCuratedRoutes.count > 1 else { return }
            let list = codexCuratedRoutes.filter { $0 != route }
            settings.codex_catalogue = list
            if settings.codex_model == route { settings.codex_model = list.first }
            codexPrune(to: list)
        }
    }
    func codexSetRank(_ route: String, _ rank: Int?) {
        codexMaterialise()
        var ranks = settings.codex_subagent_rank ?? [:]
        if let rank { ranks[route] = rank } else { ranks.removeValue(forKey: route) }
        settings.codex_subagent_rank = ranks.isEmpty ? nil : ranks
    }
    /// "all" lists every compatible model, "custom" is the curated list.
    var codexMode: String { settings.codex_catalogue == nil ? "all" : "custom" }
    func setCodexMode(_ mode: String) {
        if mode == "all" { settings.codex_catalogue = nil } else { codexMaterialise() }
    }
    /// "slots" keeps the five mappings, "all" lists every compatible model, "curate" anything else.
    var claudeMode: String {
        guard settings.claude_catalogue != nil else { return "slots" }
        let listed = Set(claudeCatalogue.map(\.route))
        let compatible = availableModels.filter { $0.tools ?? true }.map(\.id)
        return !compatible.isEmpty && compatible.allSatisfy { listed.contains($0) } ? "all" : "curate"
    }
    func setClaudeMode(_ mode: String) {
        switch mode {
        case "slots": settings.claude_catalogue = nil
        case "all": if settings.claude_catalogue == nil { settings.claude_catalogue = claudeCatalogue }; addAllClaudeRoutes()
        default: if settings.claude_catalogue == nil { settings.claude_catalogue = claudeCatalogue }
        }
    }
    func claudeEntry(_ route: String) -> ClaudeCatalogueEntry? {
        settings.claude_catalogue == nil ? nil : claudeCatalogue.first { $0.route == route }
    }
    /// Whether a route is in Vibe's picker. A nil catalogue serves every
    /// compatible route, so nothing is listed until one is chosen.
    func vibeListed(_ route: String) -> Bool {
        settings.vibe_catalogue?.contains(route) ?? false
    }
    /// Whether a route is in Antigravity's picker. A nil catalogue serves
    /// every compatible route, so nothing is listed until one is chosen.
    func antigravityListed(_ route: String) -> Bool {
        settings.antigravity_catalogue?.contains(route) ?? false
    }
    /// Whether any desktop app's curated catalogue lists the route.
    func routeListedAnywhere(_ route: String) -> Bool {
        claudeEntry(route) != nil || (settings.codex_catalogue?.contains(route) ?? false) || vibeListed(route) || antigravityListed(route)
    }
    func shellProviderState(_ id: String) -> (text: String, color: Color, on: Bool) {
        if id == "ollama" { return ("Local daemon", Chroma.ok, true) }
        let found = providerStates[id]?.credential_found == true
        let cli = settings.providers[id]?.credential_mode == "cli"
        if found { return (cli ? "Signed in" : "Connected", Chroma.ok, true) }
        return (cli ? "Not signed in" : "Needs key", cli ? Color.secondary : Chroma.warn, false)
    }
    func providerModels(_ id: String) -> [ModelEntry] { availableModels.filter { $0.provider_id == id } }
    func contextLabel(_ entry: ModelEntry) -> String {
        guard let tokens = entry.runtime_context ?? entry.context, tokens > 0 else { return "provider-managed" }
        return tokens >= 1_000_000 ? "\(tokens / 1_000_000)M" : "\(tokens / 1000)K"
    }
    /// How a provider's credential arrives, as the card's header names it.
    func credentialSourceLabel(_ id: String) -> String {
        if id == "ollama" { return "Local daemon" }
        if id == "devin-cli" { return "Devin CLI" }
        let fallback = subscriptionProviders.contains(id) && id != "devin" ? "cli" : "keychain"
        switch settings.providers[id]?.credential_mode ?? fallback {
        case "vibe": return "Vibe login"
        case "cli": return "Installed CLI"
        case "environment": return "Environment variable"
        default: return "API key"
        }
    }
    /// A provider card's header: whether it is connected and how, and how
    /// many of its models any app lists. The Devin card speaks for both of
    /// its lanes (`devin` and `devin-cli`).
    func providerCardStatus(_ id: String) -> ProviderCardStatus {
        let ids = id == "devin" ? ["devin", "devin-cli"] : [id]
        let states = ids.map { (id: $0, state: shellProviderState($0)) }
        let lead = states.first { $0.state.on } ?? states[0]
        let models = ids.flatMap { providerModels($0) }
        let listed = models.filter { routeListedAnywhere($0.id) }.count
        let source = credentialSourceLabel(lead.id)
        let text = lead.state.on && lead.state.text != source ? "\(lead.state.text) · \(source)" : lead.state.text
        return ProviderCardStatus(text: text, color: lead.state.color, on: lead.state.on, models: models.count, listed: listed,
                                  issue: ids.compactMap { providerRefreshIssues[$0] }.first)
    }
}

struct ProviderCardStatus {
    var text: String
    var color: Color
    var on: Bool
    var models: Int
    var listed: Int
    var issue: String?
}

// MARK: - Card primitives

/// A titled group of cards: a heading and one line under it, then one
/// rounded panel whose rows are split by hairlines.
private struct CardGroup<Item: Identifiable, Row: View>: View {
    var title: String
    var detail: String
    var items: [Item]
    @ViewBuilder var row: (Item) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // A group that is the whole section (Desktop Apps) leaves its
            // heading to the section's own title.
            if !title.isEmpty || !detail.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    if !title.isEmpty { Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Semantic.ink) }
                    if !detail.isEmpty {
                        Text(detail).font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width) }
                    row(item)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: HubTheme.Radius.panel, style: .continuous))
            .hubCard(cornerRadius: HubTheme.Radius.panel)
        }
    }
}

/// One row of a group that opens in place. The header is the click target
/// (its trailing controls keep their own clicks); the chevron turns down
/// while the card is open and the body sits under a hairline.
private struct ExpandableCard<Header: View, Trailing: View, Content: View>: View {
    var expanded: Bool
    var accent: Color
    var toggle: () -> Void
    @ViewBuilder var header: Header
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                header
                Spacer(minLength: 8)
                trailing
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Semantic.secondaryInk)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 14)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            .contentShape(Rectangle())
            .background(hovering && !expanded ? Semantic.raisedSurface : Color.clear)
            .onHover { hovering = $0 }
            .onTapGesture(perform: toggle)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityAction(named: Text(expanded ? "Collapse" : "Expand"), toggle)
            if expanded {
                Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width).padding(.horizontal, 16)
                content
                    .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
        }
        .background(expanded ? accent.opacity(0.045) : Color.clear)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
    }
}

/// A card's mark: the provider's logo with a status light at its corner.
private struct CardMark: View {
    var presentation: ProviderPresentation?
    var light: Color?
    var dimmed = false
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let presentation { ProviderMark(presentation: presentation, size: 26) }
                else { Image(systemName: "app.dashed").font(.system(size: 18)).foregroundStyle(Semantic.secondaryInk) }
            }
            .opacity(dimmed ? 0.62 : 1)
            .frame(width: 30, height: 30)
            if let light {
                Circle().fill(light).frame(width: 8, height: 8)
                    .overlay(Circle().stroke(Semantic.surface, lineWidth: 1.5)).offset(x: 1, y: 1)
            }
        }
        .frame(width: 30, height: 30)
        .accessibilityHidden(true)
    }
}

/// A card header's name and the line under it.
private struct CardTitle: View {
    var title: String
    var status: String
    var statusColor: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Semantic.ink).lineLimit(1)
            Text(status).font(.system(size: 11.5)).foregroundStyle(statusColor).lineLimit(1)
        }
    }
}

// MARK: - Shared bits

private struct SectionLabel: View {
    var text: String; var trailing: String = ""
    var body: some View {
        HStack { Text(text.uppercased()).tracking(0.6); Spacer(); Text(trailing) }
            .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.tertiary).padding(.top, 10).padding(.bottom, 4)
    }
}

private struct ModeCard: View {
    var title: String
    var selected: Bool
    var accent: Color
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 11.5, weight: .semibold))
                Spacer(minLength: 2)
                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(accent)
                    .opacity(selected ? 1 : 0).accessibilityHidden(true)
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9).fill(selected ? accent.opacity(0.10) : .clear))
            .hubCard(cornerRadius: 9, accent: accent)
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Keep consequences visible. The explanation is a separate control so
/// opening it never changes a preference, even when the switch is disabled.
private struct PreferenceToggle: View {
    var title: String
    var detail: String? = nil
    var help: String? = nil
    @Binding var isOn: Bool
    var accent: Color
    var disabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(title).foregroundStyle(.secondary).accessibilityHidden(true)
                    .onTapGesture { isOn.toggle() }.disabled(disabled)
                if let help { HubInfoButton(title: title, text: help) }
                Spacer(minLength: 4)
                Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch)
                    .controlSize(.mini).tint(accent).disabled(disabled)
            }
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(.vertical, 2)
    }
}

/// The CL/CX/ML/AG chip: an app's short code, lit while it lists the model.
private struct AppChip: View {
    var text: String
    var on: Bool
    var color: Color
    var body: some View {
        Text(text).font(.system(size: 8.5, weight: .bold)).tracking(0.4)
            .foregroundStyle(on ? color : Color.secondary.opacity(0.7))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(on ? color.opacity(0.22) : Semantic.selection))
    }
}

/// One model row: name, tier tag, CL/CX/ML/AG chips, fast bolt, check.
private struct ModelRow: View {
    @ObservedObject var model: BridgeModel
    var entry: ModelEntry
    var accent: Color
    var focused: Bool
    var onFocus: () -> Void
    var body: some View {
        let claude = model.claudeEntry(entry.id)
        let inCodex = model.codexCuratedRoutes.contains(entry.id) && model.settings.codex_catalogue != nil
        let inVibe = model.vibeListed(entry.id)
        let inAntigravity = model.antigravityListed(entry.id)
        let listed = claude != nil || inCodex || inVibe || inAntigravity
        Button(action: onFocus) {
            HStack(spacing: 7) {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(focused ? 90 : 0)).frame(width: 10)
                Text(model.modelLabel(entry.id)).font(.system(size: 12.5, weight: listed ? .medium : .regular)).foregroundStyle(listed ? .primary : .secondary).lineLimit(1)
                Spacer(minLength: 4)
                if let claude {
                    Text((claudeTiers.first { $0.id == claude.tier }?.label ?? claude.tier) + (model.isClaudeTierDefault(claude) ? " ★" : ""))
                        .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Chroma.tiers[claude.tier] ?? .secondary)
                }
                chip("CL", claude != nil, Chroma.claude, app: "Claude Desktop") { toggleClaude() }
                chip("CX", inCodex, Chroma.codex, app: "Codex") { model.codexMaterialise(); model.codexSetListed(entry.id, !inCodex) }
                chip("ML", inVibe, Chroma.vibe, app: "Vibe") { model.vibeMaterialise(); model.vibeSetListed(entry.id, !inVibe) }
                chip("AG", inAntigravity, Chroma.antigravity, app: "Antigravity") { model.antigravityMaterialise(); model.antigravitySetListed(entry.id, !inAntigravity) }
                // One bolt for Fast, two when Ultrafast is offered too.
                ChatSpeedGlyph(speed: entry.speed_options?.last?.id ?? "fast")
                    .foregroundStyle(accent.opacity(entry.fast_mode == true || entry.speed_options?.isEmpty == false ? 0.85 : 0))
                    .frame(width: 16)
                    .help(entry.speed_options.map { $0.map { $0.label + ": " + $0.detail }.joined(separator: "\n") } ?? (entry.fast_mode == true ? "Fast" : ""))
                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(accent.opacity(listed ? 1 : 0)).frame(width: 12)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(focused ? accent.opacity(0.18) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(focused ? "Details shown" : "")
    }
    private func toggleClaude() {
        if model.claudeEntry(entry.id) != nil { model.removeClaudeRoute(entry.id) }
        else { if model.settings.claude_catalogue == nil { model.settings.claude_catalogue = model.claudeCatalogue }; model.addClaudeRoute(entry.id) }
    }
    private func chip(_ text: String, _ on: Bool, _ color: Color, app: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { AppChip(text: text, on: on, color: color) }
            .buttonStyle(.plain)
            .help(on ? "Listed in \(app). Click to remove it." : "Click to list it in \(app).")
            .accessibilityLabel(app).accessibilityValue(on ? "Listed" : "Not listed")
    }
}

// MARK: - Providers

/// Settings › Providers: every provider as a card, connected ones first.
/// One card opens at a time (a pasted key goes to the open card's provider,
/// and Refresh asks that provider), and opening one makes it the hub's
/// selected provider, as choosing its rail tab did.
struct HubProvidersSettingsView: View {
    @ObservedObject var model: BridgeModel
    @ObservedObject var focus: HubProviderFocus
    /// The Code tab, whose model rows the helper list picks from.
    var chatModel: ChatModel? = nil
    @State private var query = ""
    @Environment(\.hubSettingsScroll) private var scroll
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `devin-cli` keeps its own provider id (its routes, Chat rows and
    /// credential lane are unchanged) but shares the Devin card.
    private var providers: [ProviderDefinition] { model.providerDefinitions.filter { $0.id != "devin-cli" } }

    var body: some View {
        let shown = providers.filter(matches)
        let statuses = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, model.providerCardStatus($0.id)) })
        let connected = shown.filter { statuses[$0.id]?.on == true }
        let available = shown.filter { statuses[$0.id]?.on != true }
        VStack(alignment: .leading, spacing: 22) {
            toolbar(statuses: Array(statuses.values))
            if !connected.isEmpty {
                CardGroup(title: "Connected", detail: "Open a provider to manage its credential and choose which apps list each of its models.",
                          items: connected) { card($0, status: statuses[$0.id]) }
            }
            if !available.isEmpty {
                CardGroup(title: connected.isEmpty ? "Connect a provider" : "Available",
                          detail: "Paste a key, or sign in with the provider’s own app or CLI. Its models appear here once it connects.",
                          items: available) { card($0, status: statuses[$0.id]) }
            }
            if shown.isEmpty {
                Text("No provider or model matches “\(query)”.").font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            if let chatModel, query.isEmpty {
                CodeHelperModels(model: model, chat: chatModel)
            }
        }
        .font(.system(size: 11.5))
        .onAppear {
            if let id = focus.provider { select(id) }
            reveal()
        }
        .onChange(of: focus.provider) { _, id in if let id { select(id) } }
        .onChange(of: focus.reveal) { _, _ in reveal() }
    }

    private func toolbar(statuses: [ProviderCardStatus]) -> some View {
        let connected = statuses.filter(\.on).count
        let models = statuses.reduce(0) { $0 + $1.models }
        let listed = statuses.reduce(0) { $0 + $1.listed }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                    TextField("Filter providers and models", text: $query).textFieldStyle(.plain).font(.system(size: 12))
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)) }
                            .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk).accessibilityLabel("Clear filter")
                    }
                }
                .padding(.horizontal, 9).frame(width: 260, height: 26)
                .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.raisedSurface))
                .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).strokeBorder(Semantic.hairline, lineWidth: 1))
                Spacer()
                Text("\(connected) connected · \(models) models · \(listed) listed")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(Semantic.secondaryInk)
                Button("Refresh") { Task { await model.discover() } }
                    .controlSize(.small).disabled(model.busy || model.catalogueRefreshing || focus.provider == nil)
                    .help(focus.provider == nil ? "Open a provider to refresh its models" : "Refresh the open provider’s models")
            }
            HStack(spacing: 10) {
                legend("CL", Chroma.claude, "Claude Desktop")
                legend("CX", Chroma.codex, "Codex / ChatGPT")
                legend("ML", Chroma.vibe, "Vibe")
                legend("AG", Chroma.antigravity, "Antigravity")
                Text("A lit chip lists the model in that app; click a model for its tier and priority.")
                    .foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
            }
            .font(.system(size: 10.5))
        }
    }

    private func legend(_ code: String, _ color: Color, _ name: String) -> some View {
        HStack(spacing: 4) { AppChip(text: code, on: true, color: color); Text(name).foregroundStyle(Semantic.secondaryInk) }
            .fixedSize()
    }

    private func card(_ provider: ProviderDefinition, status: ProviderCardStatus?) -> some View {
        let status = status ?? model.providerCardStatus(provider.id)
        let open = focus.provider == provider.id
        return ExpandableCard(expanded: open, accent: provider.presentation.color, toggle: { toggle(provider.id) }) {
            HStack(spacing: 12) {
                CardMark(presentation: provider.presentation, light: status.on ? Chroma.ok : nil, dimmed: !status.on)
                CardTitle(title: provider.presentation.displayProvider,
                          status: status.issue != nil && status.on ? "Refresh failed · " + status.text : status.text,
                          statusColor: status.issue != nil ? Chroma.warn : (status.on ? Semantic.secondaryInk : status.color))
            }
        } trailing: {
            if status.on {
                if status.models > 0 {
                    Text("\(status.listed) / \(status.models) listed")
                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Semantic.secondaryInk)
                }
            } else {
                Text(subscriptionProviders.contains(provider.id) ? "Sign in" : "Set up")
                    .font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
            }
        } content: {
            ProviderCardBody(model: model, focus: focus, provider: provider)
        }
        .id("provider-card-" + provider.id)
    }

    private func toggle(_ id: String) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            if focus.provider == id { focus.provider = nil } else { focus.provider = id }
            focus.route = nil
        }
    }

    /// The open card's provider becomes the hub's selected one: Save key and
    /// Refresh act on it. A key typed for another provider is dropped.
    private func select(_ id: String) {
        guard model.providerDefinitions.contains(where: { $0.id == id }) else { return }
        if model.selectedProvider != id { model.selectedProvider = id; model.secretDraft = "" }
    }

    private func reveal() {
        guard let id = focus.provider else { return }
        let target = focus.route.map { "route-" + $0 } ?? "provider-card-" + id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { scroll?.scrollTo(target, anchor: .center) }
        }
    }

    private func matches(_ provider: ProviderDefinition) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return true }
        if (provider.presentation.displayProvider + " " + provider.name + " " + provider.id).localizedCaseInsensitiveContains(needle) { return true }
        let ids = provider.id == "devin" ? ["devin", "devin-cli"] : [provider.id]
        return ids.flatMap { model.providerModels($0) }.contains { (model.modelLabel($0.id) + " " + $0.id).localizedCaseInsensitiveContains(needle) }
    }
}

// MARK: - Code tab helper models

extension BridgeModel {
    var codeHelperSlots: [ChatSubagents.Slot] { settings.chat_subagents?.slots ?? [] }
    /// Edit the helper list; an emptied list is saved as none, which keeps
    /// helpers on their parent's model.
    func updateCodeHelpers(_ change: (inout ChatSubagents) -> Void) {
        var value = settings.chat_subagents ?? ChatSubagents()
        change(&value)
        value.slots = Array(value.slots.prefix(ChatSubagents.limit))
        settings.chat_subagents = value.slots.isEmpty ? nil : value
    }
}

private let helperRoleTitles = ["explore": "Explore", "work": "Work", "background": "Background",
                                "review": "Review", "design": "Design", "browser": "Browser"]
private let helperRoleHelp = [
    "explore": "Read-only investigation. Parallel lanes use this when they name no job.",
    "work": "Edits and commands. A single helper uses this when it names no job.",
    "background": "Helpers that run while the conversation carries on.",
    "review": "Checking finished work. Prefers a model other than the one asking.",
    "design": "Visual and stylistic consistency, and keeping a long piece of work coherent.",
    "browser": "Web pages through the browser tools. Works best on a model that can see screenshots.",
]

/// Settings › Providers: the models the Code tab's delegated helpers run on,
/// in priority order, each tagged with the jobs it suits.
private struct CodeHelperModels: View {
    @ObservedObject var model: BridgeModel
    @ObservedObject var chat: ChatModel

    private var routes: [ChatRoute] { chat.models.filter(\.supportsTools) }
    private var slots: [ChatSubagents.Slot] { model.codeHelperSlots }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Code tab helpers").font(.system(size: 13, weight: .semibold)).foregroundStyle(Semantic.ink)
                Text("Up to \(ChatSubagents.limit) models for the helpers an agent delegates to, in priority order. Tag each with the jobs it suits. A helper whose model fails before it acts moves down the list, then to the agent’s own model. With no models here, helpers use the agent’s own model.")
                    .font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                ForEach(Array(slots.enumerated()), id: \.element.model) { index, slot in
                    if index > 0 { hairline }
                    row(index, slot)
                }
                if slots.count < ChatSubagents.limit {
                    if !slots.isEmpty { hairline }
                    addRow
                }
                hairline
                policy
            }
            .clipShape(RoundedRectangle(cornerRadius: HubTheme.Radius.panel, style: .continuous))
            .hubCard(cornerRadius: HubTheme.Radius.panel)
        }
    }

    private var hairline: some View { Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width) }

    private func route(_ id: String) -> ChatRoute? { chat.models.first { $0.id == id } }

    private func title(_ route: ChatRoute) -> String {
        route.label + " · " + route.connectionLabel + (route.accountLabel == "Default" ? "" : " · " + route.accountLabel)
    }

    /// Models not already holding another slot, plus this slot's own.
    private func choices(keeping current: String?) -> [ChatRoute] {
        let taken = Set(slots.map(\.model)).subtracting(current.map { [$0] } ?? [])
        return routes.filter { !taken.contains($0.id) }
    }

    private func row(_ index: Int, _ slot: ChatSubagents.Slot) -> some View {
        let current = route(slot.model)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("\(index + 1)").font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.tertiary).frame(width: 14)
                Picker("Helper model \(index + 1)", selection: Binding(get: { slot.model }, set: { id in
                    model.updateCodeHelpers { $0.slots[index] = .init(model: id, roles: slot.roles) }
                })) {
                    if current == nil { Text(slot.model.hasSuffix("|") ? String(slot.model.dropLast()) : slot.model).tag(slot.model) }
                    ForEach(choices(keeping: slot.model)) { route in Text(title(route)).tag(route.id) }
                }.labelsHidden().controlSize(.small).frame(maxWidth: 340, alignment: .leading)
                if let current, !current.efforts.isEmpty {
                    Picker("Effort for helper model \(index + 1)", selection: Binding(get: { slot.effort }, set: { level in
                        model.updateCodeHelpers { $0.slots[index].effort = level }
                    })) {
                        Text("Default effort").tag("")
                        ForEach(current.efforts, id: \.self) { level in Text(level.capitalized).tag(level) }
                        if !slot.effort.isEmpty && !current.efforts.contains(slot.effort) { Text(slot.effort).tag(slot.effort) }
                    }.labelsHidden().controlSize(.small).frame(width: 130)
                }
                Spacer(minLength: 4)
                iconButton("chevron.up", "Move helper model \(index + 1) up", disabled: index == 0) {
                    model.updateCodeHelpers { $0.slots.swapAt(index, index - 1) }
                }
                iconButton("chevron.down", "Move helper model \(index + 1) down", disabled: index == slots.count - 1) {
                    model.updateCodeHelpers { $0.slots.swapAt(index, index + 1) }
                }
                iconButton("minus.circle", "Remove helper model \(index + 1)") {
                    model.updateCodeHelpers { $0.slots.remove(at: index) }
                }
            }
            HStack(spacing: 5) {
                ForEach(ChatSubagents.roles, id: \.self) { role in
                    HelperRoleChip(title: helperRoleTitles[role] ?? role, help: helperRoleHelp[role] ?? "",
                                   on: slot.roles.contains(role)) {
                        model.updateCodeHelpers { value in
                            var roles = Set(value.slots[index].roles)
                            if roles.contains(role) { roles.remove(role) } else { roles.insert(role) }
                            value.slots[index].roles = ChatSubagents.roles.filter(roles.contains)
                        }
                    }
                }
                if slot.roles.isEmpty {
                    Text("Any job").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
            }.padding(.leading, 22)
            if let note = note(slot, current) {
                Label(note, systemImage: "exclamationmark.triangle").font(.system(size: 10.5))
                    .foregroundStyle(Chroma.warn).padding(.leading, 22)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
    }

    private func note(_ slot: ChatSubagents.Slot, _ current: ChatRoute?) -> String? {
        guard let current else { return "Not offered by a connected provider now, so helpers skip it." }
        if !current.supportsTools { return "This model cannot use tools, so helpers skip it." }
        if current.vision == false && (slot.roles.contains("browser") || slot.roles.contains("design")) {
            return "This model cannot see images or screenshots."
        }
        return nil
    }

    private var addRow: some View {
        HStack(spacing: 8) {
            Text("\(slots.count + 1)").font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.tertiary).frame(width: 14)
            Picker("Add a helper model", selection: Binding(get: { "" }, set: { id in
                guard !id.isEmpty else { return }
                model.updateCodeHelpers { $0.slots.append(.init(model: id)) }
            })) {
                Text(slots.isEmpty ? "Add the first helper model…" : "Add a helper model…").tag("")
                ForEach(choices(keeping: nil)) { route in Text(title(route)).tag(route.id) }
            }.labelsHidden().controlSize(.small).frame(maxWidth: 340, alignment: .leading)
                .disabled(choices(keeping: nil).isEmpty)
            if routes.isEmpty {
                Text("Connect a provider with tool-capable models first.").font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
    }

    private var policy: some View {
        let value = model.settings.chat_subagents ?? ChatSubagents()
        let empty = slots.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            Text("Helpers with no matching job").foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ModeCard(title: "Slot order", selected: value.unassigned == "order", accent: HubTheme.Accent.brand) {
                    model.updateCodeHelpers { $0.unassigned = "order" }
                }
                ModeCard(title: "Spread across slots", selected: value.unassigned == "spread", accent: HubTheme.Accent.brand) {
                    model.updateCodeHelpers { $0.unassigned = "spread" }
                }
            }
            Text(value.unassigned == "spread"
                 ? "Each new helper starts one slot further along, so parallel lanes get different models."
                 : "Every helper starts on slot 1 and moves down only if a model fails.")
                .font(.caption).foregroundStyle(.secondary)
            PreferenceToggle(title: "Only these models",
                             detail: "Refuse a helper model the agent names outside this list. The agent’s own model stays the last fallback.",
                             isOn: Binding(get: { value.strict }, set: { on in model.updateCodeHelpers { $0.strict = on } }),
                             accent: HubTheme.Accent.brand, disabled: empty)
        }
        .disabled(empty)
        .opacity(empty ? 0.55 : 1)
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func iconButton(_ symbol: String, _ label: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)).frame(width: 18, height: 18)
        }
        .buttonStyle(.plain).foregroundStyle(disabled ? Color.secondary.opacity(0.4) : Semantic.secondaryInk)
        .disabled(disabled).help(label).accessibilityLabel(label)
    }
}

/// A job a helper model is tagged for; lit while tagged.
private struct HelperRoleChip: View {
    var title: String
    var help: String
    var on: Bool
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 10.5, weight: .medium))
                .padding(.horizontal, 7).padding(.vertical, 2)
                .foregroundStyle(on ? HubTheme.Accent.brand : Semantic.secondaryInk)
                .background(Capsule().fill(on ? HubTheme.Accent.brand.opacity(0.16) : Semantic.selection))
        }
        .buttonStyle(.plain).help(help)
        .accessibilityLabel(title + " job").accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// An open provider card: the credential, the provider's actions, then its
/// models. The Devin card carries both of Devin's lanes, the agent-session
/// key (`devin`) and the installed CLI login (`devin-cli`).
private struct ProviderCardBody: View {
    @ObservedObject var model: BridgeModel
    @ObservedObject var focus: HubProviderFocus
    var provider: ProviderDefinition

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if provider.id == "devin" {
                SubscriptionCredential(model: model, provider: provider)
                ProviderActions(model: model, provider: provider)
                ProviderModels(model: model, focus: focus, provider: provider, title: "Routes")
                if let cli = model.providerDefinitions.first(where: { $0.id == "devin-cli" }) {
                    Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width).padding(.top, 12)
                    HStack(spacing: 8) {
                        ProviderMark(presentation: cli.presentation, size: 16)
                        Text("Devin CLI").font(.system(size: 12.5, weight: .semibold))
                        Text(model.shellProviderState(cli.id).text).foregroundStyle(Semantic.secondaryInk)
                    }.padding(.top, 8)
                    SubscriptionCredential(model: model, provider: cli)
                    ProviderModels(model: model, focus: focus, provider: cli, title: "Routes")
                }
            } else if subscriptionProviders.contains(provider.id) {
                SubscriptionCredential(model: model, provider: provider)
                ProviderActions(model: model, provider: provider)
                ProviderModels(model: model, focus: focus, provider: provider, title: "Routes")
            } else {
                ProviderCredential(model: model, provider: provider)
                ProviderActions(model: model, provider: provider)
                ProviderModels(model: model, focus: focus, provider: provider, title: "Models")
            }
        }
    }
}

/// Refresh, the provider's account page and Reconnect, with the last refresh
/// error under them.
private struct ProviderActions: View {
    @ObservedObject var model: BridgeModel
    var provider: ProviderDefinition
    var body: some View {
        let on = model.shellProviderState(provider.id).on
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button("Refresh models") { Task { await model.discover() } }
                    .disabled(model.busy || model.catalogueRefreshing || !on)
                if let url = URL(string: provider.setup_url), !provider.setup_url.isEmpty {
                    Button("Account ↗") { NSWorkspace.shared.open(url) }
                }
                Button("Reconnect") { Task { await model.reconnect() } }.disabled(model.busy)
                Spacer()
            }
            .controlSize(.small)
            if let issue = model.providerRefreshIssues[provider.id] {
                Text(issue).font(.system(size: 10.5)).foregroundStyle(Chroma.warn).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 6)
    }
}

/// An API provider's credential: its source (Vibe login, a pasted key, the
/// environment or an installed CLI), the key slots, and Ollama's daemon.
private struct ProviderCredential: View {
    @ObservedObject var model: BridgeModel
    var provider: ProviderDefinition
    var connection: ProviderConnection? { model.settings.providers[provider.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: provider.id == "ollama" ? "Daemon" : "Credential")
            if provider.id == "ollama" {
                HStack {
                    TextField("Daemon address", text: field(\.base_url)).textFieldStyle(.roundedBorder).controlSize(.small)
                    Button("Reconnect") { Task { await model.reconnect() } }.controlSize(.small).disabled(model.busy)
                }
                HStack { Text("Unload a finished model after").foregroundStyle(.secondary); Spacer()
                    Picker("", selection: model.ollamaIdleUnload) { ForEach([0, 30, 60, 90, 300, 900, -1], id: \.self) { Text(idleLabel($0)).tag($0) } }.labelsHidden().controlSize(.small).frame(width: 150) }
            } else {
                HStack(spacing: 8) {
                    Picker("", selection: field(\.credential_mode)) {
                        let modes = provider.credential_modes ?? ((provider.id == "mistral" ? ["vibe"] : []) + ["keychain", "environment"])
                        if modes.contains("vibe") { Text("Vibe login").tag("vibe") }
                        if modes.contains("keychain") { Text("Paste a key").tag("keychain") }
                        if modes.contains("environment") { Text("Environment").tag("environment") }
                        if modes.contains("cli") { Text("Installed CLI").tag("cli") }
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                    if provider.regions.count > 1 {
                        Picker("", selection: Binding(get: { connection?.region ?? "" }, set: { region in
                            model.settings.providers[provider.id]?.region = region
                            model.settings.providers[provider.id]?.base_url = provider.regions[region] ?? ""
                        })) { ForEach(provider.regions.keys.sorted(), id: \.self) { Text(regionLabel($0)).tag($0) } }.labelsHidden().controlSize(.small).frame(width: 120)
                    }
                    Spacer()
                }
                if connection?.credential_mode == "keychain" || provider.id == "mistral" {
                    if keyAccountProviders.contains(provider.id) { KeyAccountsSection(model: model, provider: provider.id).controlSize(.small) }
                    HStack(spacing: 8) {
                        SecureField(keyPlaceholder, text: $model.secretDraft)
                            .textFieldStyle(.roundedBorder).controlSize(.small).font(.system(size: 11.5, design: .monospaced))
                        Button { Task { await model.saveKey() } } label: { Text("Save key").foregroundStyle(HubTheme.Control.ink) }
                            .buttonStyle(.borderedProminent).tint(HubTheme.Accent.brand).controlSize(.small).disabled(model.busy || model.secretDraft.isEmpty)
                    }
                }
                switch connection?.credential_mode {
                case "vibe":
                    HStack { Text(model.vibeAlias.isEmpty ? "Start Vibe and sign in, then reconnect." : "Vibe model: " + model.vibeAlias).foregroundStyle(.secondary); Spacer(); Button("Open Vibe") { model.openVibe() }.controlSize(.small) }
                    CliAccountsSection(model: model, provider: provider.id).controlSize(.small)
                case "cli":
                    if cliAccountProviders.contains(provider.id) { CliAccountsSection(model: model, provider: provider.id).controlSize(.small) }
                    else { Text("Sign in through the \(provider.presentation.displayProvider) CLI itself, then save.").foregroundStyle(.secondary) }
                case "environment":
                    Text("Reads \(provider.credential_env ?? "the provider key") from the app’s launch environment.").foregroundStyle(.secondary)
                default:
                    EmptyView()
                }
                if chatSourceProviders.contains(provider.id) { ChatSourceRow(model: model, provider: provider) }
            }
        }
    }

    private func field(_ key: WritableKeyPath<ProviderConnection, String>) -> Binding<String> {
        Binding(get: { model.settings.providers[provider.id]?[keyPath: key] ?? "" }, set: { model.settings.providers[provider.id]?[keyPath: key] = $0 })
    }
    /// Names the slot a pasted key lands in, and whether it already holds one.
    private var keyPlaceholder: String {
        let active = connection?.key_account
        let label = connection?.key_accounts?.first { $0.id == active }?.label
        let found = model.keyAccountStates[provider.id].map { states in states.first { $0.id == active }?.found ?? false }
            ?? (model.providerStates[provider.id]?.credential_found == true)
        let suffix = label.map { " for \($0)" } ?? ""
        return found ? "Key saved\(suffix) ••••••••  (paste to replace)" : "Paste your \(provider.presentation.displayProvider) API key\(suffix)"
    }
    private func idleLabel(_ seconds: Int) -> String {
        if seconds < 0 { return "Keep in memory" }; if seconds == 0 { return "At turn end" }
        return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min"
    }
    private func regionLabel(_ region: String) -> String { ["ams": "Amsterdam", "sgp": "Singapore", "cn": "China"][region] ?? region.capitalized }
}

/// Claude Code, Codex CLI, Antigravity, Devin: the accounts a subscription
/// signs in with, or a pasted key where the provider takes one.
private struct SubscriptionCredential: View {
    @ObservedObject var model: BridgeModel
    var provider: ProviderDefinition

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: provider.id == "devin" ? "Credential" : "Accounts")
            if provider.id == "devin" {
                KeyAccountsSection(model: model, provider: provider.id).controlSize(.small)
                HStack(spacing: 8) {
                    SecureField("Devin API key (cog_ / pat_ / apk_)", text: $model.secretDraft).textFieldStyle(.roundedBorder).controlSize(.small)
                    Button("Save key") { Task { await model.saveKey() } }.controlSize(.small).disabled(model.busy || model.secretDraft.isEmpty)
                }
            } else {
                // A CLI-only provider (devin-cli, antigravity) has no key
                // source to pick between; offering one would write a mode
                // the worker rejects.
                if provider.credential_modes?.contains("keychain") ?? true {
                    Picker("", selection: Binding(get: { model.settings.providers[provider.id]?.credential_mode ?? "cli" }, set: { model.settings.providers[provider.id]?.credential_mode = $0 })) {
                        Text("Installed CLI").tag("cli"); Text("Paste a key").tag("keychain")
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                }
                if model.settings.providers[provider.id]?.credential_mode == "keychain" {
                    if keyAccountProviders.contains(provider.id) { KeyAccountsSection(model: model, provider: provider.id).controlSize(.small) }
                    HStack(spacing: 8) {
                        SecureField("API key", text: $model.secretDraft).textFieldStyle(.roundedBorder).controlSize(.small)
                        Button("Save key") { Task { await model.saveKey() } }.controlSize(.small).disabled(model.busy || model.secretDraft.isEmpty)
                    }
                } else if cliAccountProviders.contains(provider.id) {
                    CliAccountsSection(model: model, provider: provider.id).controlSize(.small)
                } else {
                    // "Devin CLI" already ends in CLI; don't double it.
                    let cliName = provider.presentation.displayProvider.hasSuffix(" CLI")
                        ? String(provider.presentation.displayProvider.dropLast(4)) : provider.presentation.displayProvider
                    Text("Sign in through the \(cliName) CLI itself, then save.").foregroundStyle(.secondary)
                }
                if chatSourceProviders.contains(provider.id) { ChatSourceRow(model: model, provider: provider) }
            }
        }
    }
}

/// Chat's second credential source (`chat_both_sources`): the Keychain key
/// while the CLI (or Mistral's Vibe) is active, the installed CLI (or Vibe)
/// otherwise. Claude Desktop and Codex keep following the picker above; the
/// worker saves only the opt-out, an explicit false; on is the default.
private struct ChatSourceRow: View {
    @ObservedObject var model: BridgeModel
    var provider: ProviderDefinition
    var body: some View {
        let mode = model.settings.providers[provider.id]?.credential_mode
        let title = mode == "cli" || mode == "vibe" ? "Also show API key models in Chat"
            : provider.id == "mistral" ? "Also show Vibe accounts in Chat"
            : "Also show CLI models in Chat"
        PreferenceToggle(title: title, detail: "Desktop apps keep using the selected source.",
            help: "Chat labels each model with its source. Both sources are shown by default once you set them up.",
            isOn: Binding(get: { model.settings.providers[provider.id]?.chat_both_sources != false },
                          set: { model.settings.providers[provider.id]?.chat_both_sources = $0 ? nil : false }),
            accent: provider.presentation.color)
    }
}

/// A provider's models (or a subscription's routes), with a finder for long
/// lists. A click opens a model's details under its row.
private struct ProviderModels: View {
    @ObservedObject var model: BridgeModel
    @ObservedObject var focus: HubProviderFocus
    var provider: ProviderDefinition
    var title: String
    @State private var search = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let all = model.providerModels(provider.id)
        let on = model.shellProviderState(provider.id).on
        let query = search.trimmingCharacters(in: .whitespaces)
        let shown = query.isEmpty ? all : all.filter { (model.modelLabel($0.id) + " " + $0.id).localizedCaseInsensitiveContains(query) }
        let listed = all.filter { model.routeListedAnywhere($0.id) }.count
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: title, trailing: all.isEmpty ? "" : "\(listed) / \(all.count) listed")
            if all.isEmpty {
                Text(emptyText(on: on)).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 14)
            } else {
                if all.count > 6 {
                    TextField(title == "Routes" ? "Find a route" : "Find a model", text: $search)
                        .textFieldStyle(.roundedBorder).controlSize(.small).frame(maxWidth: 260)
                }
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(shown) { entry in
                        let open = focus.route == entry.id
                        ModelRow(model: model, entry: entry, accent: provider.presentation.color, focused: open) {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { focus.route = open ? nil : entry.id }
                        }
                        .id("route-" + entry.id)
                        if open {
                            ModelDetail(model: model, entry: entry, accent: provider.presentation.color)
                                .padding(.leading, 18).padding(.top, 2).padding(.bottom, 6)
                        }
                    }
                }
            }
        }
    }

    private func emptyText(on: Bool) -> String {
        let noun = title.lowercased()
        if on { return "No \(noun) reported yet. Refresh to retry." }
        return subscriptionProviders.contains(provider.id) ? "Sign in to list \(noun)." : "Save a key to list \(noun)."
    }
}

/// A model's settings, open under its row: the route id and context, its
/// Claude tier, which apps list it, and its subagent priority.
private struct ModelDetail: View {
    @ObservedObject var model: BridgeModel
    var entry: ModelEntry
    var accent: Color
    private let labelWidth: CGFloat = 108

    var body: some View {
        let claude = model.claudeEntry(entry.id)
        let inCodex = model.settings.codex_catalogue?.contains(entry.id) ?? false
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.id).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer(minLength: 8)
                Text(model.contextLabel(entry) + " context" + speedSummary(entry)).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                label("Claude tier")
                TierStrip(current: claude?.tier) { tier in
                    guard let tier else { model.removeClaudeRoute(entry.id); return }
                    if model.settings.claude_catalogue == nil { model.settings.claude_catalogue = model.claudeCatalogue }
                    if model.claudeEntry(entry.id) == nil { model.addClaudeRoute(entry.id, tier: tier) } else { model.claudeTier(for: entry.id).wrappedValue = tier }
                }
                .frame(maxWidth: 320)
                Toggle("Tier default", isOn: Binding(get: { claude.map(model.isClaudeTierDefault) ?? false },
                                                     set: { if $0 { model.makeClaudeTierDefault(entry.id) } }))
                    .toggleStyle(.switch).controlSize(.mini).tint(accent).disabled(claude == nil).fixedSize()
                    .help("The model Claude Desktop opens this tier on")
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                label("Listed in")
                appToggle("Claude", Chroma.claude, Binding(get: { claude != nil }, set: { on in
                    if on { if model.settings.claude_catalogue == nil { model.settings.claude_catalogue = model.claudeCatalogue }; model.addClaudeRoute(entry.id) } else { model.removeClaudeRoute(entry.id) } }))
                appToggle("Codex", Chroma.codex, Binding(get: { inCodex }, set: { model.codexMaterialise(); model.codexSetListed(entry.id, $0) }))
                appToggle("Vibe", Chroma.vibe, Binding(get: { model.vibeListed(entry.id) }, set: { model.vibeMaterialise(); model.vibeSetListed(entry.id, $0) }))
                appToggle("Antigravity", Chroma.antigravity, Binding(get: { model.antigravityListed(entry.id) }, set: { model.antigravityMaterialise(); model.antigravitySetListed(entry.id, $0) }))
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                label("Subagent priority")
                Stepper("", value: Binding(get: { model.settings.codex_subagent_rank?[entry.id] ?? 0 }, set: { model.codexSetRank(entry.id, $0 == 0 ? nil : $0) }), in: 0...5)
                    .labelsHidden().controlSize(.mini)
                Text(model.settings.codex_subagent_rank?[entry.id].map(String.init) ?? "auto").font(.system(size: 10.5, design: .monospaced))
                Spacer(minLength: 0)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(accent.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(accent.opacity(0.22), lineWidth: 0.5))
    }

    private func label(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).lineLimit(1).frame(width: labelWidth, alignment: .leading)
    }
    private func appToggle(_ title: String, _ color: Color, _ isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) { Text(title).foregroundStyle(.secondary) }
            .toggleStyle(.switch).controlSize(.mini).tint(color).fixedSize()
    }
}

/// One-line segmented picker for a route's Claude tier. The five names sit as
/// plain labels in a single raised track and the active one is filled with its
/// tier colour (the same tint the route list uses).
private struct TierStrip: View {
    var current: String?
    var select: (String?) -> Void
    var body: some View {
        HStack(spacing: 0) {
            segment("Off", id: nil, tint: Color.secondary)
            ForEach(tierOrder, id: \.self) { tier in
                Spacer(minLength: 0)
                segment(claudeTiers.first { $0.id == tier }?.label ?? tier, id: tier, tint: Chroma.tiers[tier] ?? Chroma.claude)
            }
        }
        .padding(3)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8).fill(Semantic.raisedSurface))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Semantic.hairline, lineWidth: 1))
        .animation(.easeOut(duration: 0.16), value: current)
    }
    private func segment(_ text: String, id: String?, tint: Color) -> some View {
        let on = current == id
        return Button { select(id) } label: {
            Text(text)
                .font(.system(size: 10.5, weight: on ? .semibold : .medium))
                .foregroundStyle(on ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 5).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(on ? tint.opacity(id == nil ? 0.18 : 0.3) : .clear))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(on ? tint.opacity(id == nil ? 0.35 : 0.55) : .clear, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain).help(id == nil ? "Remove this route from Claude Desktop" : "List this route under the \(text) tier in Claude Desktop")
    }
}

// MARK: - Desktop apps

/// The four desktop apps the hub launches on its own profile.
private enum DesktopApp: String, CaseIterable, Identifiable {
    case claude, codex, vibe, antigravity
    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: return "Claude Desktop"
        case .codex: return "Codex / ChatGPT"
        case .vibe: return "Vibe Desktop"
        case .antigravity: return "Antigravity"
        }
    }
    var short: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .vibe: return "Vibe"
        case .antigravity: return "Antigravity"
        }
    }
    var accent: Color {
        switch self {
        case .claude: return Chroma.claude
        case .codex: return Chroma.codex
        case .vibe: return Chroma.vibe
        case .antigravity: return Chroma.antigravity
        }
    }
    /// The provider whose mark the app wears.
    var logo: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .vibe: return "mistral"
        case .antigravity: return "antigravity"
        }
    }

    @MainActor func installed(_ model: BridgeModel) -> Bool {
        switch self {
        case .claude: return model.claudeInstalled
        case .codex: return model.codexAppPath != nil
        case .vibe: return model.vibeAppPath != nil
        case .antigravity: return model.antigravityAppPath != nil
        }
    }
    @MainActor func count(_ model: BridgeModel) -> Int {
        switch self {
        case .claude: return model.claudeCatalogue.count
        case .codex: return model.codexCuratedRoutes.count
        case .vibe: return model.vibeRoutes.count
        case .antigravity: return model.antigravityRoutes.count
        }
    }
    @MainActor func running(_ model: BridgeModel) -> Bool {
        switch self {
        case .claude: return model.claudeRunning
        case .codex: return model.codexRunning
        case .vibe: return model.vibeRunning
        case .antigravity: return model.antigravityRunning
        }
    }
    /// Running on the hub's profile.
    @MainActor func live(_ model: BridgeModel) -> Bool {
        switch self {
        case .claude: return model.claudeRunning && model.profileActive
        case .codex: return model.codexRunning && model.codexProfileActive
        case .vibe: return model.vibeRunning && model.vibeProfileActive
        case .antigravity: return model.antigravityRunning && model.antigravityProfileActive
        }
    }
    @MainActor func canLaunch(_ model: BridgeModel) -> Bool {
        switch self {
        case .claude: return model.claudeInstalled
        case .codex: return model.codexAppPath != nil && model.settings.codex_model != nil
        case .vibe: return model.vibeAppPath != nil && model.settings.vibe_model != nil
        case .antigravity: return model.antigravityAppPath != nil && model.settings.antigravity_model != nil
        }
    }
    /// Whether the app's own setup is waiting to be put back. Antigravity's
    /// is restored on quit and offers no button.
    @MainActor func recoveryNeeded(_ model: BridgeModel) -> Bool {
        switch self {
        case .claude: return model.recoveryNeeded
        case .codex: return model.codexRecoveryNeeded
        case .vibe: return model.vibeRecoveryNeeded
        case .antigravity: return false
        }
    }
    /// What the open app needs from the user before a launch from here.
    var otherProfileNote: String {
        switch self {
        case .claude: return "Claude is open with another profile. Quit it first."
        case .codex: return "The app is open. Launching asks before restarting it."
        case .vibe: return "Vibe is open. Quit it, then launch it here."
        case .antigravity: return "Antigravity is open. Quit it, then launch it here."
        }
    }

    @MainActor func launch(_ model: BridgeModel) async {
        switch self {
        case .claude: await model.launchClaude()
        case .codex: await model.launchCodex()
        case .vibe: await model.launchVibe()
        case .antigravity: await model.launchAntigravity()
        }
    }
    @MainActor func restore(_ model: BridgeModel) async {
        switch self {
        case .claude: await model.restore()
        case .codex: await model.restoreCodex()
        case .vibe: await model.restoreVibe()
        case .antigravity: await model.restoreAntigravity()
        }
    }
}

/// Settings › Desktop Apps: one card per app. Its header shows whether it
/// runs on the hub's profile and launches it; open, it holds the app's
/// catalogue (what its model picker lists and opens on) and preferences.
struct HubDesktopAppsSettingsView: View {
    @ObservedObject var model: BridgeModel
    /// Opens a model's provider card in Settings › Providers.
    var jump: (String) -> Void
    @AppStorage("hubSettingsOpenApp") private var openApp = DesktopApp.claude.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CardGroup(title: "", detail: "",
                  items: DesktopApp.allCases) { app in
            ExpandableCard(expanded: openApp == app.rawValue, accent: app.accent, toggle: {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { openApp = openApp == app.rawValue ? "" : app.rawValue }
            }) {
                header(app)
            } trailing: {
                launchButton(app)
            } content: {
                details(app)
            }
        }
        .font(.system(size: 11.5))
    }

    private func header(_ app: DesktopApp) -> some View {
        let installed = app.installed(model)
        let live = app.live(model)
        let running = app.running(model)
        let state = !installed ? "Not installed" : live ? "Running on the hub profile" : running ? "Open with another profile" : "Closed"
        let color: Color = !installed ? Chroma.warn : running && !live ? Chroma.warn : Semantic.secondaryInk
        return HStack(spacing: 12) {
            CardMark(presentation: model.providerDefinitions.first { $0.id == app.logo }?.presentation,
                     light: live ? Chroma.ok : (running ? Chroma.warn : nil), dimmed: !installed)
            CardTitle(title: app.title, status: installed ? "\(state) · \(app.count(model)) in picker" : state, statusColor: color)
        }
    }

    private func launchButton(_ app: DesktopApp) -> some View {
        let live = app.live(model)
        return Button { Task { await app.launch(model) } } label: {
            Text(live ? "Show" : "Launch").foregroundStyle(HubTheme.Control.ink).frame(minWidth: 52)
        }
        .buttonStyle(.borderedProminent).tint(app.accent).controlSize(.small)
        .disabled(model.busy || !app.canLaunch(model))
        .help(app.installed(model) ? (app.canLaunch(model) ? (live ? "Show \(app.title)" : "Launch \(app.title) with this catalogue") : "Choose a default model first") : "Install \(app.title) first")
    }

    @ViewBuilder private func details(_ app: DesktopApp) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if app.installed(model) && app.running(model) && !app.live(model) {
                Text(app.otherProfileNote).font(.system(size: 10.5)).foregroundStyle(Chroma.warn).padding(.top, 6)
            }
            switch app {
            case .claude:
                ClaudeCatalogue(model: model, jump: jump)
                ClaudePreferences(model: model)
            case .codex:
                CodexCatalogue(model: model)
                CodexPreferences(model: model)
            case .vibe:
                PickerCatalogue(model: model, app: .vibe, jump: jump)
                SectionLabel(text: "Appearance")
                PreferenceToggle(title: "Provider accent colours and logos", detail: "Uses a helper unsupported by Mistral.",
                    help: "Provider Hub launches Vibe with a DevTools helper to show logos in the model picker and colour the tool steps.",
                    isOn: $model.settings.vibe_accent, accent: Chroma.vibe)
            case .antigravity:
                PickerCatalogue(model: model, app: .antigravity, jump: jump)
                SectionLabel(text: "Appearance")
                PreferenceToggle(title: "Provider accent colours and logos", isOn: $model.settings.antigravity_accent, accent: Chroma.antigravity)
            }
            if app.recoveryNeeded(model) {
                SectionLabel(text: "Previous setup")
                HStack(spacing: 8) {
                    Button("Restore previous setup") { Task { await app.restore(model) } }
                        .controlSize(.small).disabled(model.busy || app.running(model))
                    Text(app.running(model) ? "Quit \(app.short) first." : "Puts back the setup \(app.short) had before Provider Hub launched it.")
                        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

/// A route row in an app's catalogue, with the way to its provider card.
private struct CatalogueRouteRow: View {
    @ObservedObject var model: BridgeModel
    var route: String
    var accent: Color
    var jump: (String) -> Void
    var body: some View {
        HStack(spacing: 8) {
            if let presentation = model.modelEntry(route)?.presentation { ProviderMark(presentation: presentation, size: 16) }
            Text(model.modelLabel(route)).lineLimit(1)
            Spacer()
            Button("Change") { jump(route) }.buttonStyle(.borderless).font(.system(size: 10.5)).foregroundStyle(.secondary)
                .help("Open this model in Providers")
        }.padding(.horizontal, 8).padding(.vertical, 4).hubCard(cornerRadius: 6, accent: accent)
    }
}

private struct ClaudeCatalogue: View {
    @ObservedObject var model: BridgeModel
    var jump: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: "Catalogue", trailing: "\(model.claudeCatalogue.count) listed")
            HStack(spacing: 6) {
                ModeCard(title: "All compatible", selected: model.claudeMode == "all", accent: Chroma.claude) { model.setClaudeMode("all") }
                ModeCard(title: "Custom", selected: model.claudeMode == "curate", accent: Chroma.claude) { model.setClaudeMode("curate") }
                ModeCard(title: "Five slots", selected: model.claudeMode == "slots", accent: Chroma.claude) { model.setClaudeMode("slots") }
            }
            if model.claudeMode == "slots" {
                SectionLabel(text: "Slots")
                ForEach(slots, id: \.id) { slot in
                    HStack { Text(slot.label).font(.system(size: 11.5, weight: .semibold)).frame(width: 70, alignment: .leading)
                        Picker("", selection: Binding(get: { model.settings.mappings[slot.id] ?? "" }, set: { model.settings.mappings[slot.id] = $0 })) {
                            ForEach(model.routeOptions, id: \.self) { route in Text(model.modelLabel(route)).tag(route) }
                        }.labelsHidden().controlSize(.small) }
                }
            } else {
                SectionLabel(text: "Tier defaults")
                ForEach(claudeTiers, id: \.id) { tier in
                    HStack(spacing: 8) {
                        Text(tier.label).font(.system(size: 11.5, weight: .semibold)).frame(width: 52, alignment: .leading)
                        if let entry = model.claudeCatalogue.first(where: { $0.tier == tier.id && model.isClaudeTierDefault($0) }) {
                            if let presentation = model.modelEntry(entry.route)?.presentation { ProviderMark(presentation: presentation, size: 16) }
                            Text(model.modelLabel(entry.route)).lineLimit(1)
                            Spacer()
                            Button("Change") { jump(entry.route) }.buttonStyle(.borderless).font(.system(size: 10.5)).foregroundStyle(.secondary)
                                .help("Open this model in Providers")
                        } else {
                            Text("none · nearest tier stands in").foregroundStyle(.tertiary); Spacer()
                        }
                    }.padding(.horizontal, 8).padding(.vertical, 4).hubCard(cornerRadius: 6, accent: Chroma.claude)
                }
                Text("Choose a model in Providers to change its tier.")
                    .font(.system(size: 10)).foregroundStyle(.tertiary).padding(.top, 2)
            }
        }
    }
}

private struct ClaudePreferences: View {
    @ObservedObject var model: BridgeModel
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: "Claude Code")
            PreferenceToggle(title: "Show Provider Hub models in Claude Code",
                help: "While the Provider Hub profile is active, Claude Code lists each model in the catalogue and applies its Claude tier.",
                isOn: $model.settings.claude_code_settings, accent: Chroma.claude)
            PreferenceToggle(title: "Ultracode workflows", detail: "Available for Fable, Opus and Sonnet.",
                isOn: $model.settings.claude_workflows, accent: Chroma.claude)
            SectionLabel(text: "Permissions")
            PreferenceToggle(title: "Auto mode", detail: "Claude chooses who reviews approvals.", isOn: $model.settings.auto_mode, accent: Chroma.claude)
            SectionLabel(text: "Features", trailing: "Applies at next launch")
            PreferenceToggle(title: "Dictation", isOn: $model.settings.claude_features.dictation, accent: Chroma.claude)
            PreferenceToggle(title: "Built-in browser", isOn: $model.settings.claude_features.builtin_browser, accent: Chroma.claude)
            PreferenceToggle(title: "Claude in Chrome", isOn: $model.settings.claude_features.claude_in_chrome, accent: Chroma.claude)
            PreferenceToggle(title: "Scheduled tasks", isOn: $model.settings.claude_features.scheduled_tasks, accent: Chroma.claude)
            PreferenceToggle(title: "Cowork tab", isOn: $model.settings.claude_features.cowork_tab, accent: Chroma.claude)
        }
    }
}

private struct CodexCatalogue: View {
    @ObservedObject var model: BridgeModel
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: "Catalogue", trailing: "\(model.codexCuratedRoutes.count) listed")
            HStack(spacing: 6) {
                ModeCard(title: "All compatible", selected: model.codexMode == "all", accent: Chroma.codex) { model.setCodexMode("all") }
                ModeCard(title: "Custom", selected: model.codexMode == "custom", accent: Chroma.codex) { model.setCodexMode("custom") }
            }
            SectionLabel(text: "Default model")
            Picker("Default model", selection: Binding(get: { model.settings.codex_model ?? "" }, set: { model.codexMaterialise(); model.settings.codex_model = $0.isEmpty ? nil : $0 })) {
                Text("Choose a model…").tag("")
                ForEach(model.codexCuratedRoutes, id: \.self) { route in Text(model.modelLabel(route)).tag(route) }
            }.labelsHidden().controlSize(.small).frame(maxWidth: 260, alignment: .leading)
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Rank preferred models first. Unranked models follow automatically.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(1...5, id: \.self) { rank in
                        let holders = (model.settings.codex_subagent_rank ?? [:]).filter { $0.value == rank }.map(\.key).sorted()
                        HStack(spacing: 8) {
                            Text("\(rank)").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(.tertiary).frame(width: 14)
                            Picker("Subagent priority \(rank)", selection: Binding(get: { holders.first ?? "" }, set: { route in
                                model.codexMaterialise()
                                var ranks = (model.settings.codex_subagent_rank ?? [:]).filter { $0.value != rank }
                                if !route.isEmpty { ranks[route] = rank }
                                model.settings.codex_subagent_rank = ranks.isEmpty ? nil : ranks })) {
                                Text("Automatic").tag("")
                                ForEach(model.codexCuratedRoutes, id: \.self) { route in Text(model.modelLabel(route)).tag(route) }
                            }.labelsHidden().controlSize(.small).frame(maxWidth: 320)
                            if holders.count > 1 { Text("+\(holders.count - 1)").foregroundStyle(Chroma.warn) }
                        }
                    }
                }.padding(.vertical, 4)
            } label: {
                HStack {
                    Text("Subagent priorities").fontWeight(.medium)
                    if let count = model.settings.codex_subagent_rank?.count, count > 0 {
                        Text("\(count) configured").foregroundStyle(.secondary)
                    }
                }
            }.padding(.top, 6)
        }
    }
}

private struct CodexPreferences: View {
    @ObservedObject var model: BridgeModel
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            CodexDiskRootProjectsWarning(model: model)
            SectionLabel(text: "ChatGPT")
            PreferenceToggle(title: "Use ChatGPT Voice and image generation",
                help: "Keeps your ChatGPT sign-in in Codex. Availability depends on your account and workspace. Start Voice in Codex or request an image in chat. If you use the desktop helper, allow microphone access for Provider Hub.",
                isOn: $model.settings.codex_chatgpt_account, accent: Chroma.codex)
            CodexNativeCapabilitiesStatus(model: model)
            SectionLabel(text: "Appearance")
            PreferenceToggle(title: "Provider accent colours", isOn: $model.settings.codex_accent_slider, accent: Chroma.codex)
            PreferenceToggle(title: "Quick composer for recent local chats", isOn: $model.settings.codex_quick_composer, accent: Chroma.codex)
            HStack(spacing: 4) {
                Text("Both options use a desktop helper unsupported by OpenAI.").font(.caption).foregroundStyle(.secondary)
                HubInfoButton(title: "Codex desktop helper", text: "The helper can control Codex through a private DevTools pipe until Codex quits. macOS may attribute permission requests to Provider Hub. Relaunch Codex from Provider Hub after an update to use the helper again.")
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    if !model.settings.codex_accent_slider {
                        Text("Enable provider accent colours to use these options.").font(.caption).foregroundStyle(.secondary)
                    }
                    PreferenceToggle(title: "Hide the ChatGPT usage banner",
                        help: "Native mode still shows account limits and unrecognised usage notices.",
                        isOn: $model.settings.codex_hide_usage_banner, accent: Chroma.codex, disabled: !model.settings.codex_accent_slider)
                    PreferenceToggle(title: "Keep sending to providers when ChatGPT usage runs out",
                        detail: "ChatGPT limits still apply to native models, Voice and images.",
                        isOn: $model.settings.codex_unlock_composer, accent: Chroma.codex, disabled: !model.settings.codex_accent_slider)
                }.padding(.vertical, 4)
            } label: {
                HStack {
                    Text("ChatGPT usage limits")
                    if model.settings.codex_hide_usage_banner || model.settings.codex_unlock_composer {
                        Text(model.settings.codex_accent_slider ? "Custom" : "Needs accent colours").foregroundStyle(.secondary)
                    }
                }
            }.padding(.top, 4)
            SectionLabel(text: "Tools and goals")
            PreferenceToggle(title: "Patch-based file editing", detail: "Supported edits appear in Review and Undo.", isOn: $model.settings.codex_apply_patch_all, accent: Chroma.codex)
            PreferenceToggle(title: "Allow token limits on goals",
                detail: model.settings.codex_goal_budget ? "A goal can stop unfinished when it reaches its limit." : nil,
                help: "Models can set a token limit when they create or update a goal. Reaching that limit can stop work before the goal is complete. Your plan’s limits always apply.",
                isOn: $model.settings.codex_goal_budget, accent: Chroma.codex)
        }
    }
}

/// Vibe's and Antigravity's catalogue: every compatible route or a chosen
/// list, the route the app opens on, and the routes listed. Each app reads
/// both from its own configuration, which the hub writes at launch.
private struct PickerCatalogue: View {
    @ObservedObject var model: BridgeModel
    var app: DesktopApp
    var jump: (String) -> Void

    private var routes: [String] { app == .vibe ? model.vibeRoutes : model.antigravityRoutes }
    private var mode: String { app == .vibe ? model.vibeMode : model.antigravityMode }
    private func setMode(_ value: String) { if app == .vibe { model.setVibeMode(value) } else { model.setAntigravityMode(value) } }
    private var defaultModel: Binding<String> {
        Binding(get: { (app == .vibe ? model.settings.vibe_model : model.settings.antigravity_model) ?? "" },
                set: { value in
                    if app == .vibe { model.vibeMaterialise(); model.settings.vibe_model = value.isEmpty ? nil : value }
                    else { model.antigravityMaterialise(); model.settings.antigravity_model = value.isEmpty ? nil : value }
                })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: "Catalogue", trailing: "\(routes.count) listed")
            HStack(spacing: 6) {
                ModeCard(title: "All compatible", selected: mode == "all", accent: app.accent) { setMode("all") }
                ModeCard(title: "Custom", selected: mode == "custom", accent: app.accent) { setMode("custom") }
            }
            SectionLabel(text: "Default model")
            Picker("", selection: defaultModel) {
                Text("Choose a model…").tag("")
                ForEach(routes, id: \.self) { route in Text(model.modelLabel(route)).tag(route) }
            }.labelsHidden().controlSize(.small).frame(maxWidth: 260, alignment: .leading)
            SectionLabel(text: "Listed models")
            ForEach(routes, id: \.self) { route in CatalogueRouteRow(model: model, route: route, accent: app.accent, jump: jump) }
            if routes.isEmpty {
                Text("List models from Providers with the \(app == .vibe ? "ML" : "AG") chip.").foregroundStyle(.tertiary)
            }
        }
    }
}

// MARK: - Gateway

/// Shared gateway preferences inside the unified Settings workspace.
struct HubGatewaySettingsView: View {
    @ObservedObject var model: BridgeModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: "Gateway")
                PreferenceToggle(title: "Stop the gateway when both apps close", detail: "The menu bar app stays available.",
                    isOn: $model.settings.auto_stop, accent: Chroma.one)
                HStack {
                    Text("Port").foregroundStyle(.secondary)
                    TextField("", value: $model.settings.port, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 80)
                    Spacer()
                }
                Text("Changing shared settings while a desktop app is live requires quitting both apps first.")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.panel)
        }
    }
}

// MARK: - Audit

/// This gateway run's requests, behind the debug-only `hubShowAudit` default.
struct HubAuditSheet: View {
    @ObservedObject var model: BridgeModel
    var close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Audit").font(.system(size: 15, weight: .semibold)); Text("this gateway run").foregroundStyle(.secondary); Spacer(); Button("Close", action: close) }
            HStack(spacing: 8) {
                tile("\(model.completed)", "completed"); tile("\(model.activeRequests)", "in flight"); tile("\(model.failures)", "failed"); tile((model.inputTokens + model.outputTokens).formatted(), "tokens")
            }
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(model.activity) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(String(entry.time.dropFirst(11).prefix(8))).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                                Text(entry.event).frame(width: 90, alignment: .leading)
                                Text(model.modelLabel(entry.model)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                Text(entry.status.map(String.init) ?? "").font(.system(size: 10, design: .monospaced)).foregroundStyle(entry.event == "completed" ? Chroma.ok : Chroma.warn)
                            }
                            if let usage = entry.usage {
                                Text(entry.sourceSummary).foregroundStyle(.secondary)
                                Text(usage.summary).font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }.font(.system(size: 11)).padding(.vertical, 3)
                    }
                    if model.activity.isEmpty { Text("No requests yet").foregroundStyle(.secondary).padding() }
                }
            }.frame(height: 220)
            HStack { Button("Open data folder") { NSWorkspace.shared.open(model.root) }; Spacer() }
        }.padding(16).frame(width: 560)
    }

    private func tile(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) { Text(value).font(.system(size: 16, weight: .semibold, design: .rounded)); Text(label).font(.system(size: 10)).foregroundStyle(.secondary) }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading).hubCard(cornerRadius: 8)
    }
}

/// " · Fast, Ultrafast" for a route's speed ladder, or "" at Standard only.
private func speedSummary(_ entry: ModelEntry) -> String {
    if let speeds = entry.speed_options, !speeds.isEmpty { return " · " + speeds.map(\.label).joined(separator: ", ") }
    return entry.fast_mode == true ? " · Fast" : ""
}
