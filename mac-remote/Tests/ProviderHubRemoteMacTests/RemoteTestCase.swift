import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// A remote session filled from the fixtures, and the Mac's side of the
/// wire for it: what the remote sent, and the Mac's answers and events.
class RemoteTestCase: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        suites.removeAll()
        super.tearDown()
    }

    /// Defaults of the test's own, gone when it ends.
    func defaults() -> UserDefaults {
        let suite = "ProviderHubRemoteMacTests.\(type(of: self)).\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    /// A session as `--snapshot` draws it: "chat", "team", "approval", or one
    /// of the composer's scenarios (`picker-*`, `sched-*`).
    func make(_ scenario: String) -> (RemoteModel, NullTransport) {
        let transport = NullTransport()
        let model = RemoteModel(transport: transport, preferences: defaults())
        model.load(Fixtures.scenario(scenario) ?? Fixtures.session(scenario))
        return (model, transport)
    }

    func deliver(_ model: RemoteModel, _ event: [String: Any]) {
        model.receive(["method": "session.delta", "params": ["cursor": model.store.cursor + 1, "event": event]])
    }

    func ack(_ model: RemoteModel, _ command: RemoteCommand?, ok: Bool = true, error: String? = nil, result: [String: Any] = [:]) {
        var params: [String: Any] = ["requestId": command?.requestId ?? "", "ok": ok, "result": result]
        if let error { params["error"] = error }
        model.receive(["method": "session.ack", "params": params])
    }

    /// The last control the remote sent with this action.
    func control(_ transport: NullTransport, _ action: String) -> RemoteCommand? {
        transport.sent.last { $0.method == "chat.control" && $0.action == action }
    }

    /// Every view of a kind under `view`, in order.
    func views<View: NSView>(_ type: View.Type, in view: NSView) -> [View] {
        view.subviews.flatMap { ([$0 as? View].compactMap { $0 }) + views(type, in: $0) }
    }
}
