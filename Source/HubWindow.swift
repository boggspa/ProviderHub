import AppKit
import SwiftUI

// Provider Hub's one window. Code (Chat), Tasks (the Teams board over Code's
// chats) and Lanes (what each agent on a chat has in hand, without the
// transcript) are its working parts, chosen by a switch at the top of the
// sidebar they share; Settings, which holds Providers, the desktop apps and
// the gateway beside Chat's own preferences, is the fourth part, opened from
// that sidebar's footer, ⌘, or the menu bar. All of them live in one view
// hierarchy and only one is shown, so switching never rebuilds a view:
// unsaved hub edits, chats, split panes and scroll positions all stay where
// they were. The title row of each carries the gateway and the desktop-app
// launchers, so a launch is one click from any of them.

private typealias Semantic = HubTheme.Semantic

enum HubWindowTab: String, CaseIterable {
    case code, tasks, lanes, settings

    /// The parts the switch offers, in its order. Settings is reached from
    /// the shared sidebar's footer, ⌘, and the menu bar instead.
    static let switchable: [HubWindowTab] = [.code, .tasks, .lanes]

    var title: String {
        switch self {
        case .code: return "Code"
        case .tasks: return "Tasks"
        case .lanes: return "Lanes"
        case .settings: return "Settings"
        }
    }
    /// The parts that work on Code's chats, and so bring Chat up.
    var usesChat: Bool { self != .settings }
    /// The parts that show one chat of Code's to its user.
    var showsChat: Bool { self == .code || self == .lanes }
    var help: String {
        switch self {
        case .code: return "Chat with a model in your folders (⌘1)"
        case .tasks: return "Teams and the tasks you give them (⌘2)"
        case .lanes: return "What each agent has in hand, and what needs you (⌘3)"
        case .settings: return "Providers, desktop apps, gateway and Chat preferences (⌘,)"
        }
    }
    /// The compact switch's mark for each part, where its labels do not fit.
    var symbol: String {
        switch self {
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .tasks: return "checklist"
        case .lanes: return "rectangle.grid.1x2"
        case .settings: return "gearshape"
        }
    }
}

/// Which half shows. The choice persists, so the window reopens where it was
/// left; AppDelegate does the AppKit side of a switch through `onSelect`.
@MainActor
final class HubWindowTabs: ObservableObject {
    static let defaultsKey = "hubWindowTab"
    @Published private(set) var current: HubWindowTab
    /// The working part Settings goes back to.
    private(set) var previous: HubWindowTab
    var onSelect: ((HubWindowTab) -> Void)?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.string(forKey: Self.defaultsKey) ?? ""
        // A fresh install opens on Settings, where providers are connected.
        // Earlier builds saved "providers" for the part Settings now holds.
        let opening: HubWindowTab = stored == "providers" ? .settings : HubWindowTab(rawValue: stored) ?? .settings
        current = opening
        previous = opening == .settings ? .code : opening
    }

    func select(_ tab: HubWindowTab) {
        guard tab != current else { return }
        if current != .settings { previous = current }
        current = tab
        defaults.set(tab.rawValue, forKey: Self.defaultsKey)
        onSelect?(tab)
    }
}

/// Present when a view is one half of the combined window: the switch's state,
/// the hub model behind the title-row controls, and what a hub action's error
/// or warning does: reopen a closed window, never switch an open one's half.
struct HubWindowContext {
    let tabs: HubWindowTabs
    let hub: BridgeModel
    var tasks: ChatTasksModel? = nil
    var settings: HubSettingsNavigation? = nil
    let attention: @MainActor () -> Void

    /// Show the Settings part, on `section` when one is named; otherwise on
    /// the section it was left at.
    @MainActor func openSettings(_ section: HubSettingsSection? = nil) {
        if let section { settings?.section = section }
        tabs.select(.settings)
    }
}

/// Which Settings section shows, kept for the window's life and across
/// launches, so ⌘, comes back to where it was left.
@MainActor
final class HubSettingsNavigation: ObservableObject {
    static let defaultsKey = "hubSettingsSection"
    @Published var section: HubSettingsSection {
        didSet { defaults.set(section.rawValue, forKey: Self.defaultsKey) }
    }
    /// The open provider card and model in Settings › Providers.
    let providerFocus = HubProviderFocus()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        section = HubSettingsSection(rawValue: defaults.string(forKey: Self.defaultsKey) ?? "") ?? .providers
    }
}

