import CryptoKit
import Foundation
import Network
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The remote against the real Python host: a RemoteServer on loopback that
/// approves the pairing, as a person would after comparing codes.
final class WireTests: XCTestCase {
    func testPairsAsAMacRemoteAndRoundTripsASend() throws {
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
        try host.run()
        defer { host.terminate(); host.waitUntilExit() }

        let lines = Lines(output.fileHandleForReading)
        let pairing = try XCTUnwrap(lines.next(timeout: 60), "the host printed no pairing text")

        let suite = "ProviderHubRemoteMacTests.wire." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let model = RemoteModel(transport: ChannelTransport(), preferences: UserDefaults(suiteName: suite)!)
        XCTAssertNil(model.connect(text: pairing))
        XCTAssertTrue(wait(until: { model.isConnected && model.selectionBound }), "never connected: \(model.status)")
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

/// RemoteConnection's channel over loopback TCP, with an identity held in
/// memory: the test never reads or writes the login Keychain. Commands are
/// encoded field for field as RemoteConnection encodes them.
private final class ChannelTransport: RemoteTransport {
    var onMessage: (([String: Any]) -> Void)?
    var onStatus: ((String, String?) -> Void)?
    var onState: ((String) -> Void)?
    private let queue = DispatchQueue(label: "remote-wire-test")
    private let identity = Curve25519.Signing.PrivateKey()
    private var connection: NWConnection?
    private var channel: RemoteChannel?
    private var buffer = Data()

    func connect(text: String) {
        queue.async {
            guard let bootstrap = try? RemoteBootstrap.decodePairingText(text), let port = NWEndpoint.Port(rawValue: bootstrap.port) else {
                self.onStatus?("Connection failed", nil); return
            }
            let channel = RemoteChannel(bootstrap: bootstrap, identity: self.identity, deviceName: "Wire Test Mac", role: "mac-remote")
            let connection = NWConnection(host: .init(bootstrap.host), port: port, using: .tcp)
            self.channel = channel
            self.connection = connection
            channel.emit = { frame in
                var data = try JSONSerialization.data(withJSONObject: frame)
                data.append(10)
                connection.send(content: data, completion: .contentProcessed { _ in })
            }
            channel.onMessage = { [weak self] in self?.onMessage?($0) }
            connection.stateUpdateHandler = { [weak self] state in
                self?.onState?(String(describing: state))
                if case .ready = state {
                    do { try channel.start(); self?.read() } catch { self?.onStatus?("Handshake failed", nil) }
                }
            }
            self.onStatus?("Connecting…", nil)
            connection.start(queue: self.queue)
        }
    }

    private func read() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            while let end = self.buffer.firstIndex(of: 10) {
                let line = self.buffer.prefix(upTo: end)
                self.buffer.removeSubrange(...end)
                do {
                    guard let frame = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    try self.channel?.receive(frame)
                } catch { self.onStatus?("Secure connection rejected: \(error)", nil); return }
                self.onStatus?(self.channel?.established == true ? "Connected" : "Compare code and approve on your Mac", self.channel?.confirmCode)
            }
            if done || error != nil { self.onStatus?("Disconnected", nil) } else { self.read() }
        }
    }

    func send(_ command: RemoteCommand) {
        queue.async {
            var params: [String: Any] = ["requestId": command.requestId]
            if let value = command.chat { params["chat"] = value }
            if let value = command.text { params["text"] = value }
            if let value = command.approvalId { params["approvalId"] = value }
            if let value = command.allow { params["allow"] = value }
            if let value = command.questionId { params["questionId"] = value }
            if let value = command.answers { params["answers"] = value }
            if let value = command.dismiss { params["dismiss"] = value }
            if let value = command.action { params["action"] = value }
            if let value = command.arguments, let data = try? JSONEncoder().encode(value) {
                params["arguments"] = try? JSONSerialization.jsonObject(with: data)
            }
            if let mentions = command.mentions {
                params["mentions"] = mentions.map { ["id": $0.id, "name": $0.name, "route": $0.route, "start": $0.start, "length": $0.length] }
            }
            do { try self.channel?.send(method: command.method, params: params) } catch { self.onStatus?("Command failed: \(error)", nil) }
        }
    }

    func snapshot() { queue.async { try? self.channel?.send(method: "session.resume", params: ["afterCursor": -1]) } }
    func disconnect() { queue.async { self.connection?.cancel(); self.channel = nil; self.onStatus?("Disconnected", nil) } }
}
