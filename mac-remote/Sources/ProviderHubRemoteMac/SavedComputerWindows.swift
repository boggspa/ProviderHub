import AppKit
import ProviderHubRemoteCore

/// Shared by the standalone Remote app and the host's environment picker.
/// Each peer owns its window, drafts, requests, selection and connection.
@MainActor public enum SavedComputerWindows {
    private struct Session {
        let model: RemoteModel
        let controller: MainWindowController
    }
    private static var sessions: [UUID: Session] = [:]
    public static func open(_ computer: SavedComputer, directory: SavedComputers = .shared, localWindow: NSWindow? = nil) {
        let prefs = directory.preferences(for: computer)
        let session: Session
        if let cached = sessions[computer.id] { session = cached }
        else {
            let model = RemoteModel(preferences: prefs, deviceName: Host.current().localizedName ?? "Mac")
            let controller = MainWindowController(model: model, preferences: prefs)
            controller.onRemoteClose = { [weak model] in model?.disconnect() }
            session = Session(model: model, controller: controller)
            sessions[computer.id] = session
        }
        session.controller.computerName = computer.name
        if let localWindow { session.controller.localComputerWindow = localWindow }
        session.controller.showWindow(nil)
        session.controller.window?.makeKeyAndOrderFront(nil)
        let text = prefs.string(forKey: "remote-bootstrap") ?? computer.pairing.pairingText
        if !session.model.isConnected || session.model.pairingText != text { _ = session.model.connect(text: text) }
    }

    public static func forget(_ computer: SavedComputer, directory: SavedComputers = .shared) {
        if let session = sessions.removeValue(forKey: computer.id) {
            session.model.forget()
            session.controller.close()
        }
        directory.remove(computer.id)
    }

    @discardableResult public static func addComputer(directory: SavedComputers = .shared) -> SavedComputer? {
        let alert = NSAlert()
        alert.messageText = "Add a computer"
        alert.informativeText = "On the other Mac, open Provider Hub → Settings → Devices and copy its pairing text. Compare the six-digit code on both Macs when connecting."
        let name = NSTextField(); name.placeholderString = "Computer name"
        let code = NSTextField(); code.placeholderString = "Pairing text"
        for field in [name, code] { field.widthAnchor.constraint(equalToConstant: 320).isActive = true }
        let form = NSStackView(views: [name, code]); form.orientation = .vertical; form.spacing = 8
        form.frame.size = form.fittingSize
        alert.accessoryView = form
        alert.addButton(withTitle: "Save and connect"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = name
        while alert.runModal() == .alertFirstButtonReturn {
            do { return try directory.add(name: name.stringValue, pairingText: code.stringValue) }
            catch { alert.informativeText = error.localizedDescription }
        }
        return nil
    }

    public static func manage(directory: SavedComputers = .shared, localWindow: NSWindow? = nil) {
        if directory.computers.isEmpty {
            if let added = addComputer(directory: directory) { open(added, directory: directory, localWindow: localWindow) }
            return
        }
        let alert = NSAlert()
        alert.messageText = "Computers"
        alert.informativeText = "Chats and commands run on the computer you select."
        let list = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 28), pullsDown: false)
        let computers = directory.computers
        if localWindow != nil { list.addItem(withTitle: "This Computer") }
        for computer in computers { list.addItem(withTitle: computer.name); list.lastItem?.toolTip = computer.pairing.host }
        alert.accessoryView = list
        for title in ["Connect", "Add computer…", "Forget…", "Cancel"] { alert.addButton(withTitle: title) }
        let response = alert.runModal()
        let index = list.indexOfSelectedItem - (localWindow == nil ? 0 : 1)
        let computer = computers.indices.contains(index) ? computers[index] : nil
        if response == .alertFirstButtonReturn {
            if let computer { open(computer, directory: directory, localWindow: localWindow) }
            else { localWindow?.makeKeyAndOrderFront(nil) }
        }
        else if response == .alertSecondButtonReturn {
            if let added = addComputer(directory: directory) { open(added, directory: directory, localWindow: localWindow) }
        } else if response == .alertThirdButtonReturn, let computer {
            let check = NSAlert()
            check.messageText = "Forget \(computer.name)?"
            check.informativeText = "This removes its saved connection from this app. Its chats stay on the remote computer."
            check.addButton(withTitle: "Forget"); check.addButton(withTitle: "Cancel")
            if check.runModal() == .alertFirstButtonReturn { forget(computer, directory: directory) }
        }
    }
}
