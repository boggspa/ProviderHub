import Foundation
import Network
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// A Mac listens on several addresses (LAN and Tailscale). A pairing names
/// them all, the client dials them in a staggered race, keeps the first that
/// answers and tries it first next time.
final class AddressTests: XCTestCase {
    func testAPairingNamesEveryAddressOrTheOneOfAnOlderMac() throws {
        let old = try RemoteBootstrap.decodePairingText(pairing(host: "100.101.102.103"))
        XCTAssertNil(old.hosts)
        XCTAssertEqual(old.addresses, ["100.101.102.103"])
        let new = try RemoteBootstrap.decodePairingText(pairing(host: "100.101.102.103", hosts: ["100.101.102.103", "192.168.0.147", "192.168.0.139"]))
        XCTAssertEqual(new.host, "100.101.102.103")
        XCTAssertEqual(new.addresses, ["100.101.102.103", "192.168.0.147", "192.168.0.139"])
        // A host the list leaves out is still tried, last.
        XCTAssertEqual(try RemoteBootstrap.decodePairingText(pairing(host: "10.0.0.2", hosts: ["192.168.0.147"])).addresses,
                       ["192.168.0.147", "10.0.0.2"])
        // What the clients save reads back as the same pairing.
        XCTAssertEqual(try RemoteBootstrap.decodePairingText(new.pairingText), new)
        XCTAssertEqual(try RemoteBootstrap.decodePairingText(old.pairingText), old)
        XCTAssertFalse(new.pairingText.contains("\\/"))
    }

    func testEveryAddressMustBeAPrivateOne() throws {
        for hosts in [["192.168.0.147", "8.8.8.8"], ["100.101.102.103", "fe80::1"], ["10.0.0.2", "mac.local"], ["192.168.0.147", ""],
                      ["fd7a:115c:a1e0::1", "fd00::1"]] {
            XCTAssertThrowsError(try RemoteBootstrap.decodePairingText(pairing(host: "192.168.0.147", hosts: hosts)), "\(hosts)") {
                XCTAssertEqual($0 as? RemotePairingError, .privateNetworkRequired)
            }
        }
        // A public host is refused even beside a private list.
        XCTAssertThrowsError(try RemoteBootstrap.decodePairingText(pairing(host: "8.8.8.8", hosts: ["192.168.0.147"])))
        // A Mac lists a few addresses at most.
        XCTAssertThrowsError(try RemoteBootstrap.decodePairingText(pairing(host: "10.0.0.1", hosts: (1...9).map { "10.0.0.\($0)" })))
        XCTAssertNoThrow(try RemoteBootstrap.decodePairingText(pairing(host: "10.0.0.1", hosts: (1...8).map { "10.0.0.\($0)" })))
        XCTAssertNoThrow(try RemoteBootstrap.decodePairingText(pairing(host: "fd7a:115c:a1e0::1", hosts: ["fd7a:115c:a1e0::1", "127.0.0.1", "::1"])))
    }

    func testTheLastGoodAddressGoesFirstAndTheMacsListReplacesTheOld() throws {
        let paired = try RemoteBootstrap.decodePairingText(pairing(host: "100.101.102.103", hosts: ["100.101.102.103", "192.168.0.147"]))
        let preferred = paired.preferring("192.168.0.147")
        XCTAssertEqual(preferred.addresses, ["192.168.0.147", "100.101.102.103"])
        XCTAssertEqual(preferred.host, "192.168.0.147")
        XCTAssertEqual(paired.preferring("100.101.102.103"), paired, "the first address is already preferred")
        let old = try RemoteBootstrap.decodePairingText(pairing(host: "100.101.102.103"))
        XCTAssertEqual(old.preferring("100.101.102.103"), old, "an older pairing is not rewritten for nothing")
        // The Mac's own order, with the address in use first...
        let learned = try XCTUnwrap(old.learning(["192.168.0.147", "100.101.102.103", "192.168.0.139"], inUse: "100.101.102.103"))
        XCTAssertEqual(learned.addresses, ["100.101.102.103", "192.168.0.147", "192.168.0.139"])
        XCTAssertTrue(learned.isSameMac(as: old))
        // ...or the Mac's order alone when the one in use is no longer on it.
        XCTAssertEqual(old.learning(["192.168.0.147"], inUse: "100.101.102.103")?.addresses, ["192.168.0.147"])
        XCTAssertEqual(old.learning(["192.168.0.147", "192.168.0.139"], inUse: nil)?.host, "192.168.0.147")
        // A list no pairing could hold is ignored.
        XCTAssertNil(old.learning([], inUse: nil))
        XCTAssertNil(old.learning(["192.168.0.147", "8.8.8.8"], inUse: "192.168.0.147"))
        var other = old
        other.macIdentityPubKey = Data(repeating: 9, count: 32).base64EncodedString()
        XCTAssertFalse(other.isSameMac(as: old))
    }

