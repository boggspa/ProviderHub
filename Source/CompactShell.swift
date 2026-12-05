import AppKit
import SwiftUI

// The compact design: one window whose left rail lists providers,
// subscriptions and the two desktop apps, a middle pane for whichever tab is
// selected, and a right column for status, actions and the selected model's
// settings. It binds to the same BridgeModel as the classic pages, so both
// designs edit the same unsaved settings and either can save or launch.
// Spec: Source/HubUI/mockups/provider-hub-shell-v3.template.html.

enum ShellTab: Hashable { case provider(String), claude, codex, vibe, antigravity, settings }

enum Chroma {
    static let one = Color(red: 0x5a / 255, green: 0x8c / 255, blue: 0xff / 255)
    static let two = Color(red: 0xbf / 255, green: 0x7c / 255, blue: 0xff / 255)
    static let three = Color(red: 0x41 / 255, green: 0xc7 / 255, blue: 0xe5 / 255)
    static let claude = Color(red: 0xd9 / 255, green: 0x7b / 255, blue: 0x3a / 255)
    static let codex = Color(red: 0x70 / 255, green: 0x5a / 255, blue: 0xff / 255)
    static let vibe = Color(red: 0xf7 / 255, green: 0x6a / 255, blue: 0x2c / 255)
    static let antigravity = Color(red: 0x4f / 255, green: 0x7c / 255, blue: 0xf6 / 255)
    static let ok = Color(red: 0x3e / 255, green: 0xcf / 255, blue: 0x8e / 255)
    static let warn = Color(red: 0xf5 / 255, green: 0xb6 / 255, blue: 0x42 / 255)
    static let bad = Color(red: 1, green: 0x5d / 255, blue: 0x5d / 255)
    static let tiers: [String: Color] = ["fable": two, "opus": HubTheme.Accent.brand, "sonnet": one, "haiku": three]
}

/// Shorthands for the semantic colours the shell lays over the glass.
private typealias Semantic = HubTheme.Semantic

private let subscriptionProviders: Set<String> = ["claude", "codex", "antigravity", "devin", "devin-cli"]
private let cliAccountProviders: Set<String> = ["codex", "claude", "antigravity", "devin-cli"]
/// Providers with both an API-key source and an installed-CLI source, which
/// Chat can list side by side. Mirrors `hub_config.CHAT_SOURCE_PROVIDERS`.
// Matches hub_config.CHAT_SOURCE_PROVIDERS: every provider with a second credential source.
private let chatSourceProviders: Set<String> = ["codex", "claude", "mistral", "muse", "grok"]
private let tierOrder = ["fable", "opus", "sonnet", "haiku"]

// MARK: - Model helpers the shell needs that the classic panes keep in views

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
}

// MARK: - Shell

struct CompactShell: View {
    @ObservedObject var model: BridgeModel
    @AppStorage(HubTheme.WindowStyle.defaultsKey) private var windowStyle = HubTheme.WindowStyle.Mode.glass
    @State private var tab: ShellTab = .provider("mistral")
    @State private var railOpen = false
    @State private var focusedRoute: String?
    @State private var search = ""
    @State private var showAudit = false
    @State private var tabBeforeSettings: ShellTab = .provider("mistral")
    @State private var settingsSection: HubSettingsSection = .modelUsage
    @Namespace private var rail
    @Environment(\.hubWindow) private var hubWindow

