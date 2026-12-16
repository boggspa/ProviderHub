import AppKit
import SwiftUI

// Unified Settings sidebar + main pane workspace for Provider Hub: the
// window's Settings part. Its Hub group leads with Providers (one pane of
// expandable provider cards), then the desktop apps and the gateway; Chat's
// own preferences and Model Usage follow.

private typealias SettingsSemantic = HubTheme.Semantic

enum HubSettingsSection: String, CaseIterable, Identifiable {
    case providers
    case general
    case appearance
    case colours
    case modelUsage
    case plugins
    case devices
    case desktopApps
    case gateway

    var id: String { rawValue }

    var title: String {
        switch self {
        case .providers: return "Providers"
        case .general: return "General"
        case .appearance: return "Appearance"
        case .colours: return "Colours"
        case .modelUsage: return "Model Usage"
        case .plugins: return "Plugins"
        case .devices: return "Devices"
        case .desktopApps: return "Desktop Apps"
        case .gateway: return "Gateway"
        }
    }

    var subtitle: String {
        switch self {
        case .providers: return "Connect a provider, then choose which of its models each app lists"
        case .general: return "Search and notification preferences for Chat"
        case .appearance: return "Theme, window surface, seasonal touches, sky effects, reading font and text size"
        case .colours: return "Pick a hue for each surface; brightness follows Light and Dark"
        case .modelUsage: return "Tokens, quotas and estimated API-equivalent spend"
        case .plugins: return "Built-in Browser Use and optional Computer Use capabilities"
        case .devices: return "Remote access over LAN or Tailscale and paired companions"
        case .desktopApps: return "Each app launches on Provider Hub’s profile with its catalogue; open one to choose what its model picker lists"
        case .gateway: return "Shared local gateway port and automatic shutdown"
        }
    }

    var symbol: String {
        switch self {
        case .providers: return "point.3.connected.trianglepath.dotted"
        case .general: return "slider.horizontal.3"
        case .appearance: return "paintbrush"
        case .colours: return "paintpalette"
        case .modelUsage: return "chart.bar.xaxis"
        case .plugins: return "puzzlepiece.extension"
        case .devices: return "laptopcomputer.and.iphone"
        case .desktopApps: return "macwindow.on.rectangle"
        case .gateway: return "network"
        }
    }

    var usesWideCanvas: Bool { self == .modelUsage }

    /// How wide the section's content may grow: Model Usage's tables widest,
    /// the card lists a little wider than plain preference panels.
    var canvasWidth: CGFloat {
        switch self {
        case .modelUsage: return 1160
        case .providers, .desktopApps: return 860
        default: return 720
        }
    }

    struct SidebarGroup: Identifiable {
        let id: String
        let title: String
        let sections: [HubSettingsSection]
    }

    static func sidebarGroups(hasChat: Bool, hasBridge: Bool) -> [SidebarGroup] {
        var groups: [SidebarGroup] = []
        // The hub's own sections lead: nothing else works until a provider
        // is connected.
        if hasBridge {
            groups.append(SidebarGroup(
                id: "hub",
                title: "Hub",
                sections: [.providers, .desktopApps, .gateway]
            ))
        }
        if hasChat {
            groups.append(SidebarGroup(
                id: "chat",
                title: "Chat",
                sections: [.general, .appearance, .colours, .plugins, .devices]
            ))
        } else {
            groups.append(SidebarGroup(
                id: "hub-appearance",
                title: "General",
                sections: [.appearance]
            ))
        }
        groups.append(SidebarGroup(
            id: "telemetry",
            title: "Telemetry",
            sections: [.modelUsage]
        ))
        return groups
    }

    static func available(hasChat: Bool, hasBridge: Bool) -> [HubSettingsSection] {
        sidebarGroups(hasChat: hasChat, hasBridge: hasBridge).flatMap(\.sections)
    }

    static func defaultSection(hasChat: Bool, hasBridge: Bool) -> HubSettingsSection {
        if hasBridge { return .providers }
        if hasChat { return .general }
        return .modelUsage
    }
}

