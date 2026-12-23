import Foundation
import Observation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// What the phone's lanes and cards ask of the Mac, when they are read, and
/// what each window has room for. How lanes are read is in LanesTests.
@MainActor final class LaneScreenTests: XCTestCase {
    private final class Transport: CompanionTransport {
        var sent: [RemoteCommand] = []
        func connect(text: String) {}
        func disconnect() {}
        func snapshot() {}
        func send(_ command: RemoteCommand) { sent.append(command) }
        var controls: [String] { sent.compactMap { command in command.action.map { $0 + " " + (command.arguments?["member"]?.text ?? "-") } }.filter { !$0.hasPrefix("remote_inspect") } }
    }
    private let transport = Transport()
    private var suite = ""
    override func tearDown() { UserDefaults.standard.removePersistentDomain(forName: suite); super.tearDown() }

    private func approval(_ id: String, _ summary: String) -> [String: Any] { ["id": String(repeating: id, count: 32), "summary": summary, "detail": ""] }
    private func model(busy: Bool, members: [(String, String)] = [], extension version: Int = 11, approval: [String: Any]? = nil, tasks: [[String: Any]] = []) throws -> CompanionModel {
        suite = "companion-lane-test-" + UUID().uuidString
        let model = CompanionModel(preferences: try XCTUnwrap(UserDefaults(suiteName: suite)), transport: transport)
        model.status = "Connected"
        var params: [String: Any] = ["cursor": 1,
            "chats": [["id": "a", "title": "Login", "status": busy ? "Running" : "Ready", "busy": busy, "pendingApproval": approval != nil, "route": "claude/opus"]],
            "selected": ["id": "a", "busy": busy, "status": busy ? "Running" : "Ready",
                         "entries": [["id": "u", "role": "user", "text": "Go", "time": 1], ["id": "r", "role": "assistant", "text": "Going", "time": 2, "memberID": members.first?.0 ?? ""]]],
            "controls": ["version": 1, "extensionVersion": version, "configuration": ["choice": "claude/opus|"],
                         "teamTasks": ["version": 1, "enabled": !members.isEmpty, "members": [], "tasks": tasks],
                         "team": ["enabled": !members.isEmpty, "members": members.map { ["id": $0.0, "name": $0.0.uppercased(), "route": "claude/opus", "choice": "claude/opus|", "status": $0.1] }]]]
        params["approval"] = approval.map { $0.merging(["chat": "a"]) { old, _ in old } }
        model.receiveRemote(["method": "session.snapshot", "params": params])
        transport.sent = []
        return model
    }

    func testACardAnswersTheApprovalItShows() throws {
        let model = try model(busy: true, approval: approval("1", "Run in /x:\nls"))
        let shown = try XCTUnwrap(model.lanes.needs.compactMap { need -> RemoteApproval? in if case .approval(let approval) = need.kind { return approval }; return nil }.first)
        // The Mac settles that one and asks for another as the finger comes down.
        model.receiveRemote(["method": "session.delta", "params": ["cursor": 2, "event": ["event": "approval", "chat": "a", "approval": approval("2", "Run in /x:\nrm -rf .")]]])
        XCTAssertEqual(model.store.approval?.id, String(repeating: "2", count: 32))
        model.decide(true, on: shown)
        XCTAssertEqual(transport.sent.map(\.method), ["chat.approve"])
        XCTAssertEqual(transport.sent.first?.approvalId, String(repeating: "1", count: 32), "never the one that has just replaced it")
    }

    func testLanesAreReadOnceForEachChange() throws {
        let model = try model(busy: true, members: [("m1", "working")])
        XCTAssertEqual(model.lanes.lanes.map(\.id), ["m1"])
        let read = try XCTUnwrap(model.lanesRead?.key)
        model.draft = "Typing changes no lane"
        _ = model.lanes
        XCTAssertEqual(model.lanesRead?.key, read)
        model.receiveRemote(["method": "session.delta", "params": ["cursor": 2, "event": ["event": "entry", "chat": "a", "entry": ["id": "r2", "role": "assistant", "text": "News", "time": 3, "memberID": "m1"]]]])
        XCTAssertEqual(model.lanes.lanes.first?.message?.text, "News")
        XCTAssertNotEqual(model.lanesRead?.key, read)
    }

    /// Whether a view that reads `parts` comes back for what `change` does.
    private func wakes(_ parts: () -> Void, _ change: () -> Void) -> Bool {
        final class Seen: @unchecked Sendable { var woken = false }
        let seen = Seen()
        withObservationTracking(parts, onChange: { seen.woken = true })
        change()
        return seen.woken
    }

