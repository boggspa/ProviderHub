import Foundation
import Combine

/// These records contain the host's public pairing bootstrap. Device private
/// keys and the host's decision to trust this device stay in the existing handshake.
public struct SavedComputer: Codable, Identifiable, Equatable {
    public let id: UUID
    public var name: String
    public var pairing: RemoteBootstrap
}

public final class SavedComputers: ObservableObject {
    public static let shared = SavedComputers()
    @Published public private(set) var computers: [SavedComputer]
    private let defaults: UserDefaults
    private let key = "providerHub.savedComputers.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        computers = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([SavedComputer].self, from: $0) } ?? []
        if defaults.object(forKey: key) == nil, let old = defaults.string(forKey: "remote-bootstrap"),
           let pairing = try? RemoteBootstrap.decodePairingText(old) {
            computers = [SavedComputer(id: UUID(), name: pairing.host, pairing: pairing)]
            save()
        }
    }

    @discardableResult
    public func add(name: String, pairingText: String) throws -> SavedComputer {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 100, !name.contains(where: { $0.isNewline }) else {
            throw NSError(domain: "ProviderHub.Computers", code: 1, userInfo: [NSLocalizedDescriptionKey: "Enter a computer name of up to 100 characters."])
        }
        let pairing = try RemoteBootstrap.decodePairingText(pairingText)
        if let i = computers.firstIndex(where: { $0.pairing.macIdentityPubKey == pairing.macIdentityPubKey }) {
            computers[i].name = name
            computers[i].pairing = pairing
            save()
            return computers[i]
        }
        let new = SavedComputer(id: UUID(), name: name, pairing: pairing)
        computers.append(new)
        save()
        return new
    }

    public func remove(_ id: UUID) {
        guard let computer = computers.first(where: { $0.id == id }) else { return }
        computers.removeAll { $0.id == id }
        if let text = defaults.string(forKey: "remote-bootstrap"),
           (try? RemoteBootstrap.decodePairingText(text))?.macIdentityPubKey == computer.pairing.macIdentityPubKey {
            defaults.removeObject(forKey: "remote-bootstrap")
            defaults.removeObject(forKey: "remote-reached")
        }
        defaults.removePersistentDomain(forName: suiteName(id))
        save()
    }

    /// Isolate reconnect state for each computer and retain alternate addresses
    /// learned over an authenticated connection to the same pinned host.
    public func preferences(for computer: SavedComputer) -> UserDefaults {
        let suite = suiteName(computer.id)
        let prefs = UserDefaults(suiteName: suite)!
        let bootstrap = computer.pairing.pairingText
        if prefs.string(forKey: "configured-bootstrap") != bootstrap {
            prefs.set(bootstrap, forKey: "remote-bootstrap")
            prefs.set(bootstrap, forKey: "configured-bootstrap")
        }
        return prefs
    }

    private func suiteName(_ id: UUID) -> String { (Bundle.main.bundleIdentifier ?? "ProviderHub") + ".computer." + id.uuidString }

    private func save() {
        if let data = try? JSONEncoder().encode(computers) { defaults.set(data, forKey: key) }
    }
}

public enum RemoteWorkspaceChoice {
    public static let noFolder = "providerhub:no-folder"

    public static func name(_ path: String) -> String {
        path == noFolder ? "No Folder" : (path as NSString).lastPathComponent
    }

    public static func matches(_ row: RemoteValue, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || ["name", "path", "environment"].contains { row[$0].text.localizedCaseInsensitiveContains(query) }
    }

    public static func label(_ row: RemoteValue) -> String {
        let environment = row["environment"].text
        return row["name"].text + (environment.isEmpty ? "" : " · " + environment)
    }
}
