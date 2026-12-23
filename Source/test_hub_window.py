"""Code, Tasks, Lanes and Settings share one window: a Code | Tasks | Lanes switch picks the working part, and Settings (with Providers) is the fourth."""
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


SOURCE = Path(__file__).parent


def read(name: str) -> str:
    return (SOURCE / name).read_text()


def between(text: str, start: str, end: str) -> str:
    return text.split(start, 1)[1].split(end, 1)[0]


class OneWindowRoutingTests(unittest.TestCase):
    """AppDelegate builds one window and every way in lands on the right half."""

    def setUp(self):
        self.bridge = read("MistralBridge.swift")
        self.delegate = self.bridge.split("final class AppDelegate", 1)[1]

    def test_app_builds_one_window_with_both_halves_in_it(self):
        self.assertEqual(self.delegate.count("HubWindow(contentRect:"), 1)
        self.assertNotIn("NSWindow(contentRect", self.delegate)
        self.assertIsNone(re.search(r"\bchatWindow\b", self.bridge), "a second Chat window is still declared")
        # Halves are installed once into one hierarchy and switched by
        # visibility, never by swapping the window's content view.
        self.assertEqual(self.delegate.count("window.contentView ="), 1)
        # Code and Lanes draw one arrangement of panes, and the pages in them.
        self.assertIn("content.install(ChatWindow(model: chatModel, workspace: workspace, browser: browser)", self.delegate)
        self.assertEqual(self.delegate.count("ChatWorkspaceController()"), 1)
        # Providers is a section of Settings now; no separate hub half or
        # classic design is installed.
        self.assertNotIn("CompactShell", self.delegate)
        self.assertNotIn("ClassicHubFrame", self.delegate)
        apply = between(self.delegate, "func applyTab() {", "\n    }\n")
        self.assertIn("if tab == .settings, !content.has(.settings)", apply)
        self.assertIn("content.install(HubSettingsPart(tabs: tabs, navigation: settingsNavigation, hub: model, chat: chatModel)", apply)
        # Lanes runs Code's threads, so Code is installed for it too: hidden,
        # its browser answers a lane's tools and its panes keep the selection.
        self.assertIn("if tab.showsChat, !content.has(.code)", apply)
        # Tasks is installed lazily like Code, and always before it shows, so
        # the window is never blank on the third part.
        self.assertIn("if tab == .tasks, !content.has(.tasks)", apply)
        self.assertIn("content.install(ChatTasksPart(model: tasksModel, chat: chatModel).environment(\\.hubWindow, windowContext), for: .tasks)", apply)
        self.assertLess(apply.index("if tab == .tasks, !content.has(.tasks)"), apply.index("content.show(tab)"))
        self.assertIn("if tab == .lanes, !content.has(.lanes)", apply)
        self.assertIn("content.install(ChatLanesPart(model: chatModel, workspace: workspace, browser: browser).environment(\\.hubWindow, windowContext), for: .lanes)", apply)
        self.assertLess(apply.index("if tab.showsChat, !content.has(.code)"), apply.index("if tab == .lanes, !content.has(.lanes)"))
        self.assertLess(apply.index("if tab == .lanes, !content.has(.lanes)"), apply.index("content.show(tab)"))
        self.assertIn("content.show(tab)", apply)
        content = between(read("HubWindow.swift"), "final class HubWindowContent", "\n}\n")
        self.assertIn("host.isHidden = key != tab", content)
        self.assertNotIn("removeFromSuperview", between(content, "func show(", "\n    }\n"))

    def test_every_entry_point_lands_on_its_half(self):
        show_window = between(self.delegate, "@objc func showWindow()", "\n")
        self.assertIn("settingsNavigation.section = .providers; tabs.select(.settings); present()", show_window)
        self.assertIn("tabs.select(.settings); present()", between(self.delegate, "@objc func showSettings()", "\n"))
        self.assertIn('NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")', self.delegate)
        show_chat = between(self.delegate, "@objc func showChat() {", "\n    }\n")
        self.assertIn("tabs.select(.code); present()", show_chat)
        reopen = between(self.delegate, "func applicationShouldHandleReopen", "\n    }\n")
        self.assertIn("if !hasVisibleWindows { present() }", reopen)
        menu = between(self.delegate, "func menuWillOpen(_ menu: NSMenu) {", "\n    }\n")
        self.assertIn('add(menu, "Chat with Model…", #selector(showChat), "k")', menu)
        self.assertIn('add(menu, "Providers & Settings…", #selector(showWindow), ",")', menu)
        self.assertNotIn("Design", menu)
        # ⌘1, ⌘2 and ⌘3 in the View menu do what the switch does: one item per switchable part.
        self.assertIn("for (index, tab) in HubWindowTab.switchable.enumerated()", self.delegate)
        self.assertIn("#selector(chooseTab(_:)), keyEquivalent: String(index + 1)", self.delegate)
        self.assertIn("case code, tasks, lanes, settings", read("HubWindow.swift"))
        # Tasks and Lanes bring Chat's worker up as Code does, and Open in Code
        # lands on Code with that chat, as a notification's click does.
        self.assertIn("var usesChat: Bool { self != .settings }", read("HubWindow.swift"))
        self.assertIn("if tab.usesChat { self.openChat() }", self.delegate)
        self.assertIn("if tabs.current.usesChat { openChat() }", between(self.delegate, "func present() {", "\n    }\n"))
        # A notification's click, and New Chat, leave someone in Lanes there.
        clicked = between(self.delegate, "ChatNotifications.shared.open = {", "\n        }\n")
        self.assertIn("if self.tabs.current != .lanes { self.tabs.select(.code) }", clicked)
        self.assertIn("self.present(); self.chatModel.select(chat)", clicked)
        open_in_code = between(self.delegate, "tasksModel.openInCode = {", "\n        }\n")
        self.assertIn("self.tabs.select(.code); self.present(); self.chatModel.select(chat)", open_in_code)
        self.assertIn("tabs.select(tab); present()", between(self.delegate, "@objc func chooseTab(", "\n    }\n"))
        # A launch or gateway notice never switches an open window's half or
        # brings it over the app just launched; a closed window reopens as left.
        self.assertIn("attention: { [weak self] in self?.noticeAttention() })", between(self.delegate, "@objc func launchClaude()", "\n"))
        self.assertIn("attention: { [weak self] in self?.noticeAttention() })", between(self.delegate, "@objc func launchCodex()", "\n"))
        self.assertIn("HubWindowContext(tabs: tabs, hub: model, tasks: tasksModel, settings: settingsNavigation,", self.delegate)
        self.assertIn("attention: { [weak self] in self?.noticeAttention() })", between(self.delegate, "var windowContext: HubWindowContext {", "\n    }\n"))
        attention = between(self.delegate, "func noticeAttention() {", "\n    }\n")
        self.assertIn("guard !windowOpen else { return }", attention)
        self.assertIn("present()", attention)
        self.assertNotIn("tabs.select", attention)
        # Code shows the hub's notice itself, over its own content.
        self.assertIn("HubNoticeOverlay(model: hubWindow.hub)", read("ChatWindow.swift"))
        self.assertIn("HubNoticeOverlay(model: hub)", between(read("HubWindow.swift"), "struct HubSettingsPart: View {", "\n}\n"))

    def test_window_keeps_its_dock_frame_style_and_size_rules(self):
        present = between(self.delegate, "func present() {", "\n    }\n")
        self.assertIn("NSApp.setActivationPolicy(.regular)", present)
        close = between(self.delegate, "func windowWillClose(_ notification: Notification) {", "\n    }\n")
        self.assertIn("NSApp.setActivationPolicy(.accessory)", close)
        self.assertIn('static let frameName = "ProviderHubWindow"', self.delegate)
        self.assertIn('!window.setFrameUsingName("ProviderHubChat")', self.delegate)
        self.assertIn("window.setFrameAutosaveName(Self.frameName)", self.delegate)
        self.assertIn('static let defaultsKey = "hubWindowTab"', read("HubWindow.swift"))
        minimum = between(self.delegate, "var minimumSize: NSSize {", "\n    }\n")
        self.assertIn("if tabs.current == .code { return NSSize(width: 720, height: 536) }", minimum)
        self.assertIn("if tabs.current == .tasks { return NSSize(width: 720, height: 536) }", minimum)
        self.assertIn("if tabs.current == .lanes { return NSSize(width: 720, height: 536) }", minimum)
        self.assertIn("return NSSize(width: 760, height: 536)", minimum)
        apply = between(self.delegate, "func applyTab() {", "\n    }\n")
        # Lanes shows Chat's text and panes as Code does, so the View menu's
        # zoom and pane commands act on either, on the window's own panes.
        self.assertIn("ChatZoomCommands.shared.window = tab.showsChat ? window : nil", apply)
        self.assertIn("guard ChatZoomCommands.shared.window?.isKeyWindow == true, let command", read("ChatFonts.swift"))
        self.assertIn("self.workspace.perform(command, model: self.chatModel)", self.delegate)
        self.assertNotIn("ChatPaneCommands.shared", read("ChatWorkspaceUI.swift"), "an extra window would take the menu from this one")
        # Code and Lanes have a composer each on one draft, a chat seen in
        # either is seen, and the caret goes to the pane they both focus.
        shown = between(apply, "if tab.showsChat {", "\n        }\n")
        self.assertIn("chatModel.resyncComposers()", shown)
        self.assertIn("chatModel.markFrontChatRead()", shown)
        self.assertIn("if !chatModel.atHome, ComposerTextView.free(window.firstResponder) { workspace.takeKeyboard() }", shown)
        self.assertIn("var showsChat: Bool { self == .code || self == .lanes }", read("HubWindow.swift"))
        self.assertIn("self.tabs?.current.showsChat == true", between(self.delegate, "chatModel.isFrontmost = {", "\n        }\n"))
        self.assertIn("window.minSize = minimumSize", apply)
        style = between(self.delegate, "func applyWindowStyle() {", "\n    }\n")
        self.assertIn("let glass = HubTheme.WindowStyle.mode == .glass", style)
        # The updater's restart blocker still reads both halves' state.
        blocker = between(self.delegate, "func updateRestartBlocker() -> String? {", "\n    }\n")
        self.assertIn("unsavedSettings: model.changed, drafts: chatModel.hasUnsentDrafts", blocker)

    def test_chat_keeps_the_gateway_alive_while_its_half_is_open(self):
        self.assertIn("var chatOpen = false { didSet { model.chatWindowOpen = chatOpen } }", self.delegate)
        close = between(self.delegate, "func windowWillClose(_ notification: Notification) {", "\n    }\n")
        self.assertIn("windowOpen = false; chatOpen = false", close)
        open_chat = between(self.delegate, "func openChat() {", "\n    }\n")
        self.assertIn("guard windowOpen, !chatOpen else { return }", open_chat)
        self.assertIn("await chatModel.start()", open_chat)
        # Chat's own half carries Stop, so an open but idle Chat cannot block it.
        toggle = between(self.bridge, "func toggleGateway() async {", "\n    }\n")
        self.assertNotIn("anyOwnedHarnessRunning", toggle)
        self.assertIn("if chatBusy {", toggle)
        self.assertIn("if desktopOwnedHarnessRunning || activeRequests > 0 {", toggle)


