import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// The selected chat as lanes (docs/chat-lanes.md), read from what a Mac sends
/// a companion. The rules are the Mac's own (ChatLaneRules); these hold that
/// the wire's rows and panels are read into them the way the Mac reads its own.
final class LanesTests: XCTestCase {
    private func row(_ id: String, _ role: String = "assistant", at time: Double, member: String = "", text: String? = nil, _ more: [String: Any] = [:]) -> RemoteEntry {
        var value: [String: Any] = ["id": id, "role": role, "time": time, "text": text ?? (role == "tool" ? "" : "Text " + id), "memberID": member, "memberName": member]
        value.merge(more) { _, new in new }
        return RemoteEntry.decode(value, fallback: id)
    }
    private func question(_ id: String, _ text: String, mode: String, member: String = "", at time: Double = 50) -> RemoteEntry {
        row("row-" + id, "question", at: time, member: member, text: "", ["question": [
            "id": id, "status": "pending", "mode": mode, "asker": member.isEmpty ? "Assistant" : member, "answers": [String: Any](),
            "questions": [["id": "q", "header": "", "question": text, "multiSelect": false, "options": [["label": "Yes", "description": ""]]]]]])
    }
    private func value(_ object: Any) -> RemoteValue {
        try! JSONDecoder().decode(RemoteValue.self, from: JSONSerialization.data(withJSONObject: object))
    }
    private func member(_ id: String, _ status: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["id": id, "name": id.uppercased(), "label": "Model " + id, "route": "codex/" + id, "choice": "codex/" + id + "|", "status": status].merging(more) { _, new in new }
    }
    private func team(_ members: [[String: Any]], _ more: [String: Any] = [:]) -> [String: Any] {
        ["enabled": true, "status": "working", "members": members].merging(more) { _, new in new }
    }
    private func lanes(_ entries: [RemoteEntry], _ controls: [String: Any] = [:], approval: RemoteApproval? = nil, busy: Bool = true, status: String = "",
                       live: Set<String> = []) -> CompanionLanes {
        CompanionLanes(.init(entries: entries, controls: controls.mapValues(value), approval: approval, busy: busy, status: status,
                             turnStarted: busy ? 0 : nil, live: live, solo: ("Opus 5.6", "claude/opus")))
    }

    func testATeamReadsAsItsLanes() {
        let entries = [row("u", "user", at: 0), row("m1-a", at: 10, member: "m1"), row("m1-t", "tool", at: 11, member: "m1", ["tool": "read_file"]),
                       row("m2-a", at: 12, member: "m2", text: "Half way.")]
        let read = lanes(entries, ["team": team([member("m1", "working"), member("m2", "waiting", ["waitReason": "Waiting for M1"]),
                                                 member("m3", "error", ["failureReason": "Refused."]), member("m4", "done")]),
                                   "teamTasks": ["enabled": true, "tasks": [["id": "t1", "title": "Find it", "owner": "m1", "status": "in_progress"],
                                                                            ["id": "t2", "title": "Then this", "owner": "m1", "status": "pending"],
                                                                            ["id": "t3", "title": "Older", "owner": "m4", "status": "completed", "completedAt": 90],
                                                                            ["id": "t4", "title": "Newer", "owner": "m4", "status": "completed", "completedAt": 1_000]]],
                                   "todos": ["team": true, "lanes": [["id": "m2", "name": "M2", "done": 5, "total": 40,
                                                                      "items": [["id": "1", "content": "Read it", "status": "completed"], ["id": "2", "content": "Write it", "status": "in_progress"]]]]]],
                         live: ["m1-a"])
        XCTAssertEqual(read.lanes.map(\.state), [.working, .waiting, .failed, .done])
        let one = read.lanes[0], two = read.lanes[1]
        XCTAssertEqual(one.task, ChatLaneTask(id: "t1", title: "Find it", status: "in_progress"))
        XCTAssertEqual(one.queued, 1)
        XCTAssertEqual(one.message?.id, "m1-a"); XCTAssertTrue(one.speaking)
        XCTAssertEqual(one.fold.map(\.id), ["m1-t"], "the work after its message")
        XCTAssertEqual(one.started, 10); XCTAssertNil(one.ended, "still at it")
        XCTAssertEqual(two.task, ChatLaneTask(title: "Write it", status: "in_progress"), "without a task, the to-do it is on")
        XCTAssertEqual([two.todosDone, two.todosTotal], [5, 40], "the Mac's counts, not those of a list it shortened")
        XCTAssertEqual(two.reason, "Waiting for M1")
        XCTAssertEqual(read.lanes[2].reason, "Refused.")
        XCTAssertEqual(read.lanes[3].task?.title, "Newer", "the last it finished, by time and not by its digits")
        XCTAssertNil(read.lanes[3].message, "a member whose words are not loaded still has its lane")
        XCTAssertEqual(ChatLaneRules.summary(read.lanes), "1 working · 1 waiting · 1 failed")
        XCTAssertEqual(ChatLaneRules.listing(read.lanes).shown.map(\.id), ["m3", "m1", "m2", "m4"], "who needs the user, then who works, then the rest")
        XCTAssertNil(read.answer, "a run has no answer until it is over")
    }

