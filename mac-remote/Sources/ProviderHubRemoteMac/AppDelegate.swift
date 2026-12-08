import AppKit
import ProviderHubRemoteCore

/// The app's life: one window, the menu bar, and the moments a dropped
/// connection is worth trying again (the Mac woke, the app came forward).
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model: RemoteModel
    private let preferences: UserDefaults
    private var controller: MainWindowController?

    init(model: RemoteModel, preferences: UserDefaults) {
        self.model = model
        self.preferences = preferences
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
        Glass.start(preferences: preferences)
        Effects.start(preferences: preferences)
        Appearance.start(preferences: preferences)
        Typography.start(preferences: preferences)
        Hues.start(preferences: preferences)
        let controller = MainWindowController(model: model, preferences: preferences)
        self.controller = controller
        controller.showWindow(nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        NSApp.activate(ignoringOtherApps: true)
        model.resume()
    }

    func applicationDidBecomeActive(_ notification: Notification) { model.resume() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// A sleeping Mac's socket is gone whether or not it has noticed.
    @objc private func woke(_ note: Notification) { model.wake() }

    @objc private func showHelp(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Provider Hub Remote"
        alert.informativeText = """
        This app shows the chats running in Provider Hub on another Mac. Models, tools and files stay on that Mac.

        To pair: in Provider Hub on that Mac choose Devices… from the settings menu, switch on an address this Mac can reach under Remote access (a LAN address works on the same network, even without Tailscale), click Enable, then Copy pairing text. Paste it here, click Connect, and once both Macs show the same six-digit code click Codes match · Pair on that Mac. This Mac tries every address the pairing names and keeps the first that answers.

        Return sends a message and Shift-Return starts a new line. ⌘Return sends it and starts a new chat set up the same way, leaving the first one working. While a reply is running, sending a message steers it. ⌘Y allows a tool call once; ⌘D or Escape denies it.
        """
        alert.addButton(withTitle: "OK")
        if let window = controller?.window, window.attachedSheet == nil { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// Settings (⌘,): the Mac's Appearance settings that are this app's own.
    @objc private func showSettings(_ sender: Any?) { SettingsWindowController.show() }

    // MARK: Menus

    private func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command, tag: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.tag = tag
        return item
    }

    /// A second key for an item above it, as the Mac's ⌘= for Zoom In: not
    /// listed, but its key still works.
    private func hidden(_ item: NSMenuItem) -> NSMenuItem {
        item.isHidden = true
        item.allowsKeyEquivalentWhenHidden = true
        return item
    }

    private func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = menu
        return holder
    }

    /// The menu bar, built here because the app has no nib. Items with no
    /// target find the window controller, or the text view in use, through
    /// the responder chain.
    private func makeMenu() -> NSMenu {
        let name = "Provider Hub Remote"
        let services = NSMenu(title: "Services")
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        NSApp.servicesMenu = services

        // Settings from macOS 13, Preferences before it, as each release names it.
        let settingsTitle = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0))
            ? "Settings…" : "Preferences…"
        let settings = item(settingsTitle, #selector(showSettings(_:)), ",")
        settings.target = self
        let app = menu(name, [
            item("About " + name, #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            settings,
            item("Computers…", #selector(MainWindowController.chooseComputer(_:))),
            .separator(), servicesItem, .separator(),
            item("Hide " + name, #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit " + name, #selector(NSApplication.terminate(_:)), "q"),
        ])
        let file = menu("File", [
            item("New Chat…", #selector(MainWindowController.newChat(_:)), "n"),
            item("New Team…", #selector(MainWindowController.newTeam(_:)), "n", [.command, .shift]),
            item("Attach Files…", #selector(MainWindowController.attachFiles(_:)), "a", [.command, .shift]),
            .separator(),
            item("Connection…", #selector(MainWindowController.showConnection(_:))),
            item("Forget This Mac…", #selector(MainWindowController.forgetMac(_:))),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        let find = menu("Find", [
            item("Find…", #selector(MainWindowController.findInTranscript(_:)), "f", tag: Int(NSFindPanelAction.showFindPanel.rawValue)),
            item("Find Next", #selector(MainWindowController.findInTranscript(_:)), "g", tag: Int(NSFindPanelAction.next.rawValue)),
            item("Find Previous", #selector(MainWindowController.findInTranscript(_:)), "g", [.command, .shift], tag: Int(NSFindPanelAction.previous.rawValue)),
            item("Use Selection for Find", #selector(MainWindowController.findInTranscript(_:)), "e", tag: Int(NSFindPanelAction.setFindString.rawValue)),
            .separator(),
            item("Search Chats", #selector(MainWindowController.searchChats(_:)), "f", [.command, .shift]),
        ])
        let edit = menu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(), find,
        ])
        let view = menu("View", [
            item("Code", #selector(MainWindowController.showCode(_:)), "1"),
            item("Tasks", #selector(MainWindowController.showTasks(_:)), "2"),
            .separator(),
            item("Hide Sidebar", #selector(MainWindowController.toggleSidebar(_:)), "s", [.command, .control]),
            item("Hide Inspector", #selector(MainWindowController.toggleInspector(_:)), "i", [.command, .control]),
            .separator(),
            // The Mac's pane keys (ChatPaneCommands): ⌥⌘D, ⇧⌥⌘D, ⌥⌘W, ⌃⌥⌘F, ⌥⌘] and ⌥⌘[.
            item("Split Chat Right…", #selector(MainWindowController.splitChatRight(_:)), "d", [.command, .option]),
            item("Split Chat Below…", #selector(MainWindowController.splitChatBelow(_:)), "d", [.command, .option, .shift]),
            item("Close Split Chat", #selector(MainWindowController.closeChatPane(_:)), "w", [.command, .option]),
            item("Maximize Pane", #selector(MainWindowController.toggleMaximizedPane(_:)), "f", [.command, .option, .control]),
            item("Next Pane", #selector(MainWindowController.nextPane(_:)), "]", [.command, .option]),
            item("Previous Pane", #selector(MainWindowController.previousPane(_:)), "[", [.command, .option]),
            .separator(),
            item("Zoom In", #selector(MainWindowController.zoomIn(_:)), "+"),
            hidden(item("Zoom In", #selector(MainWindowController.zoomIn(_:)), "=")),
            item("Zoom Out", #selector(MainWindowController.zoomOut(_:)), "-"),
            item("Actual Size", #selector(MainWindowController.actualSize(_:)), "0"),
            .separator(),
            // The Mac's Appearance: follow macOS, or pin Light or Dark.
            menu("Appearance", Appearance.Mode.allCases.enumerated().map { index, mode in
                item(mode.title, #selector(MainWindowController.chooseAppearance(_:)), tag: index)
            }),
            item("Glass Effects", #selector(MainWindowController.toggleGlass(_:))),
            item("Seasonal Touches", #selector(MainWindowController.toggleSeasonal(_:))),
            menu("Season", ChatSeasonChoice.allCases.enumerated().map { index, choice in
                item(choice.title, #selector(MainWindowController.chooseSeason(_:)), tag: index)
            }),
            item("Sky Effects", #selector(MainWindowController.toggleSky(_:))),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        let chat = menu("Chat", [
            item("Stop", #selector(MainWindowController.stopChat(_:)), "."),
            .separator(),
            item("Allow Once", #selector(MainWindowController.allowOnce(_:)), "y"),
            item("Deny", #selector(MainWindowController.deny(_:)), "d"),
            .separator(),
            item("Show on Tasks Board", #selector(MainWindowController.toggleBoard(_:))),
            .separator(),
            item("Next Chat", #selector(MainWindowController.nextChat(_:)), "\t", .control),
            item("Previous Chat", #selector(MainWindowController.previousChat(_:)), "\t", [.control, .shift]),
        ])
        let window = menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        let helpItem = item(name + " Help", #selector(showHelp(_:)), "?")
        helpItem.target = self
        let help = menu("Help", [helpItem])
        NSApp.windowsMenu = window.submenu
        NSApp.helpMenu = help.submenu

        let bar = NSMenu()
        [app, file, edit, view, chat, window, help].forEach(bar.addItem)
        return bar
    }
}
