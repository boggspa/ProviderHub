import AppKit
import SwiftUI

// The menu bar's File menu: New Chat, New Window, New Project, Open Check Report, then the ways
// into Settings by job (Preferences, Setup Models, Model Usage). AppDelegate
// builds the menu and routes each item; this file holds what is new behind
// them: extra Code windows and the New Project sheet.
//
// An extra Code window is a second client of the same Chat Host. It has its
// own ChatModel, attached to the Host's socket like the Mac Remote and the
// companion are, so it lists the same chats and can show a different one,
// while runs, approvals and scheduled messages stay in the Host. Closing it
// detaches; nothing it started stops. Its switch and its Settings entries
// open the other parts in the main window.

enum HubFileMenu {
    struct Item: Equatable {
        let title: String
        let action: Selector
        let key: String
        var modifiers: NSEvent.ModifierFlags = .command
    }

    /// The menu's sections, in order; a separator goes between each.
    static let sections: [[Item]] = [
        [
            Item(title: "New Chat", action: #selector(AppDelegate.newChatFromMenu), key: "n"),
            Item(title: "New Window", action: #selector(AppDelegate.newCodeWindow), key: "n", modifiers: [.command, .shift]),
        ],
        [
            Item(title: "New Project…", action: #selector(AppDelegate.newProjectFromMenu), key: ""),
            Item(title: "Open Check Report…", action: #selector(AppDelegate.openCheckReport), key: ""),
        ],
        [
            Item(title: "Preferences…", action: #selector(AppDelegate.showPreferences), key: ""),
            Item(title: "Setup Models…", action: #selector(AppDelegate.showWindow), key: ""),
            Item(title: "Model Usage…", action: #selector(AppDelegate.showModelUsage), key: ""),
        ],
    ]

    @MainActor static func menu(target: AnyObject) -> NSMenu {
        let menu = NSMenu(title: "File")
        for (index, section) in sections.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for item in section {
                let entry = NSMenuItem(title: item.title, action: item.action, keyEquivalent: item.key)
                entry.keyEquivalentModifierMask = item.modifiers
                entry.target = target
                menu.addItem(entry)
            }
        }
        return menu
    }
}

/// Asks Code's part of the main window to show the New Project sheet. Code
/// carries the sheet from the moment it is installed, so the request works
/// whether or not Code has shown yet.
@MainActor
final class HubProjectRequest: ObservableObject {
    @Published var showing = false
}

struct HubNewProjectSheet: ViewModifier {
    @ObservedObject var request: HubProjectRequest
    let model: ChatModel

    func body(content: Content) -> some View {
        content.sheet(isPresented: $request.showing) {
            ChatProjectSheet(save: model.createProject)
        }
    }
}

/// One extra Code window and the ChatModel behind it.
@MainActor
final class HubCodeWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let model: ChatModel
    private let tabs: HubWindowTabs
    var onClose: ((HubCodeWindowController) -> Void)?

    /// - Parameters:
    ///   - route: opens Tasks, Lanes or Settings in the main window, from this
    ///     window's switch or its Settings entries.
    init(hub: BridgeModel, tasks: ChatTasksModel?, settings: HubSettingsNavigation,
         cascadeFrom: NSWindow?, route: @escaping (HubWindowTab) -> Void,
         attention: @escaping @MainActor () -> Void) {
        model = ChatModel(bridge: hub)
        // Its own switch state, kept apart from the main window's remembered
        // part; it always shows Code and hands the other parts over.
        tabs = HubWindowTabs(defaults: UserDefaults(suiteName: "ProviderHub.extraCodeWindow") ?? .standard)
        tabs.select(.code)
        window = HubWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 700),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        super.init()
        tabs.onSelect = { [weak self] tab in
            guard tab != .code else { return }
            route(tab)
            DispatchQueue.main.async { self?.tabs.select(.code) }
        }
        let context = HubWindowContext(tabs: tabs, hub: hub, tasks: tasks, settings: settings, attention: attention)
        window.title = hubName; window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 720, height: 536)
        let host = NSHostingView(rootView: ChatWindow(model: model).environment(\.hubWindow, context))
        host.sizingOptions = []
        window.contentView = host
        applyWindowStyle()
        if let cascadeFrom {
            window.setFrame(cascadeFrom.frame, display: false)
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: cascadeFrom.frame.minX, y: cascadeFrom.frame.maxY)))
        } else {
            window.center()
        }
    }

    func show() {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        Task { await model.start() }
    }

    func applyWindowStyle() {
        let glass = HubTheme.WindowStyle.mode == .glass
        window.isOpaque = !glass
        window.backgroundColor = glass ? .clear : .windowBackgroundColor
    }

    /// Leave the Host and its work running; only this client goes.
    func detach() { model.detach() }

    func windowWillClose(_ notification: Notification) {
        detach()
        onClose?(self)
    }
}