class FileMenuTests(unittest.TestCase):
    """File: New Chat and New Window, New Project, then Settings by job."""

    def setUp(self):
        self.bridge = read("MistralBridge.swift")
        self.delegate = self.bridge.split("final class AppDelegate", 1)[1]
        self.menu = read("HubFileMenu.swift")

    def test_file_menu_sits_after_the_app_menu_in_three_sections(self):
        launch = between(self.delegate, "func applicationDidFinishLaunching", "NSApp.mainMenu = mainMenu")
        self.assertLess(launch.index("mainMenu.addItem(appItem)"), launch.index("HubFileMenu.menu(target: self)"))
        self.assertLess(launch.index("HubFileMenu.menu(target: self)"), launch.index("mainMenu.addItem(editItem)"))
        sections = between(self.menu, "static let sections: [[Item]] = [", "\n    ]\n")
        titles = re.findall(r'Item\(title: "([^"]+)"', sections)
        self.assertEqual(titles, ["New Chat", "New Window", "New Project…", "Open Check Report…", "Preferences…", "Setup Models…", "Model Usage…"])
        self.assertEqual(sections.count("\n        ],"), 3)
        self.assertIn("if index > 0 { menu.addItem(.separator()) }", self.menu)
        self.assertIn("#selector(AppDelegate.showWindow)", between(sections, '"Setup Models…"', "\n"))

    def test_each_item_lands_where_it_says(self):
        self.assertIn("settingsNavigation.section = .general; tabs.select(.settings); present()",
                      between(self.delegate, "@objc func showPreferences()", "\n"))
        self.assertIn("settingsNavigation.section = .modelUsage; tabs.select(.settings); present()",
                      between(self.delegate, "@objc func showModelUsage()", "\n"))
        new_chat = between(self.delegate, "@objc func newChatFromMenu() {", "\n    }\n")
        self.assertIn("extra.model.newChat()", new_chat)
        self.assertIn("if tabs.current != .lanes { tabs.select(.code) }", new_chat)
        self.assertIn("present(); chatModel.newChat()", new_chat)
        project = between(self.delegate, "@objc func newProjectFromMenu() {", "\n    }\n")
        self.assertIn("projectRequest.showing = true", project)
        self.assertIn("ChatWindow(model: chatModel, workspace: workspace, browser: browser)\n                .modifier(HubNewProjectSheet(request: projectRequest, model: chatModel))",
                      between(self.delegate, "func applyTab() {", "\n    }\n"))
        self.assertIn("ChatProjectSheet(save: model.createProject)", self.menu)

    def test_new_window_is_another_host_client_that_detaches_on_close(self):
        controller = between(self.menu, "final class HubCodeWindowController", "\n}\n")
        self.assertIn("model = ChatModel(bridge: hub)", controller)
        self.assertIn("ChatWindow(model: model).environment(\\.hubWindow, context)", controller)
        self.assertIn("detach()", between(controller, "func windowWillClose", "\n    }\n"))
        self.assertNotIn("shutdown", controller)
        # Its switch and Settings entries open those parts in the main window.
        self.assertIn("route(tab)", controller)
        self.assertIn("for extra in codeWindows { extra.detach() }", between(self.delegate, "func applicationShouldTerminate", "\n    }\n"))
        close = between(self.delegate, "func windowWillClose(_ notification: Notification) {", "\n    }\n")
        self.assertIn("if codeWindows.isEmpty { NSApp.setActivationPolicy(.accessory) }", close)
        self.assertIn('"$SOURCE_DIR/HubFileMenu.swift"', read("build.sh"))


