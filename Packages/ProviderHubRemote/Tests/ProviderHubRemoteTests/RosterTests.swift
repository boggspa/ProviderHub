import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// The composer's roster picker: the rules it keeps before the Host sees a
/// roster (chat_team.validate_members), the roster it starts from on the
/// companion, and what each kind of commit sends to the Mac.
final class RosterTests: XCTestCase {
    private func choice(_ id: String, _ label: String, tools: Bool = true) -> CompanionPickerChoice {
        CompanionPickerChoice(row: .object(["id": .string(id), "label": .string(label), "supportsTools": .bool(tools)]))
    }
    private lazy var choices = [choice("sol|", "GPT 6.1 Sol"), choice("opus|", "Opus 5.5"), choice("chat|", "Chat Only", tools: false)]
    private func seat(_ name: String, _ choice: String = "sol|", responsibility: String = "") -> ChatRosterSeat {
        ChatRosterSeat(name: name, choice: choice, responsibility: responsibility, defaultName: false)
    }

    /// A chat on the Tasks board stays a Team at one seat, so its task board
    /// survives; every other chat keeps one seat as a solo chat, unchanged.
    func testOneSeatStaysATeamOnlyOnTheBoard() {
        let one = [seat("Sol")]
        let working = ChatRosterState(seats: one, teamOn: true, working: true)
        XCTAssertTrue(ChatRoster.isBlocked(one, roster: working), "off the board a working Team still cannot drop to one model")
        XCTAssertEqual(ChatRoster.request(one, selected: one[0].id, run: ChatRosterRun(), roster: ChatRosterState(seats: one, teamOn: true)),
                       .team(enabled: false, seats: one, run: ChatRosterRun()), "off the board one seat turns the Team off")
        XCTAssertEqual(ChatRoster.request(one, selected: one[0].id, run: ChatRosterRun(), roster: ChatRosterState(seats: one)),
                       .model(choice: "sol|", effort: "", speed: ""))
        XCTAssertEqual(ChatRoster.commitTitle(one, roster: ChatRosterState(seats: one)), "Use model")

        let workingSolo = ChatRosterState(seats: one, teamOn: false, working: true)
        XCTAssertFalse(ChatRoster.isBlocked(one, roster: workingSolo), "a working solo chat can change its own model mid-turn")
        XCTAssertEqual(ChatRoster.status(problem: nil, blocked: false, refusal: "", roster: workingSolo).text,
                       "Working: changes apply immediately or after the current action.")
        let two = [seat("Sol"), seat("Opus", "opus|")]
        XCTAssertTrue(ChatRoster.isBlocked(two, roster: workingSolo), "a working solo chat cannot turn into a Team mid-turn")
        XCTAssertEqual(ChatRoster.status(problem: nil, blocked: true, refusal: "", roster: workingSolo).text,
                       "Stop this chat first to start a Team.")

        var board = working; board.board = true
        XCTAssertFalse(ChatRoster.isBlocked(one, roster: board))
        XCTAssertEqual(ChatRoster.request(one, selected: one[0].id, run: ChatRosterRun(), roster: board),
                       .team(enabled: true, seats: one, run: ChatRosterRun()), "a board Team keeps its one seat as a Team")
        XCTAssertEqual(ChatRoster.commitTitle(one, roster: board), "Save Team")
        let fresh = ChatRosterState(seats: one, board: true)
        XCTAssertTrue(ChatRoster.isTeam(one, roster: fresh), "a new board Team of one agent is still made as a Team")
        XCTAssertEqual(ChatRoster.request(one, selected: one[0].id, run: ChatRosterRun(), roster: fresh), .team(enabled: true, seats: one, run: ChatRosterRun()))
        XCTAssertEqual(ChatRoster.commitTitle(one, roster: fresh), "Start Team")
        XCTAssertEqual(ChatRoster.problem([seat("")], run: ChatRosterRun(), team: ChatRoster.isTeam(one, roster: fresh), choices: choices),
                       "Name every member.", "its one member is named like any other")
    }

    func testNewSeatsTakeTheirModelsLabelMadeUnique() {
        XCTAssertEqual(ChatRoster.name(for: "Opus 5.5", taken: []), "Opus 5.5")
        XCTAssertEqual(ChatRoster.name(for: "Opus 5.5", taken: ["opus 5.5"]), "Opus 5.5 2", "names differ without case, as @name tags do")
        XCTAssertEqual(ChatRoster.name(for: "Opus 5.5", taken: ["Opus 5.5", "Opus 5.5 2"]), "Opus 5.5 3")
        let long = String(repeating: "x", count: 70)
        XCTAssertEqual(ChatRoster.name(for: long, taken: []).count, 60)
        XCTAssertEqual(ChatRoster.name(for: long, taken: [String(long.prefix(60))]), String(long.prefix(58)) + " 2", "a number still fits in 60")
        XCTAssertTrue(ChatRoster.isDefault("Opus 5.5", label: "Opus 5.5"))
        XCTAssertTrue(ChatRoster.isDefault("Opus 5.5 3", label: "Opus 5.5"))
        XCTAssertFalse(ChatRoster.isDefault("Opus the reviewer", label: "Opus 5.5"))
        XCTAssertFalse(ChatRoster.isDefault("Lin", label: ""))
    }