    var apiProviders: [ProviderDefinition] { model.providerDefinitions.filter { !subscriptionProviders.contains($0.id) } }
    /// `devin-cli` stays a real provider id (its routes, Chat rows and
    /// credential lane are unchanged) but shares the Devin tab: the rail
    /// shows one Devin entry whose pane carries both credential sources.
    var cliProviders: [ProviderDefinition] { model.providerDefinitions.filter { subscriptionProviders.contains($0.id) && $0.id != "devin-cli" } }
    var auditAllowed: Bool { UserDefaults.standard.bool(forKey: "hubShowAudit") }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            // The switch's place in both halves of the window: under the
            // title row, at the left. The rail is too narrow to hold it.
            if let hubWindow { HubModeSwitchBand(tabs: hubWindow.tabs) }
            if tab == .settings {
                HubSettingsWorkspace(
                    chatModel: nil,
                    bridgeModel: model,
                    tabs: nil,
                    backLabel: "Back to Providers",
                    section: $settingsSection,
                    onClose: { tab = tabBeforeSettings }
                )
            } else {
                HStack(spacing: 0) {
                    railView.hubGlassPane(.sidebar).frame(width: railOpen ? 176 : 52)
                    mainPane.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    sidePane.hubGlassPane(.inspector).frame(width: 224)
                }
            }
        }
        .font(.system(size: 11.5))
        .environment(\.hubSurfaceStyle, windowStyle)
        .background {
            if windowStyle == .glass {
                // The same 75% scrim Chat lays over its glass, so the two
                // halves read as one surface; the chroma wash stays beneath.
                VibrancyBackground().overlay(HubTheme.Semantic.glassScrim).background(chromaWash)
            } else {
                Color(nsColor: .windowBackgroundColor)
            }
        }
        .frame(minWidth: 760, minHeight: 500)
        // The hosting view insets content below the hidden title bar; the surface
        // has to reach the traffic lights, so the whole shell owns that band.
        .ignoresSafeArea()
        .sheet(isPresented: $showAudit) { auditSheet }
        .onAppear {
            let initial = model.selectedProvider == "devin-cli" ? "devin" : model.selectedProvider
            if model.providerDefinitions.contains(where: { $0.id == initial }) { tab = .provider(initial) }
        }
        .onChange(of: tab) { _, new in if case .provider(let id) = new { model.selectedProvider = id; model.secretDraft = "" }; if new != .settings { search = ""; focusedRoute = nil } }
        .onChange(of: windowStyle) { _, _ in (NSApp.delegate as? AppDelegate)?.applyWindowStyle() }
        .accentColor(HubTheme.Accent.brand)
    }

    @Environment(\.colorScheme) private var colorScheme
    private var chromaWash: some View {
        let strength = colorScheme == .dark ? 1.0 : 0.45
        return ZStack {
            RadialGradient(colors: [Chroma.one.opacity(0.22 * strength), .clear], center: UnitPoint(x: 0.15, y: 0.05), startRadius: 0, endRadius: 520)
            RadialGradient(colors: [Chroma.two.opacity(0.18 * strength), .clear], center: UnitPoint(x: 0.9, y: 0.15), startRadius: 0, endRadius: 460)
            RadialGradient(colors: [Chroma.three.opacity(0.12 * strength), .clear], center: UnitPoint(x: 0.55, y: 1.0), startRadius: 0, endRadius: 420)
        }.allowsHitTesting(false)
    }

    // MARK: title bar

    private var titleBar: some View {
        HubTitleRow {
            HubGatewayControl(model: model, showsAddress: true)
            HubLaunchCluster(model: model).padding(.leading, 10)
            if model.changed {
                Button { Task { await model.saveFromUI() } } label: { Text("Save").foregroundStyle(HubTheme.Control.ink) }
                    .buttonStyle(.borderedProminent).controlSize(.mini).tint(HubTheme.Accent.brand)
                    .disabled(model.busy || model.settingsSaveBlocker != nil).help(model.settingsSaveBlocker ?? "Save unsaved changes")
                    .padding(.leading, 6)
            }
            if auditAllowed {
                Button { showAudit = true } label: { Image(systemName: "list.bullet.rectangle") }.buttonStyle(.borderless).help("Audit")
            }
            Button {
                if tab == .settings { tab = tabBeforeSettings } else { tabBeforeSettings = tab; tab = .settings }
            } label: {
                Image(systemName: "gearshape.fill").font(.system(size: 12)).foregroundStyle(tab == .settings ? Color.primary : Color.secondary)
                    .frame(width: 22, height: 22).background(Circle().fill(tab == .settings ? Semantic.selection : Color.clear))
                    .contentShape(Circle())
            }.buttonStyle(.plain).help(tab == .settings ? "Back" : "Settings").padding(.leading, 4)
            if model.busy { ProgressView().controlSize(.mini) }
        }
    }

    // MARK: rail

    private var railView: some View {
        VStack(alignment: railOpen ? .leading : .center, spacing: 3) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: railOpen ? .leading : .center, spacing: 3) {
                    if railOpen { railGroup("Providers") }
                    ForEach(apiProviders) { railTab($0) }
                    railSeparator("Subscriptions")
                    ForEach(cliProviders) { railTab($0) }
                }
            }
            railSeparator("Apps")
            appTab(.claude, "Claude Desktop", Chroma.claude, logo: "claude", live: model.claudeRunning && model.profileActive, count: model.claudeCatalogue.count)
            appTab(.codex, "Codex / ChatGPT", Chroma.codex, logo: "codex", live: model.codexRunning && model.codexProfileActive, count: model.codexCuratedRoutes.count)
            appTab(.vibe, "Vibe Desktop", Chroma.vibe, logo: "mistral", live: model.vibeRunning && model.vibeProfileActive, count: model.vibeRoutes.count)
            appTab(.antigravity, "Antigravity", Chroma.antigravity, logo: "antigravity", live: model.antigravityRunning && model.antigravityProfileActive, count: model.antigravityRoutes.count)
            Button { withAnimation(.easeOut(duration: 0.2)) { railOpen.toggle() } } label: {
                Image(systemName: railOpen ? "chevron.left" : "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                    .frame(width: 24, height: 20)
            }.buttonStyle(.plain).padding(.top, 4)
        }
        .padding(.horizontal, railOpen ? 8 : 0).padding(.top, 4).padding(.bottom, 8)
        .animation(.easeOut(duration: 0.2), value: railOpen)
    }

    private func railGroup(_ title: String) -> some View {
        Text(title.uppercased()).font(.system(size: 9, weight: .semibold)).tracking(1).foregroundStyle(.tertiary).padding(.leading, 8).padding(.vertical, 3)
    }

    @ViewBuilder private func railSeparator(_ group: String) -> some View {
        if railOpen { railGroup(group).padding(.top, 6) }
        else { Rectangle().fill(Semantic.hairline).frame(width: 16, height: 1).padding(.vertical, 5) }
    }

    private func railTab(_ provider: ProviderDefinition) -> some View {
        let state = model.shellProviderState(provider.id)
        let active = tab == .provider(provider.id)
        return Button { tab = .provider(provider.id) } label: {
            HStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    ProviderMark(presentation: provider.presentation, size: 24).opacity(state.on ? 1 : 0.62)
                    Circle().fill(state.color).frame(width: 6, height: 6).overlay(Circle().stroke(Semantic.surface, lineWidth: 1)).offset(x: 1, y: 1)
                }.frame(width: 24, height: 24)
                if railOpen {
                    Text(provider.presentation.displayProvider).font(.system(size: 11.5, weight: .medium)).lineLimit(1).foregroundStyle(active ? .primary : .secondary)
                    Spacer(minLength: 0)
                    let count = model.providerModels(provider.id).count
                    if count > 0 { Text("\(count)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary) }
                }
            }
            .padding(.horizontal, railOpen ? 6 : 0).frame(width: railOpen ? nil : 28, height: 28)
            .background { if active { railPill(provider.presentation.color) } }
        }.buttonStyle(.plain).help(provider.name)
    }

    private func appTab(_ which: ShellTab, _ title: String, _ accent: Color, logo: String, live: Bool, count: Int) -> some View {
        let active = tab == which
        let presentation = model.providerDefinitions.first { $0.id == logo }?.presentation
        return Button { tab = which } label: {
            HStack(spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let presentation { ProviderMark(presentation: presentation, size: 20) }
                        else { Text(logo == "claude" ? "C" : "⌘").font(.system(size: 12, weight: .bold)).foregroundStyle(accent) }
                    }.frame(width: 30, height: 30)
                    if live { Circle().fill(Chroma.ok).frame(width: 7, height: 7).overlay(Circle().stroke(Semantic.surface, lineWidth: 1)).offset(x: 2, y: -2) }
                }
                if railOpen {
                    Text(title).font(.system(size: 11.5, weight: .medium)).lineLimit(1).foregroundStyle(active ? .primary : .secondary)
                    Spacer(minLength: 0)
                    Text("\(count)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, railOpen ? 4 : 0).frame(width: railOpen ? nil : 30, height: 30)
            .background(RoundedRectangle(cornerRadius: 8).fill(accent.opacity(active ? 0.22 : 0.10)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(accent.opacity(active ? 0.55 : 0.25), lineWidth: 1))
        }.buttonStyle(.plain).help(title)
    }

    private func railPill(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 8).fill(color.opacity(0.17))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(color.opacity(0.3), lineWidth: 1))
            .matchedGeometryEffect(id: "rail-pill", in: rail)
    }

    // MARK: main pane

    @ViewBuilder private var mainPane: some View {
        VStack(spacing: 0) {
            ScrollView {
                Group {
                    switch tab {
                    case .provider(let raw):
                        // devin-cli routes live inside the Devin tab.
                        let id = raw == "devin-cli" ? "devin" : raw
                        if let provider = model.providerDefinitions.first(where: { $0.id == id }) {
                            if id == "devin" { DevinProviderPane(model: model, focused: $focusedRoute, search: $search) }
                            else if subscriptionProviders.contains(id) { SubscriptionPane(model: model, provider: provider, focused: $focusedRoute, search: $search) }
                            else { ProviderShellPane(model: model, provider: provider, focused: $focusedRoute, search: $search) }
                        } else { Text("Choose a provider").foregroundStyle(.secondary).padding() }
                    case .claude: ClaudeShellPane(model: model, jump: jump)
                    case .codex: CodexShellPane(model: model, jump: jump)
                    case .vibe: VibeShellPane(model: model, jump: jump)
                    case .antigravity: AntigravityShellPane(model: model, jump: jump)
                    case .settings: EmptyView()
                    }
                }.padding(.horizontal, 10).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        // The notice floats over the top of the pane instead of taking a band
        // off the bottom; it leaves on its own after ten seconds.
        .overlay(alignment: .top) {
            if !model.notice.isEmpty { HubNoticeBanner(model: model).transition(.move(edge: .top).combined(with: .opacity)) }
        }
        .animation(.spring(duration: 0.3, bounce: 0.1), value: model.notice.isEmpty)
    }

    private func jump(_ route: String) {
        var provider = String(route.split(separator: "/", maxSplits: 1).first ?? "")
        if provider == "devin-cli" { provider = "devin" }
        tab = .provider(provider); DispatchQueue.main.async { focusedRoute = route }
    }

    // MARK: side pane

    @ViewBuilder private var sidePane: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch tab {
            case .provider(let raw):
                // devin-cli has no rail entry of its own; its routes focus
                // under the provider that actually serves them.
                if let provider = model.providerDefinitions.first(where: { $0.id == sideProviderID(tabID: raw) }) {
                    ProviderSide(model: model, provider: provider, focused: $focusedRoute)
                }
            case .claude: AppSide(model: model, surface: .claude)
            case .codex: AppSide(model: model, surface: .codex)
            case .vibe: AppSide(model: model, surface: .vibe)
            case .antigravity: AppSide(model: model, surface: .antigravity)
            case .settings: EmptyView()
            }
        }.padding(.horizontal, 10).padding(.vertical, 6).frame(maxHeight: .infinity, alignment: .top)
    }

    /// The provider the side pane should describe for a provider tab: the
    /// tab's own provider, except that a focused devin-cli route under the
    /// Devin tab resolves to devin-cli so its rows get their own details.
    private func sideProviderID(tabID raw: String) -> String {
        let id = raw == "devin-cli" ? "devin" : raw
        guard id == "devin", let route = focusedRoute,
              let entryProvider = model.modelEntry(route)?.provider_id,
              model.providerDefinitions.contains(where: { $0.id == entryProvider })
        else { return id }
        return entryProvider
    }

    // MARK: audit

    private var auditSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Audit").font(.system(size: 15, weight: .semibold)); Text("this gateway run").foregroundStyle(.secondary); Spacer(); Button("Close") { showAudit = false } }
            HStack(spacing: 8) {
                auditTile("\(model.completed)", "completed"); auditTile("\(model.activeRequests)", "in flight"); auditTile("\(model.failures)", "failed"); auditTile((model.inputTokens + model.outputTokens).formatted(), "tokens")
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

    private func auditTile(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) { Text(value).font(.system(size: 16, weight: .semibold, design: .rounded)); Text(label).font(.system(size: 10)).foregroundStyle(.secondary) }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading).hubCard(cornerRadius: 8)
    }
}