class SwitchAndTitleRowTests(unittest.TestCase):
    """The switch is the hub's own control, in one place; the launchers are shared."""

    def setUp(self):
        self.window = read("HubWindow.swift")
        self.settings_part = between(self.window, "struct HubSettingsPart: View {", "\n}\n")
        self.sidebar = read("HubSidebar.swift")
        self.chat = read("ChatWindow.swift")

    def test_switch_is_a_custom_capsule_not_a_stock_control(self):
        switch = between(self.window, "struct HubModeSwitch: View {", "struct HubModeSwitchBand")
        for stock in ("Picker", "pickerStyle", "NSSegmentedControl", "SegmentedPickerStyle", "Toggle("):
            self.assertNotIn(stock, switch)
        for token in ("Capsule().fill(Semantic.raisedSurface)", "Capsule().strokeBorder(Semantic.hairline",
                      "Capsule().fill(Semantic.selection)", ".buttonStyle(.plain)", "accessibilityAddTraits(on ? .isSelected : [])"):
            self.assertIn(token, switch)
        # Four parts, each with its label; the switch offers the three that work.
        tab = between(self.window, "enum HubWindowTab: String, CaseIterable {", "\n}\n")
        self.assertIn("case code, tasks, lanes, settings", tab)
        self.assertIn("static let switchable: [HubWindowTab] = [.code, .tasks, .lanes]", tab)
        for label in ('case .code: return "Code"', 'case .tasks: return "Tasks"', 'case .lanes: return "Lanes"', 'case .settings: return "Settings"'):
            self.assertIn(label, tab)
        self.assertIn("ForEach(HubWindowTab.switchable, id: \\.self) { segment($0) }", switch)
        # The compact form is the same capsule with a mark per part, and each
        # mark still names its part for VoiceOver and in its help.
        self.assertIn("if compact { Image(systemName: tab.symbol)", switch)
        self.assertIn("else { Text(tab.title)", switch)
        self.assertIn(".help(tab.help)", switch)
        self.assertIn(".accessibilityLabel(tab.title)", switch)
        self.assertIn("frame(width: compact ? Self.compactWidth : Self.width", switch)

    def test_switch_sits_in_the_same_place_in_every_half(self):
        # Code, Tasks and Lanes share one sidebar: the band at its head, their
        # own list, then Settings at its foot.
        column = between(self.sidebar, "struct HubSidebar<Content: View>: View {", "\n}\n")
        self.assertLess(column.index("if let tabs { HubModeSwitchBand(tabs: tabs) }"), column.index("content.frame("))
        self.assertLess(column.index("content.frame("), column.index("HubPlanRings()"))
        self.assertLess(column.index("HubPlanRings()"), column.index("HubSidebarSettingsButton()"))
        rail = between(self.chat, "if panes.rail > 0 {", ".hubGlassPane(.sidebar)")
        self.assertLess(rail.index("HubSidebar(tabs: hubWindow?.tabs) {"), rail.index("ChatWorkspaceRail(model: model)"))
        self.assertIn("if panes.rail == 0, let hubWindow { HubModeSwitchBand(tabs: hubWindow.tabs) }", self.chat)
        # One width and one shown/hidden choice for every part.
        for name in ("ChatWindow.swift", "ChatTasksBoard.swift", "ChatLanesPart.swift"):
            source = read(name)
            self.assertIn("@AppStorage(HubSidebarMetrics.visibleKey) private var railPreferred = true", source)
            self.assertIn("@AppStorage(HubSidebarMetrics.widthKey) private var railWidth", source)
        # Settings heads its own sidebar with the same band.
        self.assertIn("HubModeSwitchBand(tabs: tabs)", read("HubSettingsView.swift"))
        # Every part draws the same title row, so the band starts at the same height.
        self.assertIn("HubTitleRow {", self.settings_part)
        self.assertLess(self.settings_part.index("HubTitleRow {"), self.settings_part.index("HubSettingsWorkspace("))
        self.assertIn("HubTitleRow {", between(self.chat, "private var titleBar: some View {", "\n    }\n"))
        # Code's rail minimum stays 150: raising it would widen rails users
        # stored narrower. The labelled switch fits the rail's default width,
        # and the band falls back to the compact switch, which fits the
        # narrowest rail with its inset.
        width = float(re.search(r"static let width: CGFloat = ([\d.]+)", self.window).group(1))
        compact = float(re.search(r"static let compactWidth: CGFloat = ([\d.]+)", self.window).group(1))
        inset = float(re.search(r"static let switchInset: CGFloat = ([\d.]+)", self.window).group(1))
        narrowest = float(re.search(r"railWidth = Double\(ChatPaneSizing\.clamp\(\$0, ([\d.]+), 360\)\)", self.chat).group(1))
        self.assertEqual(narrowest, 150)
        default = float(re.search(r"static let railDefault: CGFloat = ([\d.]+)", read("ChatPaneSizing.swift")).group(1))
        self.assertLessEqual(width + inset, default)
        self.assertLessEqual(compact + inset, narrowest)
        self.assertLess(compact, width)
        # The band, not each caller, picks the form: labelled first, compact
        # only where the labels do not fit.
        band = between(self.window, "struct HubModeSwitchBand: View {", "\n}\n")
        self.assertIn("ViewThatFits(in: .horizontal)", band)
        self.assertLess(band.index("HubModeSwitch(tabs: tabs)"), band.index("HubModeSwitch(tabs: tabs, compact: true)"))
        self.assertIn(".padding(.leading, HubWindowMetrics.switchInset)", band)
        # Tasks keeps its projects where Code keeps its rail, with the same band
        # at its head and the same 150-point minimum.
        tasks = read("ChatTasksBoard.swift")
        self.assertLess(tasks.index("HubSidebar(tabs: switchTabs) {"), tasks.index("ChatTasksRail("))
        # Lanes keeps Code's own rail there, or the band alone without one.
        lanes = read("ChatLanesPart.swift")
        self.assertIn("HubSidebar(tabs: hubWindow?.tabs) { ChatWorkspaceRail(model: model, lanes: true) }", lanes)
        self.assertIn("if panes.rail == 0, let hubWindow { HubModeSwitchBand(tabs: hubWindow.tabs) }", lanes)
        self.assertIn("railWidth = Double(ChatPaneSizing.clamp($0, 150, 360))", lanes)
        self.assertIn("railWidth = Double(ChatPaneSizing.clamp($0, 150, 360))", tasks)

    def test_code_title_row_reuses_the_hub_launchers_and_gateway(self):
        title = between(self.chat, "private var titleBar: some View {", "\n    }\n")
        self.assertIn("HubQuickControls(model: hubWindow.hub, attention: hubWindow.attention)", title)
        quick = between(self.window, "struct HubQuickControls: View {", "\n}\n")
        self.assertIn("HubGatewayControl(model: model, attention: attention)", quick)
        self.assertIn("HubLaunchCluster(model: model, attention: attention)", quick)
        self.assertNotIn("showsAddress: true", quick)
        self.assertIn("HubSaveButton(model: model)", quick)
        self.assertIn("HubGatewayControl(model: hub, showsAddress: true, attention: hubWindow?.attention)", self.settings_part)
        self.assertIn("HubLaunchCluster(model: hub, attention: hubWindow?.attention, showsAllStates: true)", self.settings_part)
        self.assertIn("HubSaveButton(model: hub)", self.settings_part)
        # The controls call the hub's one implementation of each action.
        gateway = between(self.window, "struct HubGatewayControl: View {", "\n}\n")
        self.assertIn("await model.toggleGateway()", gateway)
        self.assertNotIn("127.0.0.1", between(gateway, "Button(", "\n"))
        launch = between(self.window, "struct HubLaunchCluster: View {", "\n}\n")
        self.assertIn("showsAllStates || (running && !live)", launch)
        self.assertIn("await model.launchClaude()", launch)
        self.assertIn("await model.launchCodex()", launch)
        self.assertIn("await model.launchVibe()", launch)
        self.assertIn("mark(.vibe)", launch)
        self.assertIn('case .vibe: return "mistral"', self.window)
        for duplicated in ("command(", "prepare-launch", "openApplication", "startGateway", "stopGateway"):
            self.assertNotIn(duplicated, self.window)
        # Running state reads as Show, closed as Launch.
        self.assertIn('let action = live ? "Show " + name : "Launch " + name', launch)
        self.assertIn(".accessibilityLabel(action)", launch)

    def test_hidden_half_cannot_take_focus_or_pause_the_transcript(self):
        window = between(self.window, "final class HubWindow: NSWindow {", "\n}\n")
        self.assertIn("view.isHiddenOrHasHiddenAncestor { return false }", window)
        scroll = read("ChatTranscriptScroll.swift")
        observe = between(scroll, "private func observe(_ event: NSEvent) {", "\n        }\n")
        self.assertIn("!scroll.isHiddenOrHasHiddenAncestor", observe)


