import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

final class EnvironmentTests: XCTestCase {
    private func pairing(host: String, byte: UInt8) -> String {
        let key = Data(repeating: byte, count: 32).base64EncodedString()
        let object: [String: Any] = ["host": host, "port": 8765, "sessionId": "test-peer", "macIdentityPubKey": key]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    func testComputersSharingAnAddressKeepDifferentStateAndPinnedKeys() throws {
        let domain = "test.environments." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        prefs.set(pairing(host: "127.0.0.1", byte: 1), forKey: "remote-bootstrap")
        let directory = SavedComputers(defaults: prefs)
        let first = try XCTUnwrap(directory.computers.first)
        let second = try directory.add(name: "Studio", pairingText: pairing(host: "127.0.0.1", byte: 2))
        defer { directory.remove(first.id); directory.remove(second.id) }
        XCTAssertNotEqual(first.id, second.id)
        let pa = directory.preferences(for: first)
        pa.set("belongs to A", forKey: "testDraft")
        XCTAssertNil(directory.preferences(for: second).string(forKey: "testDraft"))
        let updated = try directory.add(name: "Mini", pairingText: pairing(host: "192.168.1.8", byte: 1))
        XCTAssertEqual(updated.id, first.id)
        XCTAssertEqual(directory.preferences(for: updated).string(forKey: "testDraft"), "belongs to A")
        XCTAssertEqual(SavedComputers(defaults: prefs).computers.map(\.name), ["Mini", "Studio"])
        XCTAssertThrowsError(try directory.add(name: "Bad", pairingText: "not a pairing"))
        XCTAssertThrowsError(try directory.add(name: "Public", pairingText: pairing(host: "8.8.8.8", byte: 1)))
        directory.remove(first.id)
        XCTAssertNil(prefs.string(forKey: "remote-bootstrap"))
        XCTAssertEqual(SavedComputers(defaults: prefs).computers.map(\.id), [second.id])
    }

    func testFolderSearchIncludesHostEnvironmentAndFullPath() {
        let row: RemoteValue = .object(["name": .string("App"), "path": .string("/Volumes/Share/App"), "environment": .string("Studio files")])
        XCTAssertTrue(RemoteWorkspaceChoice.matches(row, query: "studio"))
        XCTAssertTrue(RemoteWorkspaceChoice.matches(row, query: "/share/"))
        XCTAssertFalse(RemoteWorkspaceChoice.matches(row, query: "absent"))
        XCTAssertEqual(RemoteWorkspaceChoice.name(RemoteWorkspaceChoice.noFolder), "No Folder")
    }
}