    func testRosterProblemsMatchTheHostsRules() {
        let run = ChatRosterRun()
        XCTAssertNil(ChatRoster.problem([seat("Sol")], run: run, team: false, choices: choices))
        XCTAssertEqual(ChatRoster.problem([seat("Sol", "gone|")], run: run, team: false, choices: choices), "Choose a model.")
        XCTAssertNil(ChatRoster.problem([seat("Sol"), seat("Opus", "opus|")], run: run, team: true, choices: choices))
        XCTAssertEqual(ChatRoster.problem([seat("Sol"), seat("  ")], run: run, team: true, choices: choices), "Name every member.")
        XCTAssertEqual(ChatRoster.problem([seat("Sol"), seat(String(repeating: "é", count: 61))], run: run, team: true, choices: choices),
                       "Keep each name to 60 characters.")
        XCTAssertEqual(ChatRoster.problem([seat("Sol"), seat("Lin", "gone|")], run: run, team: true, choices: choices), "Choose a model for Lin.")
        XCTAssertEqual(ChatRoster.problem([seat("Sol"), seat("Lin", "chat|")], run: run, team: true, choices: choices),
                       "Lin's model cannot use tools, which every Team member needs.")
        XCTAssertEqual(ChatRoster.problem([seat("Sol"), seat("Lin", responsibility: String(repeating: "a", count: 2001))], run: run, team: true, choices: choices),
                       "Keep Lin's responsibility to 2,000 characters.")
        // The Host folds case and accent encoding before it compares names.
        let duplicate = ChatRoster.problem([seat("Zoë"), seat("zoe\u{0308} ", "opus|")], run: run, team: true, choices: choices)
        XCTAssertEqual(duplicate, "Give each member a different name, so an @name tag reaches one member.")
        XCTAssertEqual(ChatRoster.problem((1...13).map { seat("Seat \($0)") }, run: run, team: true, choices: choices), "A Team has at most 12 members.")
        var limits = ChatRosterRun(); limits.minutes = "10081"
        XCTAssertNotNil(ChatRoster.problem([seat("Sol"), seat("Opus", "opus|")], run: limits, team: true, choices: choices))
        limits.minutes = " 90 "; limits.tokens = "2000000000"
        XCTAssertTrue(limits.limitsValid)
        XCTAssertEqual(limits.minuteLimit, 90)
        limits.tokens = "1.5"
        XCTAssertFalse(limits.limitsValid, "limits are whole numbers")
    }