    func testAPieceOfAReplyWakesTheLanesAndNothingRoundThem() throws {
        let model = try model(busy: true, members: [("m1", "working")])
        var cursor = 1, offset = "Going".unicodeScalars.count
        func piece() {
            cursor += 1
            model.receiveRemote(["method": "session.delta", "params": ["cursor": cursor, "event": ["event": "delta", "chat": "a", "id": "r", "offset": offset, "text": " on"]]])
            offset += 3
        }
        XCTAssertTrue(wakes({ _ = model.lanes }, piece))
        XCTAssertEqual(model.lanes.lanes.first?.message?.text, "Going on")
        // The lanes and the card read them in one update, and only the first makes them.
        XCTAssertTrue(wakes({ _ = model.lanes }, piece), "nor may a reader of the ones kept miss the next piece")
        XCTAssertEqual(model.lanes.lanes.first?.message?.text, "Going on on")
        XCTAssertFalse(wakes({ _ = (model.selectedChat, model.store.selectedID, model.runIsOpen, model.members, model.isConnected, model.store.chats) }, piece),
                       "the header, the chat list and the composer stand as they are")
        XCTAssertFalse(wakes({ _ = model.lanes }, { model.draft = "Typing" }))
    }

    func testWhatAMemberCanBeAskedTo() throws {
        let running = try model(busy: true, members: [("m1", "working"), ("m2", "error")])
        let lanes = running.lanes.lanes
        running.stopMember?(lanes[0]); running.startMember?(lanes[1])
        XCTAssertEqual(transport.controls, ["team_member_stop m1", "team_member_start m2"], "beside the others while they run")

        let rested = try model(busy: false, members: [("m1", "done"), ("m2", "error")])
        XCTAssertNil(rested.stopMember)
        rested.lanes.lanes.forEach { rested.startMember?($0) }
        XCTAssertEqual(transport.controls, ["team_member_start m1", "team_resume m2"], "where it left off, or on something new")

        XCTAssertNil(try model(busy: false, members: [("m1", "needs_input"), ("m2", "error")]).startMember, "the Mac starts none while one waits for words")
    }

    func testASoloChatTriesItsMessageAgainWhereTheMacCan() throws {
        XCTAssertNil(try model(busy: false, extension: 10).startMember)
        XCTAssertNil(try model(busy: true).startMember)
        let model = try model(busy: false)
        model.startMember?(model.lanes.lanes[0])
        XCTAssertEqual(transport.controls, ["retry -"])
    }

    func testATaskCanGoToAnotherMember() throws {
        let model = try model(busy: false, members: [("m1", "error"), ("m2", "ready")], tasks: [["id": "t1", "title": "Sign it", "owner": "m1", "status": "in_progress"]])
        let lanes = model.lanes.lanes
        XCTAssertEqual(lanes[0].task?.id, "t1")
        model.giveTask?("t1", lanes[1])
        XCTAssertEqual(transport.sent.count, 1)
        let told = try JSONSerialization.jsonObject(with: JSONEncoder().encode(XCTUnwrap(transport.sent.first)))
        XCTAssertTrue("\(told)".contains("t1") && "\(told)".contains("m2"), "\(told)")
        model.giveTask?("gone", lanes[1])
        XCTAssertEqual(transport.sent.count, 1, "a task no longer on the board goes to nobody")
    }

    func testWhatEachWindowHasRoomFor() {
        // A phone, a closed Duo; an open Duo, upright and on its side; an iPad, upright and on its side.
        let widths: [CGFloat] = [393, 466, 626, 890, 820, 1180]
        XCTAssertEqual(widths.map(CompanionFit.compact), [true, true, false, false, false, false])
        XCTAssertEqual([320, 375, 393].map(CompanionFit.narrow), [true, false, false])
        XCTAssertEqual(widths.map(CompanionFit.showsRail), [false, false, false, true, true, true])
        XCTAssertEqual(widths.map(CompanionFit.inspectorBeside), [false, false, false, false, false, true])
        // A phone on its side; an iPad on its side with the keyboard up, then without it.
        XCTAssertEqual([372, 410, 780].map(CompanionFit.short), [true, true, false])
        // What the lanes get beside the chat list, and with it away.
        XCTAssertEqual([393, 626, 640, 930].map { CompanionFit.columns($0, lanes: 6) }, [1, 1, 1, 2])
        XCTAssertEqual(CompanionFit.columns(890, lanes: 6), 2, "an open Duo on its side, with the chat list away")
        XCTAssertEqual(CompanionFit.columns(930, lanes: 1), 1, "one lane has the screen to itself")
        XCTAssertEqual(CompanionFit.columns(930, lanes: 6, scale: 1.4), 1, "larger type needs the width")
    }
}