CASES = r'''
import AppKit
import SwiftUI

final class Counter: ObservableObject {
    var hits: [String: Int] = [:]
    var appeared: [String: Int] = [:]
}

struct Half: View {
    let name: String
    let counter: Counter
    @State private var taps = 0
    var body: some View {
        Button("Act " + name + " \(taps)") { taps += 1; counter.hits[name, default: 0] += 1 }
            .keyboardShortcut("n", modifiers: .command)
            .onAppear { counter.appeared[name, default: 0] += 1 }
    }
}

@main struct Cases {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }
        func settle(_ seconds: Double = 0.15) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

        let suite = "ProviderHub.HubWindowTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tabs = HubWindowTabs(defaults: defaults)
        check(tabs.current == .settings, "a fresh install must open on Settings, where providers connect")
        check(tabs.previous == .code, "Settings must go back to Code when nothing else was shown")
        var selected: [HubWindowTab] = []
        tabs.onSelect = { selected.append($0) }
        check(HubWindowTab.allCases == [.code, .tasks, .lanes, .settings], "the window must have four parts")
        check(HubWindowTab.switchable == [.code, .tasks, .lanes], "the switch must offer Code, Tasks and Lanes in order")
        check(HubWindowTab.allCases.filter(\.usesChat) == [.code, .tasks, .lanes], "every working part brings Chat up")
        check(HubWindowTab.allCases.filter(\.showsChat) == [.code, .lanes], "Code and Lanes show a chat to its user")
        tabs.select(.code); tabs.select(.code)
        check(selected == [.code], "choosing the shown half switched again")
        check(HubWindowTabs(defaults: defaults).current == .code, "the chosen half did not persist")
        tabs.select(.tasks); tabs.select(.settings)
        check(tabs.previous == .tasks, "Settings must go back to the part it was opened from")
        tabs.select(.code)
        check(tabs.previous != .settings, "leaving Settings must not make it the way back")
        tabs.select(.settings)
        check(tabs.previous == .code, "Settings must go back to the last working part")
        tabs.select(.lanes)
        check(HubWindowTabs(defaults: defaults).current == .lanes, "Lanes did not persist")
        tabs.select(.settings)
        check(tabs.previous == .lanes, "Settings must go back to Lanes when it was opened from there")
        defaults.set("providers", forKey: HubWindowTabs.defaultsKey)
        check(HubWindowTabs(defaults: defaults).current == .settings, "a stored Providers part must open Settings")

        let window = HubWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled, .resizable],
                               backing: .buffered, defer: false)
        let content = HubWindowContent()
        window.contentView = content
        let counter = Counter()
        content.install(Half(name: "providers", counter: counter), for: .settings)
        content.install(Half(name: "code", counter: counter), for: .code)
        content.show(.settings)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000)); window.orderFrontRegardless()
        settle()
        func press() {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: "n",
                                         charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45)!
            _ = window.performKeyEquivalent(with: event); settle()
        }
        press()
        check(counter.hits == ["providers": 1], "a key equivalent reached the hidden half")
        content.show(.code); settle()
        press()
        check(counter.hits == ["providers": 1, "code": 1], "the shown half lost its key equivalent")
        check(counter.appeared == ["providers": 1, "code": 1], "switching rebuilt a half")

        let host = content.subviews.first { !$0.isHidden }!
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 120, height: 22))
        host.addSubview(field)
        func focused(_ view: NSView) -> Bool {
            window.firstResponder === view || (window.firstResponder as? NSText)?.delegate === view
        }
        check(window.makeFirstResponder(field) && focused(field), "the shown half could not take focus")
        content.show(.settings); settle()
        check(!((window.firstResponder as? NSView)?.isHiddenOrHasHiddenAncestor ?? false), "the hidden half kept the keyboard")
        check(!window.makeFirstResponder(field), "a hidden half took focus")
        content.show(.code); settle()
        check(focused(field), "Code did not get back the focus it had")

        // Tasks is a third hosted part: installing and showing it hides both others.
        content.install(Half(name: "tasks", counter: counter), for: .tasks)
        check(content.has(.tasks) && content.subviews.count == 3, "Tasks was not installed beside the other parts")
        content.show(.tasks); settle()
        press()
        check(counter.hits == ["providers": 1, "code": 1, "tasks": 1], "only the shown part may take ⌘N")
        check(content.subviews.filter { !$0.isHidden }.count == 1, "more than one part showed")
        content.show(.code); settle()
        // Reinstalling Settings leaves Code and Tasks alone.
        content.install(Half(name: "classic", counter: counter), for: .settings)
        content.show(.settings); settle()
        check(counter.appeared == ["providers": 1, "code": 1, "tasks": 1, "classic": 1], "replacing Providers disturbed Code")
        check(content.subviews.count == 3, "the replaced half stayed in the window")
        window.orderOut(nil)
        print("HUB_WINDOW_OK")
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "AppKit window test needs macOS")
class HubWindowContentTests(unittest.TestCase):
    """The real container and window classes: one half live, the other kept."""

    def test_hidden_half_keeps_state_and_gets_no_keys_or_focus(self):
        window = read("HubWindow.swift")
        # The model-free parts: the tab state and the AppKit container.
        types = window[window.index("enum HubWindowTab"):window.index("/// Present when a view is one half")]
        appkit = window[window.index("// MARK: - AppKit"):]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "HubWindowParts.swift").write_text("import AppKit\nimport SwiftUI\n" + types + appkit)
            (root / "Cases.swift").write_text(CASES)
            binary = root / "hub-window-tests"
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0", "-module-cache-path", str(root / "cache"),
                str(root / "HubWindowParts.swift"), str(root / "Cases.swift"),
                "-framework", "AppKit", "-framework", "SwiftUI", "-o", str(binary)],
                capture_output=True, text=True, timeout=180)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("HUB_WINDOW_OK", ran.stdout)


TRANSCRIPT_CASES = r'''
import AppKit
import SwiftUI