private struct HubWindowContextKey: EnvironmentKey {
    static let defaultValue: HubWindowContext? = nil
}

extension EnvironmentValues {
    var hubWindow: HubWindowContext? {
        get { self[HubWindowContextKey.self] }
        set { self[HubWindowContextKey.self] = newValue }
    }
}

enum HubWindowMetrics {
    /// The title row both halves draw in the hidden title bar's band.
    static let titleHeight: CGFloat = 36
    /// The sidebar header under it, which holds the switch.
    static let switchBandHeight: CGFloat = 36
    /// Lines the switch up with the traffic lights above it.
    static let switchInset: CGFloat = 12
}

// MARK: - The switch

/// "Code | Tasks | Lanes" as the shell mockup's .seg control: a capsule track with the
/// chosen part on a raised thumb. Its width is fixed, not the sidebar's, so it
/// sits exactly the same in every part; in Settings no segment is
/// raised, and any of them leaves Settings for its part. A band too narrow for
/// the labels (a rail dragged to its 150 pt minimum, less the 12 pt inset)
/// gets the compact switch: the same capsule with one mark per part, each
/// still named for VoiceOver and in its help.
struct HubModeSwitch: View {
    @ObservedObject var tabs: HubWindowTabs
    var compact = false
    /// The default rail less the switch's inset on both sides.
    static let width: CGFloat = 208
    static let compactWidth: CGFloat = 122
    static let height: CGFloat = 26

    var body: some View {
        HStack(spacing: 2) {
            ForEach(HubWindowTab.switchable, id: \.self) { segment($0) }
        }
        .padding(3)
        .frame(width: compact ? Self.compactWidth : Self.width, height: Self.height)
        .background(Capsule().fill(Semantic.raisedSurface))
        .overlay(Capsule().strokeBorder(Semantic.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Window")
    }

    private func segment(_ tab: HubWindowTab) -> some View {
        let on = tabs.current == tab
        return Button { tabs.select(tab) } label: {
            Group {
                if compact { Image(systemName: tab.symbol).font(.system(size: 11, weight: on ? .semibold : .regular)) }
                else { Text(tab.title).font(.system(size: 11, weight: on ? .semibold : .medium)) }
            }
            .foregroundStyle(on ? Semantic.ink : Semantic.secondaryInk)
            .lineLimit(1).fixedSize()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if on {
                    Capsule().fill(Semantic.selection)
                        .overlay(Capsule().strokeBorder(Semantic.composerRim, lineWidth: 1))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(tab.help)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The sidebar header that holds the switch, directly under the title row in
/// every part: at the head of the sidebar Code, Tasks and Lanes share, and of the
/// Settings sidebar. A band narrower than the labelled switch (a rail dragged
/// down to its 150-point minimum) shows the compact one in the same place.
struct HubModeSwitchBand: View {
    let tabs: HubWindowTabs
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                HubModeSwitch(tabs: tabs)
                Spacer(minLength: 0)
            }
            HStack(spacing: 0) {
                HubModeSwitch(tabs: tabs, compact: true)
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, HubWindowMetrics.switchInset)
        .frame(height: HubWindowMetrics.switchBandHeight)
    }
}

// MARK: - The title row

/// The app's name row in the hidden title bar's band, clear of the traffic
/// lights. Each half adds its own controls after the spacer.
struct HubTitleRow<Trailing: View>: View {
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage).resizable()
                .frame(width: 18, height: 18).clipShape(RoundedRectangle(cornerRadius: 5))
                .accessibilityHidden(true)
            Text("Provider Hub").font(.system(size: 12, weight: .semibold))
            HubUpdatePill()
            Spacer()
            trailing
        }
        .padding(.leading, 78).padding(.trailing, 12).frame(height: HubWindowMetrics.titleHeight)
    }
}

extension BridgeModel {
    /// Run a hub action from the menu bar or either half's title row; an error
    /// or warning calls `attention`. Both halves show hub notices, so an open
    /// window keeps its half and the app a launch just opened keeps focus.
    func perform(_ action: @escaping @MainActor () async -> Void, attention: (@MainActor () -> Void)?) {
        Task { @MainActor in
            await action()
            if !notice.isEmpty, noticeIsError || noticeIsWarning { attention?() }
        }
    }
}

/// The hub's floating status card, in whichever half is showing. A launch
/// started from Code reports here instead of switching to Providers. It
/// dismisses itself after ten seconds; hovering holds it open until the
/// pointer leaves, and the close button still works at any time.
struct HubNoticeBanner: View {
    @ObservedObject var model: BridgeModel
    @State private var hovered = false