// MARK: - Shared bits

private struct PaneHeader: View {
    var presentation: ProviderPresentation?
    var title: String
    var subtitle: String
    var accent: Color
    var state: (text: String, color: Color)?
    var body: some View {
        HStack(spacing: 8) {
            if let presentation { ProviderMark(presentation: presentation, size: 22) }
            Text(title).font(.system(size: 13.5, weight: .bold)).foregroundStyle(accent)
            Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if let state { Pill(text: state.text, color: state.color) }
        }.padding(.vertical, 4)
    }
}

private struct Pill: View {
    var text: String; var color: Color
    var body: some View {
        Text(text).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2).background(color.opacity(0.18), in: Capsule())
    }
}

private struct SectionLabel: View {
    var text: String; var trailing: String = ""
    var body: some View {
        HStack { Text(text.uppercased()).tracking(0.6); Spacer(); Text(trailing) }
            .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.tertiary).padding(.top, 8).padding(.bottom, 4)
    }
}

private struct ModeCard: View {
    var title: String; var code: String; var selected: Bool; var accent: Color; var action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                HStack { Text(title).font(.system(size: 11.5, weight: .semibold)); Spacer(); if selected { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(accent) } }
                Text(code).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.tertiary)
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9).fill(selected ? accent.opacity(0.10) : .clear))
            .hubCard(cornerRadius: 9, accent: accent)
        }.buttonStyle(.plain)
    }
}