struct Content: View {
    let follow: ChatTranscriptFollow
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(0..<80, id: \.self) { value in Text("Recorded row \(value)").frame(height: 28) }
            }.frame(maxWidth: .infinity).background(ChatTranscriptScrollObserver(follow: follow))
        }
    }
}

@main struct Cases {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }
        func settle(_ seconds: Double = 0.1) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        let follow = ChatTranscriptFollow()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 400))
        let host = NSHostingView(rootView: Content(follow: follow))
        host.frame = container.bounds; container.addSubview(host)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container; window.setFrameOrigin(NSPoint(x: -20000, y: -20000)); window.orderFrontRegardless()
        settle(); host.layoutSubtreeIfNeeded(); settle()
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        guard let scroll = find(host), let scroller = scroll.verticalScroller else { fatalError("native viewport missing") }
        // A press where the transcript's scroller is, delivered through the
        // event queue so the probe's local monitor sees it.
        let point = scroll.convert(NSPoint(x: scroller.frame.midX, y: scroller.frame.midY), to: nil)
        func press() {
            let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            NSApp.postEvent(event, atStart: true)
            if let next = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(next) }
            settle()
        }
        press()
        check(!follow.followsLatest, "a press on the shown transcript's scroller did not pause follow")
        follow.resume(); settle(0.4)
        // Code hidden behind Settings: the same spot now belongs to it.
        host.isHidden = true; settle()
        press()
        check(follow.followsLatest, "a press in the other half paused the hidden transcript's follow")
        window.orderOut(nil)
        print("HIDDEN_TRANSCRIPT_OK")
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "AppKit scrolling test needs macOS")
class HiddenTranscriptTests(unittest.TestCase):
    """Code stays in the window while Settings shows; its transcript must
    not read Settings' clicks as the user scrolling Chat."""

    def test_hidden_transcript_ignores_presses_over_its_frame(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Cases.swift").write_text(TRANSCRIPT_CASES)
            binary = root / "hidden-transcript-tests"
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0", "-module-cache-path", str(root / "cache"),
                str(SOURCE / "ChatTranscriptScroll.swift"), str(root / "Cases.swift"),
                "-framework", "AppKit", "-framework", "SwiftUI", "-o", str(binary)],
                capture_output=True, text=True, timeout=180)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("HIDDEN_TRANSCRIPT_OK", ran.stdout)


if __name__ == "__main__":
    unittest.main()