    var body: some View {
        let tone = model.noticeIsError ? Chroma.bad : (model.noticeIsWarning ? Chroma.warn : Chroma.ok)
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: model.noticeIsError ? "exclamationmark.circle.fill" : (model.noticeIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                .font(.system(size: 12)).foregroundStyle(tone)
            Text(model.notice).font(.system(size: 11)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button { model.notice = "" } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss notice")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .hubCard(cornerRadius: 9, accent: tone)
        .background(RoundedRectangle(cornerRadius: 9).fill(Semantic.surface))
        .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
        .padding(.horizontal, 10).padding(.top, 6)
        .onHover { hovered = $0 }
        .task(id: "\(model.notice)|\(hovered)") {
            guard !hovered else { return }
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            model.notice = ""
        }
    }
}

/// The banner for a half that does not otherwise observe the hub, such as
/// Code: it watches the notice itself and floats over that half's content.
struct HubNoticeOverlay: View {
    @ObservedObject var model: BridgeModel
    var body: some View {
        ZStack(alignment: .top) {
            if !model.notice.isEmpty {
                HubNoticeBanner(model: model).frame(maxWidth: 720)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.spring(duration: 0.3, bounce: 0.1), value: model.notice.isEmpty)
    }
}

/// The gateway's light and its Start/Stop. The Providers row also shows the
/// address; Code leaves it out.
struct HubGatewayControl: View {
    @ObservedObject var model: BridgeModel
    var showsAddress = false
    var attention: (@MainActor () -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(model.running ? Chroma.ok : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
                .shadow(color: model.running ? Chroma.ok.opacity(0.5) : .clear, radius: 3)
                .help(model.running ? "Gateway running" : "Gateway " + model.gatewayState.lowercased())
                .accessibilityHidden(true)
            if showsAddress {
                Text("127.0.0.1:\(String(model.savedSettings.port))").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
            }
            Button(model.running ? "Stop" : "Start") { model.perform({ await model.toggleGateway() }, attention: attention) }
                .buttonStyle(.bordered).controlSize(.mini).disabled(model.busy)
                .help(model.running ? "Stop the gateway" : "Start the gateway")
                .accessibilityLabel(model.running ? "Stop gateway" : "Start gateway")
        }
    }
}

/// The app marks launch or show each app with the current catalogue. Outside
/// Settings an amber light calls out a different profile that needs attention.
private enum HubLaunchApp {
    case claude, codex, vibe, antigravity

    var providerID: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .vibe: return "mistral"
        case .antigravity: return "antigravity"
        }
    }

    var name: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .vibe: return "Vibe"
        case .antigravity: return "Antigravity"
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

    @MainActor func live(_ model: BridgeModel) -> Bool {
        switch self {
        case .claude: return model.claudeRunning && model.profileActive
        case .codex: return model.codexRunning && model.codexProfileActive
        case .vibe: return model.vibeRunning && model.vibeProfileActive
        case .antigravity: return model.antigravityRunning && model.antigravityProfileActive
        }
    }

    @MainActor func missing(_ model: BridgeModel) -> String? {
        switch self {
        case .claude:
            return model.claudeInstalled ? nil : "Claude Desktop is not installed"
        case .codex:
            if model.codexAppPath == nil { return "Install the Codex / ChatGPT app first" }
            return model.settings.codex_model == nil ? "Choose a model for Codex / ChatGPT first" : nil
        case .vibe:
            if model.vibeAppPath == nil { return "Install the Vibe desktop app first" }
            return model.settings.vibe_model == nil ? "Choose a model for Vibe first" : nil
        case .antigravity:
            if model.antigravityAppPath == nil { return "Install the Antigravity app first" }
            return model.settings.antigravity_model == nil ? "Choose a model for Antigravity first" : nil
        }
    }

    func detail(live: Bool, running: Bool) -> String {
        if live { return "Running on the hub profile" }
        guard running else { return "" }
        switch self {
        case .codex: return "Open with another profile. Asks before restarting it."
        case .claude, .vibe, .antigravity: return "Open with another profile. Quit it first."
        }
    }
}

struct HubLaunchCluster: View {
    @ObservedObject var model: BridgeModel
    var attention: (@MainActor () -> Void)?
    var showsAllStates = false