private struct OptionRow: View {
    var title: String; @Binding var isOn: Bool; var disabled = false; var accent: Color = Chroma.one
    var body: some View {
        Toggle(isOn: $isOn) { Text(title).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
            .toggleStyle(.switch).controlSize(.mini).tint(accent).disabled(disabled)
    }
}

/// One model row: name, tier tag, CL/CX/ML chips, fast bolt, check.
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
                Text(model.modelLabel(entry.id)).font(.system(size: 12.5, weight: listed ? .medium : .regular)).foregroundStyle(listed ? .primary : .secondary).lineLimit(1)
                Spacer(minLength: 4)
                if let claude {
                    Text((claudeTiers.first { $0.id == claude.tier }?.label ?? claude.tier) + (model.isClaudeTierDefault(claude) ? " ★" : ""))
                        .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Chroma.tiers[claude.tier] ?? .secondary)
                }
                chip("CL", claude != nil, Chroma.claude) { toggleClaude() }
                chip("CX", inCodex, Chroma.codex) { model.codexMaterialise(); model.codexSetListed(entry.id, !inCodex) }
                chip("ML", inVibe, Chroma.vibe) { model.vibeMaterialise(); model.vibeSetListed(entry.id, !inVibe) }
                chip("AG", inAntigravity, Chroma.antigravity) { model.antigravityMaterialise(); model.antigravitySetListed(entry.id, !inAntigravity) }
                // One bolt for Fast, two when Ultrafast is offered too.
                ChatSpeedGlyph(speed: entry.speed_options?.last?.id ?? "fast")
                    .foregroundStyle(accent.opacity(entry.fast_mode == true || entry.speed_options?.isEmpty == false ? 0.85 : 0))
                    .frame(width: 16)
                    .help(entry.speed_options.map { $0.map { $0.label + ": " + $0.detail }.joined(separator: "\n") } ?? (entry.fast_mode == true ? "Fast" : ""))
                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(accent.opacity(listed ? 1 : 0)).frame(width: 12)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(focused ? accent.opacity(0.18) : .clear))
        }.buttonStyle(.plain)
    }
    private func toggleClaude() {
        if model.claudeEntry(entry.id) != nil { model.removeClaudeRoute(entry.id) }
        else { if model.settings.claude_catalogue == nil { model.settings.claude_catalogue = model.claudeCatalogue }; model.addClaudeRoute(entry.id) }
    }
    private func chip(_ text: String, _ on: Bool, _ color: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.system(size: 8.5, weight: .bold)).tracking(0.4)
                .foregroundStyle(on ? color : Color.secondary.opacity(0.7))
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(on ? color.opacity(0.22) : Semantic.selection))
        }.buttonStyle(.plain)
    }
}

// MARK: - Provider pane

private struct ProviderShellPane: View {
    @ObservedObject var model: BridgeModel
    var provider: ProviderDefinition
    @Binding var focused: String?
    @Binding var search: String
    var connection: ProviderConnection? { model.settings.providers[provider.id] }
    var models: [ModelEntry] {
        let all = model.providerModels(provider.id)
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? all : all.filter { (model.modelLabel($0.id) + " " + $0.id).localizedCaseInsensitiveContains(query) }
    }
    var listedCount: Int { model.providerModels(provider.id).filter { model.claudeEntry($0.id) != nil || (model.settings.codex_catalogue?.contains($0.id) ?? false) || model.vibeListed($0.id) || model.antigravityListed($0.id) }.count }

