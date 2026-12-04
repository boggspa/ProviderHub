import SwiftUI

/// The companion keeps drafts and pending requests on the model for their own
/// host. A late reply from the previous connection cannot bind the next chat.
@MainActor final class CompanionConnections: ObservableObject {
    let directory: SavedComputers
    @Published private(set) var model: CompanionModel
    @Published private(set) var selected: SavedComputer?
    private var sessions: [UUID: CompanionModel] = [:]

    init(directory: SavedComputers = .shared) {
        self.directory = directory
        let last = UserDefaults.standard.string(forKey: "companion.lastComputer")
        let first = directory.computers.first { $0.id.uuidString == last } ?? directory.computers.first
        selected = first
        if let first {
            let initial = CompanionModel(preferences: directory.preferences(for: first))
            model = initial; sessions[first.id] = initial
        } else { model = CompanionModel() }
    }

    func open(_ computer: SavedComputer) {
        let adoptInitial = selected == nil && (try? RemoteBootstrap.decodePairingText(model.pairingText))?.macIdentityPubKey == computer.pairing.macIdentityPubKey
        if selected?.id != computer.id && !adoptInitial { model.disconnect() }
        let prefs = directory.preferences(for: computer)
        let next = sessions[computer.id] ?? (adoptInitial ? model : CompanionModel(preferences: prefs))
        sessions[computer.id] = next
        model = next; selected = computer
        UserDefaults.standard.set(computer.id.uuidString, forKey: "companion.lastComputer")
        let text = prefs.string(forKey: "remote-bootstrap") ?? computer.pairing.pairingText
        if !next.isConnected || next.pairingText != text { next.connect(scannedCode: text) }
    }

    func forget(_ computer: SavedComputer) {
        sessions.removeValue(forKey: computer.id)?.disconnect()
        directory.remove(computer.id)
        if selected?.id == computer.id {
            if let next = directory.computers.first { open(next) }
            else {
                model.disconnect(); selected = nil
                UserDefaults.standard.removeObject(forKey: "remote-bootstrap")
                UserDefaults.standard.removeObject(forKey: "companion.lastComputer")
                model = CompanionModel()
            }
        }
    }
}

@MainActor public struct CompanionClientView: View {
    @StateObject private var connections = CompanionConnections()
    @State private var choosing = false
    public init() {}
    public var body: some View {
        CompanionView(model: connections.model, computerName: connections.selected?.name, openComputers: { choosing = true })
            .id(ObjectIdentifier(connections.model))
            .sheet(isPresented: $choosing) { ComputerList(connections: connections, directory: connections.directory) }
    }
}

private struct ComputerList: View {
    @ObservedObject var connections: CompanionConnections
    @ObservedObject var directory: SavedComputers
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var pairing = ""
    @State private var query = ""
    @State private var error = ""
    @State private var removal: SavedComputer?

    var body: some View {
        NavigationStack {
            Form {
                Section("Run commands on") {
                    ForEach(directory.computers.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { host in
                        HStack {
                            Button { connections.open(host); dismiss() } label: {
                                Label(host.name, systemImage: connections.selected?.id == host.id ? "checkmark" : "desktopcomputer")
                            }
                            Spacer()
                            Button { removal = host } label: { Image(systemName: "minus.circle") }
                                .accessibilityLabel("Forget " + host.name)
                        }.buttonStyle(.borderless)
                    }
                }
                Section("Add a computer") {
                    TextField("Computer name", text: $name)
                    TextField("Pairing text from the host’s Devices settings", text: $pairing, axis: .vertical)
                    Button("Save and connect") {
                        do { connections.open(try directory.add(name: name, pairingText: pairing)); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || pairing.isEmpty)
                    if !error.isEmpty { Text(error).foregroundStyle(.red) }
                }
            }.searchable(text: $query, prompt: "Search computers").navigationTitle("Computers")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }.confirmationDialog("Forget this saved computer?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } })) {
            Button("Forget", role: .destructive) { if let removal { connections.forget(removal) } }
        }
    }
}