    var body: some View {
        HStack(spacing: 4) {
            Text("Launch").font(.system(size: 10.5)).foregroundStyle(.secondary).padding(.trailing, 2)
            mark(.claude)
            mark(.codex)
            mark(.vibe)
            mark(.antigravity)
        }
    }

    private func mark(_ app: HubLaunchApp) -> some View {
        let presentation = model.providerDefinitions.first { $0.id == app.providerID }?.presentation
        let running = app.running(model)
        let live = app.live(model)
        let led: Color = live ? Chroma.ok : (running ? Chroma.warn : Color.secondary.opacity(0.5))
        let missing = app.missing(model)
        let name = app.name
        let action = live ? "Show " + name : "Launch " + name
        let detail = app.detail(live: live, running: running)
        return Button {
            model.perform({
                switch app {
                case .claude: await model.launchClaude()
                case .codex: await model.launchCodex()
                case .vibe: await model.launchVibe()
                case .antigravity: await model.launchAntigravity()
                }
            }, attention: attention)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let presentation { ProviderMark(presentation: presentation, size: 16) }
                    else { Image(systemName: "app.dashed").font(.system(size: 12)) }
                }.frame(width: 22, height: 22)
                if showsAllStates || (running && !live) {
                    Circle().fill(led).frame(width: 6, height: 6).overlay(Circle().stroke(Semantic.surface, lineWidth: 1))
                        .shadow(color: live ? Chroma.ok.opacity(0.6) : .clear, radius: 2).offset(x: 1, y: 1)
                }
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Semantic.raisedSurface))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .opacity(model.busy || missing != nil ? 0.45 : 1)
        }
        .buttonStyle(.plain).disabled(model.busy || missing != nil)
        .help(missing ?? (detail.isEmpty ? action : action + " · " + detail))
        .accessibilityLabel(action).accessibilityValue(missing ?? detail)
    }
}

/// What Code's, Tasks' and Lanes' title rows add: the gateway without its address,
/// the launchers, Save while hub settings are unsaved, and the hub's busy
/// spinner, since a launch can take a while.
struct HubQuickControls: View {
    @ObservedObject var model: BridgeModel
    var attention: (@MainActor () -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            HubGatewayControl(model: model, attention: attention)
            HubLaunchCluster(model: model, attention: attention).padding(.leading, 10)
            HubSaveButton(model: model)
            if model.busy { ProgressView().controlSize(.mini) }
        }
    }
}

/// Save for unsaved hub settings (a provider's source, an app's catalogue),
/// in every part's title row, so an edit made in Settings can be saved from
/// wherever the user goes next.
struct HubSaveButton: View {
    @ObservedObject var model: BridgeModel
    var body: some View {
        if model.changed {
            Button { Task { await model.saveFromUI() } } label: { Text("Save").foregroundStyle(HubTheme.Control.ink) }
                .buttonStyle(.borderedProminent).controlSize(.mini).tint(HubTheme.Accent.brand)
                .disabled(model.busy || model.settingsSaveBlocker != nil).help(model.settingsSaveBlocker ?? "Save unsaved hub settings")
                .padding(.leading, 4)
        }
    }
}

// MARK: - Settings part

/// Settings as the window's fourth part: the same title row as the others
/// (with the gateway's address, since this is where it is configured), then
/// the Settings sidebar and the chosen section. Providers is its first
/// section. "Back to Code" (or Tasks, or Lanes) returns to the part it was opened from.
struct HubSettingsPart: View {
    @ObservedObject var tabs: HubWindowTabs
    @ObservedObject var navigation: HubSettingsNavigation
    let hub: BridgeModel
    let chat: ChatModel
    @AppStorage(HubTheme.WindowStyle.defaultsKey) private var windowStyle = HubTheme.WindowStyle.Mode.glass
    @Environment(\.hubWindow) private var hubWindow
    @State private var showAudit = false