    var body: some View {
        let state = model.shellProviderState(provider.id)
        VStack(alignment: .leading, spacing: 4) {
            PaneHeader(presentation: provider.presentation, title: provider.presentation.displayProvider, subtitle: credentialSubtitle, accent: provider.presentation.color, state: (state.text, state.color))
            SectionLabel(text: provider.id == "ollama" ? "Daemon" : "Credential")
            credentialBlock
            if let issue = model.providerRefreshIssues[provider.id] {
                Text(issue).font(.system(size: 10.5)).foregroundStyle(Chroma.warn).fixedSize(horizontal: false, vertical: true)
            }
            SectionLabel(text: "Models", trailing: model.providerModels(provider.id).isEmpty ? "" : "\(listedCount) / \(model.providerModels(provider.id).count) listed")
            if model.providerModels(provider.id).count > 6 {
                TextField("Find a model", text: $search).textFieldStyle(.roundedBorder).controlSize(.small)
            }
            if model.providerModels(provider.id).isEmpty {
                Text(state.on ? "No models reported yet. Refresh to retry." : "Save a key to list models.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 18)
            } else {
                LazyVStack(spacing: 1) {
                    ForEach(models) { entry in
                        ModelRow(model: model, entry: entry, accent: provider.presentation.color, focused: focused == entry.id) { focused = entry.id }
                    }
                }
            }
        }
    }

    private var credentialSubtitle: String {
        switch connection?.credential_mode {
        case "vibe": return "Vibe login"
        case "cli": return "Installed CLI login"
        case "environment": return "Environment variable"
        default: return provider.id == "ollama" ? "Local daemon" : "API key"
        }
    }

    @ViewBuilder private var credentialBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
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

/// The Devin tab hosts two credential lanes under one provider mark: the
/// agent-session API key (provider `devin`) and the installed Devin CLI
/// login (provider `devin-cli`). The CLI lane renders embedded, without its
/// own pane header, below a divider.
private struct DevinProviderPane: View {
    @ObservedObject var model: BridgeModel
    @Binding var focused: String?
    @Binding var search: String
    var body: some View {
        if let devin = model.providerDefinitions.first(where: { $0.id == "devin" }) {
            SubscriptionPane(model: model, provider: devin, focused: $focused, search: $search)
        }
        if let cli = model.providerDefinitions.first(where: { $0.id == "devin-cli" }) {
            SectionLabel(text: "Devin CLI")
            SubscriptionPane(model: model, provider: cli, focused: $focused, search: $search, embedded: true)
        }
    }
}

/// Claude Code, Codex CLI, Antigravity, Devin: accounts and the routes the CLI advertises.
private struct SubscriptionPane: View {
    @ObservedObject var model: BridgeModel
    var provider: ProviderDefinition
    @Binding var focused: String?
    @Binding var search: String
    /// Embedded inside another provider's tab (Devin CLI under Devin): no
    /// pane header, since the parent tab already names the surface.
    var embedded = false
    var body: some View {
        let state = model.shellProviderState(provider.id)
        VStack(alignment: .leading, spacing: 4) {
            if !embedded {
                PaneHeader(presentation: provider.presentation, title: provider.presentation.displayProvider, subtitle: provider.id == "devin" ? "Agent sessions" : "Subscription · CLI route", accent: provider.presentation.color, state: (state.text, state.color))
            }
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
            SectionLabel(text: "Routes", trailing: "\(model.providerModels(provider.id).count)")
            if model.providerModels(provider.id).isEmpty {
                Text(state.on ? "No routes reported. Refresh to retry." : "Sign in to list routes.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 14)
            } else {
                LazyVStack(spacing: 1) {
                    ForEach(model.providerModels(provider.id)) { entry in
                        ModelRow(model: model, entry: entry, accent: provider.presentation.color, focused: focused == entry.id) { focused = entry.id }
                    }
                }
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
        let title = mode == "cli" || mode == "vibe" ? "Also list this provider’s API key models in Chat"
            : provider.id == "mistral" ? "Also list this provider’s Vibe accounts in Chat"
            : "Also list this provider’s installed CLI models in Chat"
        VStack(alignment: .leading, spacing: 2) {
            OptionRow(title: title,
                      isOn: Binding(get: { model.settings.providers[provider.id]?.chat_both_sources != false },
                                    set: { model.settings.providers[provider.id]?.chat_both_sources = $0 ? nil : false }),
                      accent: provider.presentation.color)
            Text("Chat shows both sources side by side, each row labelled with its source; Claude Desktop and Codex keep the source chosen above. On by default; a source that is not set up lists nothing.")
                .font(.system(size: 10.5)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }.padding(.top, 2)
    }
}

// MARK: - Provider side column

private struct ProviderSide: View {
    @ObservedObject var model: BridgeModel
    var provider: ProviderDefinition
    @Binding var focused: String?
    var body: some View {
        let state = model.shellProviderState(provider.id)
        let models = model.providerModels(provider.id)
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: "Status")
            Text(models.isEmpty ? "—" : "\(models.count) models").font(.system(size: 18, weight: .semibold))
            Text(models.isEmpty ? state.text : "\(models.filter { model.claudeEntry($0.id) != nil || (model.settings.codex_catalogue?.contains($0.id) ?? false) }.count) listed").font(.system(size: 10.5)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Button("Refresh") { Task { await model.discover() } }.disabled(model.busy || model.catalogueRefreshing || !state.on)
                Button("Account ↗") { if let url = URL(string: provider.setup_url) { NSWorkspace.shared.open(url) } }
                Button("Reconnect") { Task { await model.reconnect() } }.disabled(model.busy)
            }.controlSize(.small)
            if let route = focused, let entry = model.modelEntry(route), entry.provider_id == provider.id {
                Divider().padding(.vertical, 2)
                selected(entry)
            } else {
                Spacer()
                Text(models.isEmpty ? "" : "Pick a model to set its Claude tier, which apps list it, and its subagent priority.").font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder private func selected(_ entry: ModelEntry) -> some View {
        let claude = model.claudeEntry(entry.id)
        let inCodex = model.settings.codex_catalogue?.contains(entry.id) ?? false
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: "Selected")
            Text(model.modelLabel(entry.id)).font(.system(size: 12, weight: .semibold)).lineLimit(2)
            Text(entry.id).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            Text(model.contextLabel(entry) + " context" + speedSummary(entry)).font(.system(size: 10.5)).foregroundStyle(.secondary)
            SectionLabel(text: "Claude tier")
            tierPills(entry, claude)
            VStack(spacing: 6) {
                OptionRow(title: "Tier default", isOn: Binding(get: { claude.map(model.isClaudeTierDefault) ?? false }, set: { if $0 { model.makeClaudeTierDefault(entry.id) } }), disabled: claude == nil, accent: provider.presentation.color)
                OptionRow(title: "Claude", isOn: Binding(get: { claude != nil }, set: { on in
                    if on { if model.settings.claude_catalogue == nil { model.settings.claude_catalogue = model.claudeCatalogue }; model.addClaudeRoute(entry.id) } else { model.removeClaudeRoute(entry.id) } }), accent: Chroma.claude)
                OptionRow(title: "Codex", isOn: Binding(get: { inCodex }, set: { model.codexMaterialise(); model.codexSetListed(entry.id, $0) }), accent: Chroma.codex)
                OptionRow(title: "Vibe", isOn: Binding(get: { model.vibeListed(entry.id) }, set: { model.vibeMaterialise(); model.vibeSetListed(entry.id, $0) }), accent: Chroma.vibe)
                OptionRow(title: "Antigravity", isOn: Binding(get: { model.antigravityListed(entry.id) }, set: { model.antigravityMaterialise(); model.antigravitySetListed(entry.id, $0) }), accent: Chroma.antigravity)
                HStack { Text("Subagent priority").foregroundStyle(.secondary); Spacer()
                    Stepper("", value: Binding(get: { model.settings.codex_subagent_rank?[entry.id] ?? 0 }, set: { model.codexSetRank(entry.id, $0 == 0 ? nil : $0) }), in: 0...5).labelsHidden().controlSize(.mini)
                    Text(model.settings.codex_subagent_rank?[entry.id].map(String.init) ?? "auto").font(.system(size: 10.5, design: .monospaced)).frame(width: 30, alignment: .trailing) }
            }.padding(.top, 4)
        }
    }

    private func tierPills(_ entry: ModelEntry, _ claude: ClaudeCatalogueEntry?) -> some View {
        TierStrip(current: claude?.tier) { tier in
            guard let tier else { model.removeClaudeRoute(entry.id); return }
            if model.settings.claude_catalogue == nil { model.settings.claude_catalogue = model.claudeCatalogue }
            if model.claudeEntry(entry.id) == nil { model.addClaudeRoute(entry.id, tier: tier) } else { model.claudeTier(for: entry.id).wrappedValue = tier }
        }
    }
}

/// One-line segmented picker for a route's Claude tier. The five names sit as
/// plain labels in a single raised track and the active one is filled with its
/// tier colour (the same tint the route list uses), so nothing is chipped and
/// nothing wraps or truncates at the side column's width.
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

// MARK: - App panes

private struct ClaudeShellPane: View {
    @ObservedObject var model: BridgeModel
    var jump: (String) -> Void
    var body: some View {
        let presentation = model.providerDefinitions.first { $0.id == "claude" }?.presentation
        VStack(alignment: .leading, spacing: 4) {
            PaneHeader(presentation: presentation, title: "Claude Desktop", subtitle: model.claudeInstalled ? "profile “Provider Hub”" : "not installed", accent: Chroma.claude,
                       state: (model.profileActive && model.claudeRunning ? "Running" : "Closed", model.profileActive && model.claudeRunning ? Chroma.ok : Color.secondary))
            SectionLabel(text: "Catalogue", trailing: "\(model.claudeCatalogue.count) listed")
            HStack(spacing: 6) {
                ModeCard(title: "Everything", code: "curated(auto)", selected: model.claudeMode == "all", accent: Chroma.claude) { model.setClaudeMode("all") }
                ModeCard(title: "Curate", code: "curated", selected: model.claudeMode == "curate", accent: Chroma.claude) { model.setClaudeMode("curate") }
                ModeCard(title: "Five slots", code: "mappings", selected: model.claudeMode == "slots", accent: Chroma.claude) { model.setClaudeMode("slots") }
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
                        } else {
                            Text("none · nearest tier stands in").foregroundStyle(.tertiary); Spacer()
                        }
                    }.padding(.horizontal, 8).padding(.vertical, 4).hubCard(cornerRadius: 6, accent: Chroma.claude)
                }
            }
        }
    }
}

private struct CodexShellPane: View {
    @ObservedObject var model: BridgeModel
    var jump: (String) -> Void
    var body: some View {
        let presentation = model.providerDefinitions.first { $0.id == "codex" }?.presentation
        let running = model.codexRunning && model.codexProfileActive
        VStack(alignment: .leading, spacing: 4) {
            PaneHeader(presentation: presentation, title: "Codex / ChatGPT", subtitle: model.codexAppPath == nil ? "not installed" : "desktop app", accent: Chroma.codex,
                       state: (running ? "Running" : "Closed", running ? Chroma.ok : Color.secondary))
            SectionLabel(text: "Catalogue", trailing: "\(model.codexCuratedRoutes.count) listed")
            HStack(spacing: 6) {
                ModeCard(title: "All compatible", code: "all_compatible", selected: model.codexMode == "all", accent: Chroma.codex) { model.setCodexMode("all") }
                ModeCard(title: "Custom", code: "custom", selected: model.codexMode == "custom", accent: Chroma.codex) { model.setCodexMode("custom") }
            }
            SectionLabel(text: "Default model")
            Picker("", selection: Binding(get: { model.settings.codex_model ?? "" }, set: { model.codexMaterialise(); model.settings.codex_model = $0.isEmpty ? nil : $0 })) {
                Text("Choose a model…").tag("")
                ForEach(model.codexCuratedRoutes, id: \.self) { route in Text(model.modelLabel(route)).tag(route) }
            }.labelsHidden().controlSize(.small).frame(maxWidth: 260, alignment: .leading)
            SectionLabel(text: "Subagent priority")
            ForEach(1...5, id: \.self) { rank in
                let holders = (model.settings.codex_subagent_rank ?? [:]).filter { $0.value == rank }.map(\.key).sorted()
                HStack(spacing: 8) {
                    Text("\(rank)").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(.tertiary).frame(width: 14)
                    Picker("", selection: Binding(get: { holders.first ?? "" }, set: { route in
                        model.codexMaterialise()
                        var ranks = (model.settings.codex_subagent_rank ?? [:]).filter { $0.value != rank }
                        if !route.isEmpty { ranks[route] = rank }
                        model.settings.codex_subagent_rank = ranks.isEmpty ? nil : ranks })) {
                        Text("Automatic").tag("")
                        ForEach(model.codexCuratedRoutes, id: \.self) { route in Text(model.modelLabel(route)).tag(route) }
                    }.labelsHidden().controlSize(.small)
                    if holders.count > 1 { Text("+\(holders.count - 1)").foregroundStyle(Chroma.warn) }
                }
            }
        }
    }
}

/// The Vibe desktop app: the routes its picker offers and the one it opens
/// on. Vibe reads both from its own configuration file, which the Hub writes
/// when the app is launched from here.
private struct VibeShellPane: View {
    @ObservedObject var model: BridgeModel
    var jump: (String) -> Void
    var body: some View {
        let presentation = model.providerDefinitions.first { $0.id == "mistral" }?.presentation
        let running = model.vibeRunning && model.vibeProfileActive
        VStack(alignment: .leading, spacing: 4) {
            PaneHeader(presentation: presentation, title: "Vibe Desktop", subtitle: model.vibeAppPath == nil ? "not installed" : "desktop app", accent: Chroma.vibe,
                       state: (running ? "Running" : "Closed", running ? Chroma.ok : Color.secondary))
            SectionLabel(text: "Catalogue", trailing: "\(model.vibeRoutes.count) listed")
            HStack(spacing: 6) {
                ModeCard(title: "All compatible", code: "all_compatible", selected: model.vibeMode == "all", accent: Chroma.vibe) { model.setVibeMode("all") }
                ModeCard(title: "Custom", code: "custom", selected: model.vibeMode == "custom", accent: Chroma.vibe) { model.setVibeMode("custom") }
            }
            SectionLabel(text: "Default model")
            Picker("", selection: Binding(get: { model.settings.vibe_model ?? "" }, set: { model.vibeMaterialise(); model.settings.vibe_model = $0.isEmpty ? nil : $0 })) {
                Text("Choose a model…").tag("")
                ForEach(model.vibeRoutes, id: \.self) { route in Text(model.modelLabel(route)).tag(route) }
            }.labelsHidden().controlSize(.small).frame(maxWidth: 260, alignment: .leading)
            SectionLabel(text: "Listed models")
            ForEach(model.vibeRoutes, id: \.self) { route in
                HStack(spacing: 8) {
                    if let presentation = model.modelEntry(route)?.presentation { ProviderMark(presentation: presentation, size: 16) }
                    Text(model.modelLabel(route)).lineLimit(1)
                    Spacer()
                    Button("Change") { jump(route) }.buttonStyle(.borderless).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }.padding(.horizontal, 8).padding(.vertical, 4).hubCard(cornerRadius: 6, accent: Chroma.vibe)
            }
        }
    }
}

/// The Antigravity desktop app: the routes its picker offers and the one it
/// opens on. Antigravity reads both from its own settings file, which the
/// Hub writes when the app is launched from here.
private struct AntigravityShellPane: View {
    @ObservedObject var model: BridgeModel
    var jump: (String) -> Void
    var body: some View {
        let presentation = model.providerDefinitions.first { $0.id == "antigravity" }?.presentation
        let running = model.antigravityRunning && model.antigravityProfileActive
        VStack(alignment: .leading, spacing: 4) {
            PaneHeader(presentation: presentation, title: "Antigravity", subtitle: model.antigravityAppPath == nil ? "not installed" : "desktop app", accent: Chroma.antigravity,
                       state: (running ? "Running" : "Closed", running ? Chroma.ok : Color.secondary))
            SectionLabel(text: "Catalogue", trailing: "\(model.antigravityRoutes.count) listed")
            HStack(spacing: 6) {
                ModeCard(title: "All compatible", code: "all_compatible", selected: model.antigravityMode == "all", accent: Chroma.antigravity) { model.setAntigravityMode("all") }
                ModeCard(title: "Custom", code: "custom", selected: model.antigravityMode == "custom", accent: Chroma.antigravity) { model.setAntigravityMode("custom") }
            }
            SectionLabel(text: "Default model")
            Picker("", selection: Binding(get: { model.settings.antigravity_model ?? "" }, set: { model.antigravityMaterialise(); model.settings.antigravity_model = $0.isEmpty ? nil : $0 })) {
                Text("Choose a model…").tag("")
                ForEach(model.antigravityRoutes, id: \.self) { route in Text(model.modelLabel(route)).tag(route) }
            }.labelsHidden().controlSize(.small).frame(maxWidth: 260, alignment: .leading)
            SectionLabel(text: "Listed models")
            ForEach(model.antigravityRoutes, id: \.self) { route in
                HStack(spacing: 8) {
                    if let presentation = model.modelEntry(route)?.presentation { ProviderMark(presentation: presentation, size: 16) }
                    Text(model.modelLabel(route)).lineLimit(1)
                    Spacer()
                    Button("Change") { jump(route) }.buttonStyle(.borderless).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }.padding(.horizontal, 8).padding(.vertical, 4).hubCard(cornerRadius: 6, accent: Chroma.antigravity)
            }
        }
    }
}

private struct AppSide: View {
    @ObservedObject var model: BridgeModel
    enum Surface { case claude, codex, vibe, antigravity }
    var surface: Surface
    var body: some View {
        let accent = accentColor
        let title = titleText
        let count = modelCount
        let running = isRunning
        let canLaunch = canLaunchNow
        let needsRestore = needsRestoreNow
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: title)
            Text("\(count)").font(.system(size: 18, weight: .semibold))
            Text("in picker").font(.system(size: 10.5)).foregroundStyle(.secondary)
            Button { Task { await launch() } } label: {
                Text(running ? "Show \(title)" : "Launch \(title)").foregroundStyle(HubTheme.Control.ink).frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).tint(accent).controlSize(.regular)
                .disabled(model.busy || !canLaunch)
            if surface != .antigravity {
                Button("Restore") { Task { await restore() } }.controlSize(.small)
                    .disabled(model.busy || !needsRestore)
            }
            if surface == .claude && model.claudeRunning && !model.profileActive {
                Text("Claude is open with another profile. Quit it first.").font(.system(size: 10.5)).foregroundStyle(Chroma.warn)
            }
            if surface == .codex && model.codexRunning && !model.codexProfileActive {
                Text("The app is open. Launching asks before restarting it.").font(.system(size: 10.5)).foregroundStyle(Chroma.warn)
            }
            if surface == .vibe && model.vibeRunning && !model.vibeProfileActive {
                Text("Vibe is open. Quit it, then launch it here.").font(.system(size: 10.5)).foregroundStyle(Chroma.warn)
            }
            if surface == .antigravity && model.antigravityRunning && !model.antigravityProfileActive {
                Text("Antigravity is open. Quit it, then launch it here.").font(.system(size: 10.5)).foregroundStyle(Chroma.warn)
            }
            Spacer()
        }
    }