    func testAPanelMembersRowsAreItsDispatchs() {
        let entries = [row("u", "user", at: 0), row("old", at: 5, member: "m", ["dispatchID": "d1"]), row("new", at: 25, member: "m", ["dispatchID": "d2"])]
        func read(_ status: String) -> CompanionLane {
            lanes(entries, ["team": team([member("b", "waiting", ["rank": "boss"]), member("m", "working", ["rank": "member"])], ["dispatches": [
                ["id": "d1", "from": "b", "fromName": "B", "to": "m", "task": "t1", "taskTitle": "The first piece", "status": "done", "time": 4, "ended": 9],
                ["id": "d2", "from": "b", "fromName": "B", "to": "m", "task": "t2", "taskTitle": "The second piece", "status": status, "time": 20]]])]).lanes[1]
        }
        let lane = read("working")
        XCTAssertEqual(lane.task, ChatLaneTask(id: "t2", title: "The second piece", status: "in_progress", from: "B"), "with who sent it")
        XCTAssertEqual(lane.message?.id, "new"); XCTAssertEqual(lane.started, 20)
        let early = CompanionLanes(.init(entries: Array(entries.prefix(2)), controls: ["team": value(team([member("m", "working")], ["dispatches": [
            ["id": "d2", "to": "m", "taskTitle": "The second piece", "status": "working", "time": 20]]]))], busy: true, turnStarted: 0)).lanes[0]
        XCTAssertNil(early.message, "what it said on an earlier dispatch is not about this one")
    }

    func testASoloChatIsOneLane() {
        let user = row("u", "user", at: 0), tool = row("t", "tool", at: 5, ["tool": "run_shell"]), said = row("a", at: 60, text: "Done.")
        let busy = lanes([user, tool], ["configuration": ["effort": "high"], "todos": ["team": false, "lanes": [["id": "solo", "items": [["id": "1", "content": "Build", "status": "in_progress"]]]]]])
        XCTAssertEqual(busy.lanes.map(\.id), [CompanionLanes.soloID])
        XCTAssertEqual(busy.lanes[0].state, .working); XCTAssertEqual(busy.lanes[0].identity, "High effort")
        XCTAssertEqual(busy.lanes[0].task?.title, "Build", "a solo chat has no task board")
        let done = lanes([user, tool, said, row("n", "notice", at: 61)], busy: false)
        XCTAssertEqual(done.lanes[0].state, .done); XCTAssertEqual(done.answer?.id, "a"); XCTAssertEqual(done.run.seconds, 61)
        XCTAssertTrue(done.needs.isEmpty)
        XCTAssertEqual(lanes([user, said], busy: false, status: "Stopped").lanes[0].state, .stopped)
        XCTAssertEqual(lanes([], busy: false).lanes[0].state, .ready)
        let failed = lanes([user, row("e", "error", at: 9, text: "The request failed.")], busy: false)
        XCTAssertEqual(failed.lanes[0].state, .failed); XCTAssertEqual(failed.lanes[0].reason, "The request failed.")
        XCTAssertEqual(failed.needs.map(\.lane), ["solo"])
        XCTAssertEqual(lanes([user, said], ["team": team([member("m1", "ready")], ["enabled": false])], busy: false).lanes.map(\.id), ["solo"], "a Team that is off is no Team")
    }

    func testWhatNeedsTheUserComesInTheMacsOrder() {
        let approval = RemoteApproval(id: "ap", summary: "Team · M2: Run in /x/Hub:\nbash build.sh", detail: "")
        let read = lanes([row("u", "user", at: 0), question("later", "A colour?", mode: "async", member: "m5"), question("now", "Which one?", mode: "wait", member: "m1")],
                         ["team": team([member("m1", "working"), member("m2", "working"), member("m3", "needs_input", ["nextStep": "Which file?"]), member("m4", "error"), member("m5", "working")])],
                         approval: approval)
        XCTAssertEqual(read.lanes.map(\.state), [.asks, .asks, .asks, .failed, .working], "a question that can wait stops nobody")
        XCTAssertEqual(read.lanes[0].asks, "Which one?")
        XCTAssertEqual(read.lanes[1].asks, "bash build.sh", "the command, without the line that says where")
        XCTAssertTrue(read.lanes[1].asksCode); XCTAssertEqual(read.lanes[2].asks, "Which file?")
        XCTAssertEqual(read.needs.map { $0.id.split(separator: ":").prefix(2).joined(separator: ":") },
                       ["question:now", "approval:ap", "input:m3", "failure:m4", "question:later"])
        XCTAssertEqual(read.needs.map(\.lane), ["m1", "m2", "m3", "m4", "m5"])
        XCTAssertEqual(read.needs.map(\.blocks), [true, true, true, true, false])
    }

