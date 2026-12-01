import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

final class TeamEditorTests: XCTestCase {
    private let members: [RemoteValue] = [
        .object(["id": .string("sol"), "name": .string("Sol"), "choice": .string("codex/sol|model"), "effort": .string("max")]),
        .object(["id": .string("opus"), "name": .string("Opus"), "choice": .string("claude/opus|model"), "effort": .string("xhigh")])
    ]

    @MainActor
    func testMemberEditDuringRunPreservesSixteenProcessesAndMemberIdentity() throws {
        final class Transport: CompanionTransport {
            var sent: [RemoteCommand] = []
            func connect(text: String) {}
            func disconnect() {}
            func snapshot() {}
            func send(_ command: RemoteCommand) { sent.append(command) }
        }
        let suite = "companion-team-test-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = Transport()
        let model = CompanionModel(preferences: preferences, transport: transport)
        let execution: RemoteValue = .object(["mode": .string("task"), "contextTokens": .number(200000), "processes": .number(16)])
        model.status = "Connected"
        model.receiveRemote(["method": "session.snapshot", "params": ["cursor": 1,
            "chats": [["id": "a", "title": "Team", "status": "Working", "busy": true, "pendingApproval": false]],
            "selected": ["id": "a", "entries": [], "busy": true],
            "controls": ["version": 1, "configuration": ["busy": true],
                         "team": ["enabled": true, "execution": try JSONSerialization.jsonObject(with: JSONEncoder().encode(execution))]]]])
        var changed = members[0].object
        changed["responsibility"] = .string("Review the remote controls")
        model.configureMembers([.object(changed), members[1]])
        let command = try XCTUnwrap(transport.sent.last)
        XCTAssertEqual(command.action, "configure_team")
        XCTAssertEqual(command.chat, "a")
        XCTAssertEqual(command.arguments?["execution"], execution)
        XCTAssertEqual(command.arguments?["members"]?.rows.first?["id"].text, "sol")
        XCTAssertEqual(command.arguments?["members"]?.rows.first?["responsibility"].text, "Review the remote controls")
    }
}