    private var accentColor: Color {
        switch surface {
        case .claude: return Chroma.claude
        case .codex: return Chroma.codex
        case .vibe: return Chroma.vibe
        case .antigravity: return Chroma.antigravity
        }
    }

    private var titleText: String {
        switch surface {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .vibe: return "Vibe"
        case .antigravity: return "Antigravity"
        }
    }

    private var modelCount: Int {
        switch surface {
        case .claude: return model.claudeCatalogue.count
        case .codex: return model.codexCuratedRoutes.count
        case .vibe: return model.vibeRoutes.count
        case .antigravity: return model.antigravityRoutes.count
        }
    }

    private var isRunning: Bool {
        switch surface {
        case .claude: return model.claudeRunning && model.profileActive
        case .codex: return model.codexRunning && model.codexProfileActive
        case .vibe: return model.vibeRunning && model.vibeProfileActive
        case .antigravity: return model.antigravityRunning && model.antigravityProfileActive
        }
    }

    private var canLaunchNow: Bool {
        switch surface {
        case .claude: return model.claudeInstalled
        case .codex: return model.codexAppPath != nil && model.settings.codex_model != nil
        case .vibe: return model.vibeAppPath != nil && model.settings.vibe_model != nil
        case .antigravity: return model.antigravityAppPath != nil && model.settings.antigravity_model != nil
        }
    }