    var body: some View {
        VStack(spacing: 0) {
            HubTitleRow {
                HubGatewayControl(model: hub, showsAddress: true, attention: hubWindow?.attention)
                HubLaunchCluster(model: hub, attention: hubWindow?.attention, showsAllStates: true).padding(.leading, 10)
                HubSaveButton(model: hub)
                if UserDefaults.standard.bool(forKey: "hubShowAudit") {
                    Button { showAudit = true } label: { Image(systemName: "list.bullet.rectangle") }
                        .buttonStyle(.borderless).help("Audit")
                }
                if hub.busy { ProgressView().controlSize(.mini) }
            }
            HubSettingsWorkspace(
                chatModel: chat,
                bridgeModel: hub,
                tabs: tabs,
                backLabel: "Back to " + tabs.previous.title,
                section: $navigation.section,
                onClose: { tabs.select(tabs.previous) },
                focus: navigation.providerFocus
            )
            .overlay(alignment: .top) { HubNoticeOverlay(model: hub) }
        }
        .frame(minWidth: 760, minHeight: 500)
        .environment(\.hubSurfaceStyle, windowStyle)
        .chatHues()
        .background {
            if windowStyle == .glass { VibrancyBackground().overlay(Semantic.glassScrim).ignoresSafeArea() }
            else { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
        }
        .ignoresSafeArea()
        .sheet(isPresented: $showAudit) { HubAuditSheet(model: hub) { showAudit = false } }
        .onChange(of: windowStyle) { _, _ in (NSApp.delegate as? AppDelegate)?.applyWindowStyle() }
        .accentColor(HubTheme.Accent.brand)
    }
}

// MARK: - AppKit

/// The hidden half keeps its views but never the keyboard. AppKit already
/// skips hidden views for clicks and key equivalents, but it will still make
/// one first responder, and a composer created while Code is hidden (a chat
/// opened from the companion, say) asks for focus as it appears.
final class HubWindow: NSWindow {
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if let view = responder as? NSView, view.isHiddenOrHasHiddenAncestor { return false }
        return super.makeFirstResponder(responder)
    }
}

/// Holds one hosting view per half and shows one. Hiding, rather than removing
/// a half, keeps every SwiftUI state, task and scroll observer running exactly
/// as it was; the shown half gets back the focus it had when it was left.
@MainActor
final class HubWindowContent: NSView {
    private var hosts: [HubWindowTab: NSView] = [:]
    private var focus: [HubWindowTab: Remembered] = [:]
    private(set) var shown: HubWindowTab?

    private struct Remembered { weak var view: NSView? }

    func has(_ tab: HubWindowTab) -> Bool { hosts[tab] != nil }

    /// Install a half, replacing any earlier one (a design change rebuilds the
    /// hub's views; the model and its unsaved edits are untouched).
    func install<Root: View>(_ root: Root, for tab: HubWindowTab) {
        hosts[tab]?.removeFromSuperview()
        let host = NSHostingView(rootView: root)
        // The window's minimum follows the shown half (AppDelegate); a hidden
        // half's SwiftUI minimum must not constrain it.
        host.sizingOptions = []
        host.frame = bounds; host.autoresizingMask = [.width, .height]
        host.isHidden = tab != shown
        addSubview(host)
        hosts[tab] = host
        focus[tab] = nil
    }

    func show(_ tab: HubWindowTab) {
        if let responder = window?.firstResponder as? NSView {
            // A text field's focus lives in the shared field editor; remember the field.
            let owner = (responder as? NSText).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil } ?? responder
            for (key, host) in hosts where key != tab && owner.isDescendant(of: host) { focus[key] = Remembered(view: owner) }
        }
        shown = tab
        for (key, host) in hosts { host.isHidden = key != tab }
        guard let window, let host = hosts[tab] else { return }
        if let view = focus[tab]?.view, view.window === window, view.isDescendant(of: host) {
            window.makeFirstResponder(view)
        } else if let responder = window.firstResponder as? NSView, responder.isHiddenOrHasHiddenAncestor {
            window.makeFirstResponder(nil)
        }
    }
}