    /// The companion reads the roster from the Mac's panels: pending edits are
    /// what the user last asked for, a member on its way out is gone, and a
    /// Team that is off is offered back from a solo roster.
    @MainActor
    func testCompanionRosterAndCommits() async throws {
        final class Transport: CompanionTransport {
            var sent: [RemoteCommand] = []
            func connect(text: String) {}
            func disconnect() {}
            func snapshot() {}
            func send(_ command: RemoteCommand) { sent.append(command) }
        }
        let suite = "companion-roster-test-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = Transport()
        let model = CompanionModel(preferences: preferences, transport: transport)
        model.status = "Connected"
        func snapshot(enabled: Bool, busy: Bool) {
            model.receiveRemote(["method": "session.snapshot", "params": ["cursor": 1,
                "chats": [["id": "a", "title": "Notes", "status": "Ready", "busy": busy, "pendingApproval": false]],
                "selected": ["id": "a", "entries": [], "busy": busy],
                "controls": ["version": 1, "extensionVersion": 6,
                    "models": [["id": "sol|", "label": "GPT 6.1 Sol", "supportsTools": true], ["id": "opus|", "label": "Opus 5.5", "supportsTools": true]],
                    "configuration": ["choice": "sol|", "effort": "high", "speed": "fast", "workspace": "/w", "busy": busy, "runBusy": busy],
                    "team": ["enabled": enabled, "status": busy ? "working" : "ready",
                             "execution": ["mode": "task", "contextTokens": 128000, "processes": 4, "minutes": 30, "tokens": NSNull()],
                             "members": [
                                ["id": "m1", "name": "GPT 6.1 Sol", "label": "GPT 6.1 Sol", "choice": "sol|", "effort": "high", "speed": "fast", "responsibility": ""],
                                ["id": "m2", "name": "Lin", "label": "Opus 5.5", "choice": "opus|", "effort": "high", "responsibility": "Review",
                                 "pendingChange": ["name": "Lin R", "effort": "max"]],
                                ["id": "m3", "name": "Gone", "label": "Opus 5.5", "choice": "opus|", "effort": "", "responsibility": "",
                                 "pendingChange": ["remove": true]]]]]]])
        }

        snapshot(enabled: true, busy: true)
        var roster = model.roster
        XCTAssertTrue(roster.teamOn)
        XCTAssertTrue(roster.working)
        XCTAssertEqual(roster.seats.map(\.name), ["GPT 6.1 Sol", "Lin R"], "pending edits apply and a member on its way out is gone")
        XCTAssertEqual(roster.seats.map(\.member), ["m1", "m2"], "seats keep their member IDs")
        XCTAssertEqual(roster.seats[1].effort, "max")
        XCTAssertEqual(roster.seats[0].speed, "fast", "a member's speed survives the round trip")
        XCTAssertTrue(roster.seats[0].defaultName)
        XCTAssertFalse(roster.seats[1].defaultName)
        XCTAssertEqual(roster.run, ChatRosterRun(mode: "task", minutes: "30", tokens: "", contextTokens: 128000, processes: 4))

        snapshot(enabled: false, busy: false)
        roster = model.roster
        XCTAssertFalse(roster.teamOn)
        XCTAssertFalse(roster.working)
        XCTAssertEqual(roster.seats.map(\.choice), ["sol|"], "a Team that is off leaves the chat on its own model")
        XCTAssertEqual(roster.seats[0].speed, "fast")
        XCTAssertEqual(roster.stored.count, 2, "and is offered back")

        // Working solo chat keeps model/permission controls editable and reflects staged pendingChange.
        model.receiveRemote(["method": "session.snapshot", "params": ["cursor": 2,
            "chats": [["id": "a", "title": "Notes", "status": "Working…", "busy": true, "pendingApproval": false]],
            "selected": ["id": "a", "entries": [], "busy": true],
            "controls": ["version": 1, "extensionVersion": 6,
                "models": [["id": "sol|", "label": "GPT 6.1 Sol", "supportsTools": true], ["id": "opus|", "label": "Opus 5.5", "supportsTools": true]],
                "configuration": ["choice": "sol|", "effort": "high", "speed": "fast", "workspace": "/w", "busy": true, "runBusy": true,
                                  "pendingChange": ["choice": "opus|", "route": "claude/opus", "account": "", "label": "Opus 5.5", "effort": "max", "speed": ""]],
                "team": ["enabled": false, "status": "ready", "members": []]]]])
        XCTAssertTrue(model.canEditSettings)
        XCTAssertTrue(model.roster.working)
        XCTAssertEqual(model.roster.seats.first?.choice, "opus|")
        XCTAssertEqual(model.roster.seats.first?.effort, "max")
        model.configure(["approvalMode": .string("yolo")])
        for _ in 0..<50 where transport.sent.last?.action != "configure" { await Task.yield() }
        let liveMode = try XCTUnwrap(transport.sent.last)
        XCTAssertEqual(liveMode.action, "configure")
        XCTAssertEqual(liveMode.arguments?["approvalMode"], .string("yolo"))
        model.receiveRemote(["method": "session.ack", "params": ["requestId": liveMode.requestId, "ok": true, "result": [String: Any]()]])
        for _ in 0..<50 where transport.sent.last?.action != "remote_inspect" { await Task.yield() }
        let liveInspect = try XCTUnwrap(transport.sent.last)
        model.receiveRemote(["method": "session.ack", "params": ["requestId": liveInspect.requestId, "ok": true, "result": [String: Any]()]])
        snapshot(enabled: false, busy: false)

        model.commitRoster(.team(enabled: true, seats: roster.stored, run: roster.run))
        let team = try XCTUnwrap(transport.sent.last)
        XCTAssertEqual(team.action, "configure_team")
        XCTAssertEqual(team.arguments?["enabled"], .bool(true))
        XCTAssertEqual(team.arguments?["members"]?.rows.map { $0["id"].text }, ["m1", "m2"])
        XCTAssertEqual(team.arguments?["members"]?.rows.first?["speed"], .string("fast"))
        XCTAssertEqual(team.arguments?["execution"]?["minutes"], .number(30))
        XCTAssertEqual(team.arguments?["execution"]?["tokens"], .null, "a blank limit is no limit")

        model.commitRoster(.model(choice: "opus|", effort: "high", speed: ""))
        for _ in 0..<50 where transport.sent.last?.action != "configure" { await Task.yield() }
        let solo = try XCTUnwrap(transport.sent.last)
        XCTAssertEqual(solo.action, "configure", "one seat without a Team is the chat's own model")
        XCTAssertEqual(solo.arguments?["choice"], .string("opus|"))
        XCTAssertEqual(solo.arguments?["expectedWorkspace"], .string("/w"))
        // Answer it, and the inspect that follows, so nothing waits on a timeout.
        model.receiveRemote(["method": "session.ack", "params": ["requestId": solo.requestId, "ok": true, "result": [String: Any]()]])
        for _ in 0..<50 where transport.sent.last?.action != "remote_inspect" { await Task.yield() }
        let inspect = try XCTUnwrap(transport.sent.last)
        model.receiveRemote(["method": "session.ack", "params": ["requestId": inspect.requestId, "ok": true, "result": [String: Any]()]])
    }
}