    private var needsRestoreNow: Bool {
        switch surface {
        case .claude: return !model.recoveryNeeded || model.claudeRunning
        case .codex: return !model.codexRecoveryNeeded || model.codexRunning
        case .vibe: return !model.vibeRecoveryNeeded || model.vibeRunning
        case .antigravity: return !model.antigravityRecoveryNeeded || model.antigravityRunning
        }
    }

    private func launch() async {
        switch surface {
        case .claude: await model.launchClaude()
        case .codex: await model.launchCodex()
        case .vibe: await model.launchVibe()
        case .antigravity: await model.launchAntigravity()
        }
    }

    private func restore() async {
        switch surface {
        case .claude: await model.restore()
        case .codex: await model.restoreCodex()
        case .vibe: await model.restoreVibe()
        case .antigravity: await model.restoreAntigravity()
        }
    }
}

/// Sun / moon / screen: Light, Dark or System (the default). Writes the same
/// preference as the status menu's Appearance submenu and applies it at once.
private struct AppearanceToggle: View {
    @AppStorage(HubTheme.Appearance.defaultsKey) private var stored = HubTheme.Appearance.Mode.system.rawValue
    private var mode: Binding<HubTheme.Appearance.Mode> {
        Binding(get: { HubTheme.Appearance.Mode(rawValue: stored) ?? .system },
                set: { stored = $0.rawValue; HubTheme.Appearance.apply() })
    }
    var body: some View {
        Picker("", selection: mode) {
            Image(systemName: "sun.max").tag(HubTheme.Appearance.Mode.light).help("Light")
            Image(systemName: "moon").tag(HubTheme.Appearance.Mode.dark).help("Dark")
            Image(systemName: "display").tag(HubTheme.Appearance.Mode.system).help("System")
        }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
    }
}

