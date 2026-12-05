import CryptoKit
import Foundation
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The remote against the real Python host: a RemoteServer on two loopback
/// addresses, as a Mac listens on its LAN and Tailscale addresses, that
/// approves the pairing as a person would after comparing codes.
final class WireTests: XCTestCase {
    func testPairsAsAMacRemoteOverEveryAddressAndRoundTripsASend() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let repository = tests.deletingLastPathComponent().deletingLastPathComponent()
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        guard let uv = (path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"])
            .map({ URL(fileURLWithPath: $0).appendingPathComponent("uv") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw XCTSkip("The wire test runs the Python host with uv, which is not installed")
        }
        let host = Process()
        host.executableURL = uv
        host.arguments = ["run", "--project", repository.path, "python", tests.appendingPathComponent("remote_peer.py").path]
        host.currentDirectoryURL = repository
        let output = Pipe()
        host.standardOutput = output
        // The host leaves when this pipe closes, so a test process that dies
        // cannot leave it running, holding `swift test` open on its output.
        host.standardInput = Pipe()
        try host.run()
        defer { host.terminate(); host.waitUntilExit() }

        let lines = Lines(output.fileHandleForReading)
        let pairing = try XCTUnwrap(lines.next(timeout: 60), "the host printed no pairing text")
        let bootstrap = try RemoteBootstrap.decodePairingText(pairing)
        XCTAssertEqual(bootstrap.addresses, ["127.0.0.1", "::1"])

        let suite = "ProviderHubRemoteMacTests.wire." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        // The app's own connection, with an identity held in memory: the test
        // never reads or writes the login Keychain.
        let connection = RemoteConnection(identity: Curve25519.Signing.PrivateKey())
        connection.deviceRole = "mac-remote"
        connection.deviceNameOverride = "Wire Test Mac"
        let model = RemoteModel(transport: connection, preferences: UserDefaults(suiteName: suite)!)
        XCTAssertNil(model.connect(text: pairing))
        XCTAssertTrue(wait(until: { model.isConnected && model.selectionBound }), "never connected: \(model.status)")
        // Both addresses answer; the Mac's first is dialled 300 ms ahead and wins.
        XCTAssertEqual(model.address, "127.0.0.1")
        XCTAssertNotNil(model.confirmCode)
        XCTAssertEqual(model.store.chats.first?.title, "Wire chat")
        XCTAssertTrue(model.store.visibleEntries.contains { $0.text == "Cross-language transcript" })

        // The host recorded this device as a Mac remote, by the name it gave.
        let paired = try XCTUnwrap(lines.next(timeout: 10), "the host never reported the pairing")
        let device = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(paired.utf8)) as? [String: Any])["paired"] as? [String: Any]
        XCTAssertEqual(device?["kind"] as? String, "mac-remote")
        XCTAssertEqual(device?["label"] as? String, "Wire Test Mac")

        model.setDraft("Hello from Big Sur")
        XCTAssertTrue(model.canSend)
        model.sendDraft()
        XCTAssertTrue(wait(until: { model.draft.isEmpty }), "the Mac never accepted the send")
        XCTAssertTrue(wait(until: { model.store.visibleEntries.contains { $0.text == "Echo: Hello from Big Sur" } }), "no reply arrived")

        let second = try XCTUnwrap(model.store.chats.first { $0.title == "Second chat" })
        let pane = try XCTUnwrap(model.openPane(chat: second.id))
        XCTAssertTrue(wait(until: { pane.selectionBound && pane.store.visibleEntries.contains { $0.text == "Split transcript" } }, timeout: 5),
                      "split failed to bind: \(pane.status), local \(pane.selectedChatID ?? "none"), host \(pane.store.selectedID ?? "none")")
        XCTAssertEqual(model.selectedChat?.title, "Wire chat")
        pane.setDraft("Hello from the split")
        pane.sendDraft()
        XCTAssertTrue(wait(until: { pane.draft.isEmpty && pane.store.visibleEntries.contains { $0.text == "Echo: Hello from the split" } }, timeout: 5))
        XCTAssertFalse(model.store.visibleEntries.contains { $0.text == "Echo: Hello from the split" })

        model.disconnect()
        XCTAssertTrue(wait(until: { model.address == nil }), "a disconnected remote still names an address")
        model.wake()
        XCTAssertTrue(wait(until: { pane.isConnected && pane.selectionBound }, timeout: 5), "the split did not recover after reconnecting")
        model.closePane(pane)
        model.disconnect()
        XCTAssertTrue(wait(until: { model.address == nil }))

        // A pairing from before the Mac listened on several addresses still
        // connects, and the Mac's snapshot teaches it the rest.
        var single = bootstrap
        single.hosts = nil
        XCTAssertNil(model.connect(text: single.pairingText))
        XCTAssertTrue(wait(until: { model.isConnected }), "the single-address pairing never connected: \(model.status)")
        XCTAssertTrue(wait(until: { (try? RemoteBootstrap.decodePairingText(model.pairingText))?.addresses == ["127.0.0.1", "::1"] }),
                      "the Mac's addresses were not learned: \(model.pairingText)")
        let saved = try XCTUnwrap(UserDefaults(suiteName: suite)?.string(forKey: RemoteModel.pairingKey))
        XCTAssertEqual(try RemoteBootstrap.decodePairingText(saved).addresses, ["127.0.0.1", "::1"])
        model.disconnect()
    }

    /// Spins the main run loop, where the model takes its events, until the
    /// condition holds or the time is up.
    private func wait(until condition: () -> Bool, timeout: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return true
    }
}

/// The host's stdout, a line at a time, read off the main thread.
private final class Lines {
    private var lines: [String] = []
    private let lock = NSCondition()

    init(_ handle: FileHandle) {
        Thread.detachNewThread { [weak self] in
            var buffer = Data()
            while let byte = try? handle.read(upToCount: 1), !byte.isEmpty {
                if byte[0] == 10 {
                    self?.lock.lock()
                    self?.lines.append(String(decoding: buffer, as: UTF8.self))
                    self?.lock.signal()
                    self?.lock.unlock()
                    buffer.removeAll()
                } else { buffer.append(byte) }
            }
        }
    }

    func next(timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        lock.lock()
        defer { lock.unlock() }
        while lines.isEmpty { guard lock.wait(until: deadline) else { return nil } }
        return lines.removeFirst()
    }
}