    @MainActor
    func testTheCompanionSavesWhatItLearnsAboutTheSameMacOnly() throws {
        final class Transport: CompanionTransport {
            func connect(text: String) {}
            func disconnect() {}
            func snapshot() {}
            func send(_ command: RemoteCommand) {}
        }
        let suite = "companion-address-test-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = CompanionModel(preferences: preferences, transport: Transport())
        XCTAssertNil(model.addressSummary)
        let saved = pairing(host: "100.101.102.103")
        model.connect(scannedCode: saved)
        XCTAssertEqual(model.addressSummary, "100.101.102.103")
        let learned = try XCTUnwrap(RemoteBootstrap.decodePairingText(saved).learning(["100.101.102.103", "192.168.0.147"], inUse: "100.101.102.103"))
        model.keep(pairing: learned.pairingText)
        XCTAssertEqual(preferences.string(forKey: "remote-bootstrap"), learned.pairingText)
        XCTAssertEqual(model.pairingText, learned.pairingText)
        XCTAssertEqual(model.addressSummary, "100.101.102.103, 192.168.0.147")
        // An unsaved edit in the pairing field stays as it is.
        model.pairingText = "unsaved edit"
        let preferred = learned.preferring("192.168.0.147")
        model.keep(pairing: preferred.pairingText)
        XCTAssertEqual(preferences.string(forKey: "remote-bootstrap"), preferred.pairingText)
        XCTAssertEqual(model.pairingText, "unsaved edit")
        // Another Mac's pairing, late from an old connection, is not saved.
        model.keep(pairing: pairing(host: "192.168.0.9", key: Data(repeating: 9, count: 32).base64EncodedString()))
        XCTAssertEqual(preferences.string(forKey: "remote-bootstrap"), preferred.pairingText)
    }

    /// Nothing listens on ::1 at the accepting listener's port, so the first
    /// address refuses at once and the next one wins. The handshake starts on
    /// the winner.
    func testTheRaceSkipsAnAddressThatRefusesAndKeepsTheOneThatAnswers() throws {
        let accepting = try Listener(host: "127.0.0.1")
        let recorder = ConnectionRecorder()
        let connection = recorder.connect(pairing(host: "::1", hosts: ["::1", "127.0.0.1"], port: accepting.port))
        defer { connection.disconnect() }
        XCTAssertTrue(recorder.wait { !$0.addresses.compactMap { $0 }.isEmpty }, "no address answered")
        XCTAssertEqual(recorder.addresses.compactMap { $0 }, ["127.0.0.1"])
        let hello = try XCTUnwrap(accepting.firstLine(timeout: 5), "the winner never saw the handshake")
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(hello.utf8)) as? [String: Any])?["t"] as? String, "clientHello")
    }

    /// Quitting Provider Hub on the Mac refuses every address, and opening it
    /// again changes nothing about the network, so a waiting NWConnection
    /// alone would never try again. The race dials the waiting addresses again.
    func testARefusedRaceDialsAgainWhenTheMacListensOnceMore() throws {
        let closed = try Listener(host: "127.0.0.1")
        let port = closed.port
        closed.close()
        let recorder = ConnectionRecorder()
        let connection = recorder.connect(pairing(host: "127.0.0.1", port: port))
        defer { connection.disconnect() }
        XCTAssertTrue(recorder.wait { $0.statuses.contains { $0.hasPrefix("Waiting for network") } }, "statuses: \(recorder.statuses)")
        XCTAssertEqual(recorder.addresses.compactMap { $0 }, [])
        let reopened = try Listener(host: "127.0.0.1", port: port)
        XCTAssertTrue(recorder.wait { $0.addresses.compactMap { $0 } == ["127.0.0.1"] }, "the refused address was never dialled again")
        XCTAssertNotNil(reopened.firstLine(timeout: 5), "the handshake never reached the reopened Mac")
    }

    /// With every address answering, the first in the pairing's order wins:
    /// the address that worked last time, which the pairing puts first.
    func testAddressesAreDialledInThePairingsOrder() throws {
        let ipv4 = try Listener(host: "127.0.0.1")
        let ipv6 = try Listener(host: "::1", port: ipv4.port)
        for order in [["127.0.0.1", "::1"], ["::1", "127.0.0.1"]] {
            let recorder = ConnectionRecorder()
            let connection = recorder.connect(pairing(host: order[0], hosts: order, port: ipv4.port))
            XCTAssertTrue(recorder.wait { !$0.addresses.compactMap { $0 }.isEmpty }, "no address answered for \(order)")
            XCTAssertEqual(recorder.addresses.compactMap { $0 }, [order[0]])
            connection.disconnect()
            XCTAssertTrue(recorder.wait { $0.addresses.last == .some(nil) }, "a disconnected connection still names an address")
        }
        // A pairing from before the Mac listened on several addresses dials its one.
        let recorder = ConnectionRecorder()
        let connection = recorder.connect(pairing(host: "::1", port: ipv6.port))
        defer { connection.disconnect() }
        XCTAssertTrue(recorder.wait { $0.addresses.compactMap { $0 } == ["::1"] })
    }
}