/// Which provider card is open in Settings › Providers, and which of its
/// models shows its details. One card opens at a time, because a pasted key
/// belongs to the open card's provider. Desktop Apps' "Change" sets both and
/// switches to Providers, which scrolls the card into view.
@MainActor
final class HubProviderFocus: ObservableObject {
    @Published var provider: String?
    @Published var route: String?
    /// Bumped by a jump, so Providers scrolls even to a card already open.
    @Published var reveal = 0
}

private struct HubSettingsScrollKey: EnvironmentKey {
    static let defaultValue: ScrollViewProxy? = nil
}

extension EnvironmentValues {
    /// The Settings pane's scroll position, for a section that brings one of
    /// its rows into view.
    var hubSettingsScroll: ScrollViewProxy? {
        get { self[HubSettingsScrollKey.self] }
        set { self[HubSettingsScrollKey.self] = newValue }
    }
}

struct ChatOpenSettingsAction {
    var open: (HubSettingsSection?) -> Void
    func callAsFunction(_ section: HubSettingsSection? = nil) { open(section) }
}

private struct ChatOpenSettingsKey: EnvironmentKey {
    static let defaultValue: ChatOpenSettingsAction? = nil
}

extension EnvironmentValues {
    var chatOpenSettings: ChatOpenSettingsAction? {
        get { self[ChatOpenSettingsKey.self] }
        set { self[ChatOpenSettingsKey.self] = newValue }
    }
}

struct HubSettingsWorkspace: View {
    var chatModel: ChatModel?
    var bridgeModel: BridgeModel?
    var tabs: HubWindowTabs? = nil
    var backLabel: String = "Back"
    @Binding var section: HubSettingsSection
    var onClose: () -> Void
    /// The open provider card, kept by the window so it is still open when
    /// Settings is left and reopened; a workspace drawn alone keeps its own.
    var focus: HubProviderFocus? = nil
    @StateObject private var ownFocus = HubProviderFocus()
    private var providerFocus: HubProviderFocus { focus ?? ownFocus }

    private var groups: [HubSettingsSection.SidebarGroup] {
        HubSettingsSection.sidebarGroups(hasChat: chatModel != nil, hasBridge: bridgeModel != nil)
    }

    private var availableSections: [HubSettingsSection] {
        groups.flatMap(\.sections)
    }

    private var activeSection: HubSettingsSection {
        availableSections.contains(section)
            ? section
            : HubSettingsSection.defaultSection(hasChat: chatModel != nil, hasBridge: bridgeModel != nil)
    }

