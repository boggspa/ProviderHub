import AppKit
import SwiftUI

// Unified Settings sidebar + main pane workspace for Provider Hub.
// Replaces the legacy Chat popover menu and modal sheets (Plugins, Devices,
// Custom Colours) with an inline sidebar + scrollable detail pane, and adds
// the new Model Usage telemetry page.

private typealias SettingsSemantic = HubTheme.Semantic

enum HubSettingsSection: String, CaseIterable, Identifiable {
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
        case .general: return "Search and notification preferences for Chat"
        case .appearance: return "Theme, window surface, seasonal touches, sky effects, reading font and text size"
        case .colours: return "Pick a hue for each surface; brightness follows Light and Dark"
        case .modelUsage: return "Tokens, quotas and estimated API-equivalent spend"
        case .plugins: return "Built-in Browser Use and optional Computer Use capabilities"
        case .devices: return "Remote access over LAN or Tailscale and paired companions"
        case .desktopApps: return "Claude Desktop, Codex / ChatGPT, Vibe and Antigravity preferences"
        case .gateway: return "Shared local gateway port and automatic shutdown"
        }
    }

    var symbol: String {
        switch self {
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

    struct SidebarGroup: Identifiable {
        let id: String
        let title: String
        let sections: [HubSettingsSection]
    }

    static func sidebarGroups(hasChat: Bool, hasBridge: Bool) -> [SidebarGroup] {
        var groups: [SidebarGroup] = []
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
        if hasBridge {
            groups.append(SidebarGroup(
                id: "hub",
                title: "Desktop & Gateway",
                sections: [.desktopApps, .gateway]
            ))
        }
        return groups
    }

    static func available(hasChat: Bool, hasBridge: Bool) -> [HubSettingsSection] {
        sidebarGroups(hasChat: hasChat, hasBridge: hasBridge).flatMap(\.sections)
    }

    static func defaultSection(hasChat: Bool, hasBridge: Bool) -> HubSettingsSection {
        if hasChat { return .general }
        return .modelUsage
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
            .frame(maxWidth: activeSection.usesWideCanvas ? 1160 : 720, alignment: .topLeading)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private var sectionBody: some View {
        switch activeSection {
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
                HubDesktopAppsSettingsView(model: bridgeModel)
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