func pairing(host: String, hosts: [String]? = nil, port: UInt16 = 8765, key: String = Data(repeating: 7, count: 32).base64EncodedString()) -> String {
    var object: [String: Any] = ["host": host, "port": port, "sessionId": "providerhub-phone", "macIdentityPubKey": key]
    if let hosts { object["hosts"] = hosts }
    return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}

/// What a RemoteConnection reports, gathered from its queue for the test to wait on.
final class ConnectionRecorder {
    private let condition = NSCondition()
    private(set) var addresses: [String?] = []
    private(set) var pairings: [String] = []
    private(set) var statuses: [String] = []

    /// A connection with an identity held in memory, so the test never reads
    /// or writes the login Keychain, started on `text`.
    func connect(_ text: String) -> RemoteConnection {
        let connection = RemoteConnection(identity: .init())
        connection.onAddress = { address in self.record { $0.addresses.append(address) } }
        connection.onPairing = { text in self.record { $0.pairings.append(text) } }
        connection.onStatus = { status, _ in self.record { $0.statuses.append(status) } }
        connection.connect(text: text)
        return connection
    }

    private func record(_ change: (ConnectionRecorder) -> Void) {
        condition.lock()
        change(self)
        condition.broadcast()
        condition.unlock()
    }

    func wait(timeout: TimeInterval = 10, until done: (ConnectionRecorder) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while !done(self) { guard condition.wait(until: deadline) else { return done(self) } }
        return true
    }
}

/// A plain TCP listener on one loopback address that keeps the first line
/// each accepted connection sends.
private final class Listener {
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let cancelled = DispatchSemaphore(value: 0)
    private let queue = DispatchQueue(label: "address-tests.listener")
    private let condition = NSCondition()
    private var connections: [NWConnection] = []
    private var lines: [String] = []

    init(host: String, port: UInt16 = 0) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .init(host), port: NWEndpoint.Port(rawValue: port) ?? .any)
        // Without it Network.framework refuses ::1 on a port 127.0.0.1 holds,
        // and a port given up a moment ago.
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0), cancelled = self.cancelled
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .cancelled = state { cancelled.signal() }
        }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let bound = listener.port?.rawValue else {
            listener.cancel()
            throw XCTSkip("could not listen on \(host) port \(port)")
        }
        self.port = bound
    }
    deinit {
        listener.cancel()
        connections.forEach { $0.cancel() }
    }

    /// Stops listening, and returns once the port is no longer taken.
    func close() {
        listener.cancel()
        connections.forEach { $0.cancel() }
        _ = cancelled.wait(timeout: .now() + 2)
    }

    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        var buffer = Data()
        func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, _ in
                if let data { buffer.append(data) }
                if let end = buffer.firstIndex(of: 10) {
                    self?.condition.lock()
                    self?.lines.append(String(decoding: buffer.prefix(upTo: end), as: UTF8.self))
                    self?.condition.broadcast()
                    self?.condition.unlock()
                } else if !done { read() }
            }
        }
        read()
    }

    func firstLine(timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while lines.isEmpty { guard condition.wait(until: deadline) else { return nil } }
        return lines.first
    }
}