    func testAnApprovalsWords() {
        XCTAssertEqual(CompanionApprovalWords("Run in /x/Hub:\nls\npwd"), { var words = CompanionApprovalWords("ls\npwd"); words.frame = "Run in /x/Hub"; return words }())
        let patch = CompanionApprovalWords("Team · Sol: Apply patch:\nUpdate: a.swift", members: ["So", "Sol"])
        XCTAssertEqual([patch.member, patch.frame, patch.action], ["Sol", "", "Apply patch:\nUpdate: a.swift"], "a patch keeps its first line")
        XCTAssertEqual(CompanionApprovalWords("Team · Sol: ls", members: ["Astra"]).member, "", "only a name on the roster is a member's")
        // From extension 11 the Mac says whose it is, whatever its words are.
        let named = try! JSONDecoder().decode(RemoteApproval.self, from: Data(#"{"id":"ap","summary":"Team · Sol: ls","detail":"","memberID":"m2","memberName":"Sol"}"#.utf8))
        XCTAssertEqual([CompanionApprovalWords(named).member, CompanionApprovalWords(named).action], ["Sol", "ls"])
        XCTAssertEqual(lanes([], ["team": team([member("m1", "working"), member("m2", "working")])], approval: named).lanes.map(\.state), [.working, .asks])
        // A Mac before it cut the words at 500 characters and did not say so.
        XCTAssertTrue(RemoteApproval(id: "ap", summary: String(repeating: "x", count: 500), detail: "").isCut)
        XCTAssertFalse(named.isCut)
        // A solo chat's own approval stops its one lane.
        let solo = lanes([row("u", "user", at: 0)], approval: RemoteApproval(id: "ap", summary: "Run in /x:\nls", detail: ""))
        XCTAssertEqual(solo.lanes[0].state, .asks); XCTAssertEqual(solo.lanes[0].asks, "ls"); XCTAssertEqual(solo.needs.map(\.id), ["approval:ap"])
    }

    func testHelpersFollowTheLaneTheyWorkFor() {
        let agents: [[String: Any]] = [["id": "a", "label": "Sonnet 5.6", "route": "claude/sonnet", "status": "working", "memberID": "m2", "task": "Look it up", "entries": [["id": "x", "time": 7]]],
                                       ["id": "b", "label": "Haiku", "route": "claude/haiku", "status": "working"], ["id": "c", "label": "Haiku", "route": "claude/haiku", "status": "done"]]
        let read = lanes([row("u", "user", at: 0)], ["team": team([member("m1", "working"), member("m2", "working")]), "agents": agents])
        XCTAssertEqual(read.lanes.map(\.id), ["m1", "m2", "helper:a", "helper:b"], "one the Mac does not place stands after the members")
        XCTAssertEqual(read.lanes[2].parent, "m2"); XCTAssertEqual(read.lanes[2].task?.title, "Look it up"); XCTAssertEqual(read.lanes[2].started, 7)
        XCTAssertNil(read.lanes[3].parent)
        XCTAssertEqual(lanes([row("u", "user", at: 0)], ["agents": agents]).lanes.map(\.parent), [nil, "solo", "solo"])
    }

    func testAnEndedPanelAnswersInTheBosssWords() {
        let entries = [row("u", "user", at: 0), row("boss", at: 50, member: "b", text: "All done."), row("late", at: 55, member: "m", text: "Mine too.")]
        let read = lanes(entries, ["team": team([member("b", "done", ["rank": "boss"]), member("m", "done")], ["status": "done"])], busy: false)
        XCTAssertEqual(read.answer?.id, "boss"); XCTAssertEqual(ChatLaneRules.summary(read.lanes), "Nobody is working")
    }

    /// A long run while others work folds away; nothing folds once nobody does.
    func testManyAtRestFoldWhileOthersWork() {
        func list(_ states: [String], busy: Bool = true) -> ChatLaneListing<CompanionLane> {
            ChatLaneRules.listing(lanes([], ["team": team(states.enumerated().map { member("m\($0.offset)", $0.element) })], busy: busy).lanes)
        }
        XCTAssertEqual(list(["working", "waiting", "waiting", "waiting", "done"]).waiting.count, 3)
        XCTAssertEqual(list(["working", "waiting", "waiting", "waiting", "done"]).shown.map(\.id), ["m0", "m4"])
        XCTAssertEqual(list(["done", "done", "done"], busy: false).shown.count, 3)
    }

    func testAMessageAsALine() {
        XCTAssertEqual(ChatLaneRules.preview("## Found it\n\n```swift\nlet x = 1\n```\n> The sun is **low**.\n---\nNext."), "Found it The sun is **low**. Next.")
        XCTAssertEqual([ChatLaneRules.clock(247), ChatLaneRules.clock(3_847), ChatLaneRules.span(42), ChatLaneRules.span(4_320)], ["04:07", "01:04:07", "42s", "1h 12m"])
    }
}