    private var hubRootURL: URL {
        if let bridgeModel { return bridgeModel.root }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let name = Bundle.main.object(forInfoDictionaryKey: "BridgeStateName") as? String ?? "Provider Hub"
        return appSupport.appendingPathComponent(name, isDirectory: true)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .hubGlassPane(.sidebar)
                .frame(width: 212)

            Rectangle()
                .fill(SettingsSemantic.hairline)
                .frame(width: HubTheme.Separator.width)

            mainPane
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if !availableSections.contains(section) {
                section = activeSection
            }
            prepareSection(activeSection)
        }
        .onChange(of: section) { _, next in
            prepareSection(next)
        }
    }

    private func prepareSection(_ target: HubSettingsSection) {
        switch target {
        case .plugins: chatModel?.refreshPlugins()
        case .devices: chatModel?.refreshDevices()
        default: break
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let tabs {
                HubModeSwitchBand(tabs: tabs)
            }

            Button(action: onClose) {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SettingsSemantic.secondaryInk)
                    Text(backLabel)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SettingsSemantic.ink)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(ChatHoverFill())
            .keyboardShortcut(.escape, modifiers: [])
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .accessibilityLabel(backLabel)

            Rectangle()
                .fill(SettingsSemantic.hairline)
                .frame(height: HubTheme.Separator.width)
                .padding(.horizontal, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.title.uppercased())
                                .font(.system(size: 10, weight: .semibold))
                                .tracking(0.6)
                                .foregroundStyle(SettingsSemantic.secondaryInk.opacity(0.8))
                                .padding(.horizontal, 10)
                                .padding(.bottom, 3)
                            ForEach(group.sections) { item in
                                sidebarRow(item)
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
            }

            Spacer(minLength: 0)

            if let bridgeModel {
                BridgeSettingsSaveFooter(model: bridgeModel)
            }

            HStack {
                Text("Provider Hub \(hubVersion)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(SettingsSemantic.secondaryInk.opacity(0.7))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func sidebarRow(_ item: HubSettingsSection) -> some View {
        let selected = activeSection == item
        return Button {
            section = item
        } label: {
            HStack(spacing: 9) {
                Image(systemName: item.symbol)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? SettingsSemantic.accentOnSurface : SettingsSemantic.secondaryInk)
                    .frame(width: 16)
                Text(item.title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? SettingsSemantic.ink : SettingsSemantic.ink.opacity(0.85))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                    .fill(selected ? SettingsSemantic.selection : .clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                    .strokeBorder(selected ? SettingsSemantic.composerRim : .clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(ChatHoverFill())
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Main Pane

    private var mainPane: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !activeSection.usesWideCanvas {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(activeSection.title)
                            .font(HubTheme.Typography.paneTitle)
                            .foregroundStyle(SettingsSemantic.ink)
                        Text(activeSection.subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(SettingsSemantic.secondaryInk)
                    }
                }
                sectionBody
            }
            .frame(maxWidth: activeSection.canvasWidth, alignment: .topLeading)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .environment(\.hubSettingsScroll, proxy)
        }
    }

    /// Desktop Apps' "Change" on a model: open its provider's card on it.
    private func revealRoute(_ route: String) {
        var provider = String(route.split(separator: "/", maxSplits: 1).first ?? "")
        // devin-cli's routes live in the Devin card.
        if provider == "devin-cli" { provider = "devin" }
        providerFocus.provider = provider
        providerFocus.route = route
        providerFocus.reveal += 1
        section = .providers
    }

    @ViewBuilder
    private var sectionBody: some View {
        switch activeSection {
        case .providers:
            if let bridgeModel {
                HubProvidersSettingsView(model: bridgeModel, focus: providerFocus, chatModel: chatModel)
            }
        case .general:
            if let chatModel {
                ChatGeneralSettingsView(model: chatModel)
            }
        case .appearance:
            ChatAppearanceSettingsView(chatModel: chatModel)
        case .colours:
            ChatHueSettings(embedded: true)
        case .modelUsage:
            HubModelUsageView(
                hubRoot: hubRootURL,
                providers: bridgeModel?.providerDefinitions ?? [],
                routes: chatModel?.models ?? []
            )
        case .plugins:
            if let chatModel {
                ChatCapabilitiesSettings(model: chatModel, embedded: true)
            }
        case .devices:
            if let chatModel {
                ChatDevicesSettings(model: chatModel, embedded: true)
            }
        case .desktopApps:
            if let bridgeModel {
                HubDesktopAppsSettingsView(model: bridgeModel, jump: revealRoute)
            }
        case .gateway:
            if let bridgeModel {
                HubGatewaySettingsView(model: bridgeModel)
            }
        }
    }
}

private struct BridgeSettingsSaveFooter: View {
    @ObservedObject var model: BridgeModel

    var body: some View {
        if model.changed {
            VStack(alignment: .leading, spacing: 6) {
                Text("Unsaved hub settings")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(SettingsSemantic.secondaryInk)
                Button {
                    Task { await model.saveFromUI() }
                } label: {
                    Text("Save Changes")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(HubTheme.Control.ink)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(HubTheme.Accent.brand)
                .disabled(model.busy || model.settingsSaveBlocker != nil)
                .help(model.settingsSaveBlocker ?? "Save unsaved hub settings")
            }
            .padding(10)
            .hubCard(cornerRadius: HubTheme.Radius.row, accent: HubTheme.Accent.brand)
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
    }
}
