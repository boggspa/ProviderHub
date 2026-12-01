import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// How the remote keeps its pairing current and keeps trying to reach its Mac.
final class ConnectionTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        suites.removeAll()
        super.tearDown()
    }

    private func preferences() -> UserDefaults {
        let suite = "ProviderHubRemoteMacTests.connection." + UUID().uuidString
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    /// What the connection learns about the paired Mac is saved, and the
    /// windows show the address in use or every address being tried. A
    /// pairing with another Mac, arriving late from an old connection, is not.
    func testLearnedAddressesAreSavedForTheSameMacAndTheAddressInUseIsShown() {
        let preferences = preferences()
        let transport = NullTransport()
        let model = RemoteModel(transport: transport, preferences: preferences)
        XCTAssertNil(model.connect(text: Fixtures.pairing))
        XCTAssertEqual(PairingState(model).host, "192.168.1.20, 100.101.102.103")
        let key = Data(count: 32).base64EncodedString()
        let learned = "{\"host\":\"100.101.102.103\",\"hosts\":[\"100.101.102.103\",\"192.168.1.20\",\"192.168.1.21\"],\"port\":51820,\"sessionId\":\"demo\",\"macIdentityPubKey\":\"\(key)\"}"
        transport.onPairing?(learned)
        XCTAssertTrue(wait(until: { model.pairingText == learned }))
        XCTAssertEqual(preferences.string(forKey: RemoteModel.pairingKey), learned)
        transport.onPairing?(learned.replacingOccurrences(of: "\"sessionId\":\"demo\"", with: "\"sessionId\":\"another-mac\""))
        transport.onAddress?("100.101.102.103")
        XCTAssertTrue(wait(until: { model.address == "100.101.102.103" }))
        XCTAssertEqual(model.pairingText, learned)
        XCTAssertEqual(PairingState(model).host, "100.101.102.103")
        model.forget()
        XCTAssertNil(model.address)
    }

    /// App Nap would stretch the redial timers of a window in the background
    /// to minutes, so the model holds an activity while it is trying to reach
    /// its Mac, and lets go once connected or told to stop.
    func testTryingToReachTheMacKeepsAppNapAway() {
        let model = RemoteModel(transport: NullTransport(), preferences: preferences())
        XCTAssertNil(model.reconnecting)
        XCTAssertNil(model.connect(text: Fixtures.pairing))
        XCTAssertNotNil(model.reconnecting)
        model.receive(status: "Connected", code: nil)
        XCTAssertNil(model.reconnecting)
        model.receive(status: "Disconnected. Reconnecting…", code: nil)
        XCTAssertNotNil(model.reconnecting)
        model.disconnect()
        XCTAssertNil(model.reconnecting)
    }

    /// Spins the main run loop, where the model takes its transport's
    /// callbacks, until the condition holds or the time is up.
    private func wait(until condition: () -> Bool, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return true
    }
}