/// The same compact segmented control as appearance, with a persisted surface.
private struct WindowStyleToggle: View {
    @AppStorage(HubTheme.WindowStyle.defaultsKey) private var mode = HubTheme.WindowStyle.Mode.glass
    var body: some View {
        Picker("Window style", selection: $mode) {
            ForEach(HubTheme.WindowStyle.Mode.allCases, id: \.self) { style in
                Image(systemName: style.icon).tag(style).help(style.title).accessibilityLabel(style.title)
            }
        }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
    }
}

// MARK: - Settings sections (Desktop Apps & Gateway)

/// Desktop app preferences shared by the unified Settings workspace.
struct HubDesktopAppsSettingsView: View {
    @ObservedObject var model: BridgeModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                PaneHeader(presentation: model.providerDefinitions.first { $0.id == "claude" }?.presentation, title: "Claude Desktop", subtitle: "profile preferences", accent: Chroma.claude, state: nil)
                SectionLabel(text: "Claude Code")
                option("Teach Claude Code the catalogue ids", "A modelPicker row per catalogue model with behavesAs on its tier, written while the profile is active.", $model.settings.claude_code_settings, Chroma.claude)
                option("Enable Ultracode workflows", "Adds enableWorkflows while the profile is active; Fable, Opus and Sonnet tiers only.", $model.settings.claude_workflows, Chroma.claude)
                SectionLabel(text: "Permissions")
                option("Auto mode", "Claude chooses its approval reviewer internally.", $model.settings.auto_mode, Chroma.claude)
                SectionLabel(text: "Features")
                option("Dictation", nil, $model.settings.claude_features.dictation, Chroma.claude)
                option("Built-in browser", nil, $model.settings.claude_features.builtin_browser, Chroma.claude)
                option("Claude in Chrome", nil, $model.settings.claude_features.claude_in_chrome, Chroma.claude)
                option("Scheduled tasks", nil, $model.settings.claude_features.scheduled_tasks, Chroma.claude)
                option("Cowork tab", "Features apply at the next Claude launch.", $model.settings.claude_features.cowork_tab, Chroma.claude)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.panel)

            VStack(alignment: .leading, spacing: 6) {
                PaneHeader(presentation: model.providerDefinitions.first { $0.id == "codex" }?.presentation, title: "Codex / ChatGPT", subtitle: "app preferences", accent: Chroma.codex, state: nil)
                CodexDiskRootProjectsWarning(model: model)
                SectionLabel(text: "Native ChatGPT capabilities")
                option("Use native ChatGPT capabilities", "Keeps ChatGPT sign-in and enables native Voice and image controls. Availability and OpenAI account limits still apply. Save, then launch.", $model.settings.codex_chatgpt_account, Chroma.codex)
                CodexNativeCapabilitiesStatus(model: model)
                SectionLabel(text: "Appearance")
                option("Provider accent colours", "Launches through the DevTools-pipe helper that tints the power slider per model. Unsupported by OpenAI.", $model.settings.codex_accent_slider, Chroma.codex)
                option("Recent-thread quick composer", "Floating prompt popover for recent local chats; same helper.", $model.settings.codex_quick_composer, Chroma.codex)
                option("Hide the ChatGPT usage banner", model.settings.codex_accent_slider ? "Native mode keeps account and unknown usage notices visible." : "Needs provider accent colours.", $model.settings.codex_hide_usage_banner, Chroma.codex, disabled: !model.settings.codex_accent_slider)
                option("Keep sending when usage runs out", model.settings.codex_accent_slider ? "Provider text can continue; native Voice and images retain OpenAI limits." : "Needs provider accent colours.", $model.settings.codex_unlock_composer, Chroma.codex, disabled: !model.settings.codex_accent_slider)
                SectionLabel(text: "Tools and goals")
                option("Patch-based file editing", "Supported edits appear in Review and Undo.", $model.settings.codex_apply_patch_all, Chroma.codex)
                option("Allow goal token budgets", "Off removes token_budget from create_goal and update_goal.", $model.settings.codex_goal_budget, Chroma.codex)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.panel)

            VStack(alignment: .leading, spacing: 6) {
                PaneHeader(presentation: model.providerDefinitions.first { $0.id == "mistral" }?.presentation, title: "Vibe Desktop", subtitle: "app preferences", accent: Chroma.vibe, state: nil)
                SectionLabel(text: "Appearance")
                option("Provider accent colours and logos", "Launches Vibe through the DevTools-pipe helper that paints provider logos in its model picker and accents its tool steps. Unsupported by Mistral.", $model.settings.vibe_accent, Chroma.vibe)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.panel)

            VStack(alignment: .leading, spacing: 6) {
                PaneHeader(presentation: model.providerDefinitions.first { $0.id == "antigravity" }?.presentation, title: "Antigravity", subtitle: "app preferences", accent: Chroma.antigravity, state: nil)
                SectionLabel(text: "Appearance")
                option("Provider accent colours and logos", "Shows provider logos and colours in the model picker, composer and tool groups.", $model.settings.antigravity_accent, Chroma.antigravity)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.panel)
        }
    }
    private func option(_ title: String, _ detail: String?, _ binding: Binding<Bool>, _ accent: Color, disabled: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            OptionRow(title: title, isOn: binding, disabled: disabled, accent: accent)
            if let detail { Text(detail).font(.system(size: 10)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true) }
        }.padding(.vertical, 2)
    }
}

/// Shared gateway preferences inside the unified Settings workspace.
struct HubGatewaySettingsView: View {
    @ObservedObject var model: BridgeModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: "Gateway")
                VStack(alignment: .leading, spacing: 2) {
                    OptionRow(title: "Stop the gateway when both apps close", isOn: $model.settings.auto_stop, disabled: false, accent: Chroma.one)
                    Text("The menu bar app stays available.").font(.system(size: 10)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 2)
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

/// " · Fast, Ultrafast" for a route's speed ladder, or "" at Standard only.
private func speedSummary(_ entry: ModelEntry) -> String {
    if let speeds = entry.speed_options, !speeds.isEmpty { return " · " + speeds.map(\.label).joined(separator: ", ") }
    return entry.fast_mode == true ? " · Fast" : ""
}
