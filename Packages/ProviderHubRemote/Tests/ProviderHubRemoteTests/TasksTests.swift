import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// The Tasks board's companion half (extension 7): the `tasks` and
/// `teamTasks` panels as Core decodes them, the panel kept across selection,
/// the commands both companions send, and a task created with a photo.
final class TasksTests: XCTestCase {
    private let team = String(repeating: "e", count: 32)
    private let task = String(repeating: "a", count: 32)

    private var board: [String: Any] {
        ["version": 1, "limit": 2, "ceiling": 16, "running": 1, "archived": 3,
         "inbox": [["id": task, "title": "Fix the login", "detail": "It fails", "workspace": ["path": "/work/app", "name": "app"],
                    "references": [["id": "r1", "kind": "image", "name": "shot.jpg", "size": 12],
                                   ["id": "r2", "kind": "link", "name": "Issue", "url": "https://example.com/1"]], "updated": 1_767_225_600]],
         "teams": [
            ["chat": "b" + String(repeating: "0", count: 31), "title": "Idle crew", "state": "idle", "approvalMode": "manual", "mode": "task",
             "enabled": true, "busy": false, "held": 0, "folders": [], "members": [], "approval": NSNull(), "counts": [:], "tasks": [], "updated": 1],
            ["chat": team, "title": "Crew", "state": "needsApproval", "waitReason": "", "failure": "", "approvalMode": "yolo", "mode": "contribution",
             "enabled": true, "busy": true, "held": 1, "folders": [["path": "/work/app", "name": "app"]],
             "members": [["id": "m1", "name": "Sol", "choice": "codex/sol|acct", "route": "codex/sol", "status": "working", "failure": ""],
                         ["id": "m2", "name": "Luna", "choice": "codex/luna|acct", "route": "codex/luna", "status": "ready", "failure": ""]],
             "approval": ["id": String(repeating: "1", count: 32), "summary": "Run tests", "detail": "pytest", "member": "Sol"],
             "counts": ["pending": 2, "in_progress": 1, "blocked": 0, "paused": 0, "completed": 1, "unassigned": 1],
             "tasks": [["id": "t1", "title": "Write docs", "owner": "m1", "ownerName": "Sol", "status": "in_progress", "source": "member", "delivery": NSNull()],
                       ["id": "t2", "title": "Held one", "owner": "", "ownerName": "", "status": "pending", "source": "user", "delivery": "held"],
                       ["id": "t3", "title": "Done", "owner": "m1", "ownerName": "Sol", "status": "completed", "source": "user", "delivery": "sent"]],
             "updated": 1_767_225_600],
            ["chat": "c" + String(repeating: "0", count: 31), "title": "Queued crew", "state": "queued",
             "waitReason": "The board starts up to 2 Teams at once.", "held": 2]],
         "request": "req", "created": task]
    }

    private func store(extension version: Int = 7) throws -> CompanionStore {
        var store = CompanionStore()
        try store.receive(["method": "session.snapshot", "params": ["cursor": 0, "chats": [], "selected": ["id": "a", "entries": []],
                                                                     "controls": ["version": 1, "extensionVersion": version]]])
        try store.receive(["method": "session.delta", "params": ["cursor": 1, "event": ["event": "control", "chat": NSNull(), "panel": "tasks", "value": board, "notice": ""]]])
        return store
    }

    func testTheTasksPanelDecodesIntoTheBoard() throws {
        let store = try store()
        XCTAssertTrue(store.tasksAvailable)
        XCTAssertFalse(try self.store(extension: 6).tasksAvailable, "hosts before extension 7 have no board")
        let board = try XCTUnwrap(store.tasksBoard)
        XCTAssertEqual(board.limit, 2); XCTAssertEqual(board.ceiling, 16); XCTAssertEqual(board.running, 1); XCTAssertEqual(board.archived, 3)
        XCTAssertEqual(board.request, "req"); XCTAssertEqual(board.created, task)
        let inbox = try XCTUnwrap(board.inbox.first)
        XCTAssertEqual(inbox.workspace, RemoteFolder(path: "/work/app", name: "app"))
        XCTAssertEqual(inbox.references.map(\.kind), ["image", "link"])
        XCTAssertEqual(inbox.references[1].url, "https://example.com/1")
        XCTAssertEqual(inbox.expectedUpdated, 1_767_225_600)
        XCTAssertEqual(board.orderedTeams.map(\.title), ["Crew", "Queued crew", "Idle crew"], "needs approval, failed, working, queued, idle")
        let crew = try XCTUnwrap(board.team(team))
        XCTAssertEqual(crew.state, .needsApproval)
        XCTAssertEqual(crew.approval?.member, "Sol")
        XCTAssertEqual(crew.members.map(\.name), ["Sol", "Luna"])
        XCTAssertEqual(crew.unassigned.map(\.id), ["t2"])
        XCTAssertEqual(crew.current(of: "m1")?.id, "t1")
        XCTAssertEqual(crew.heldTasks.map(\.id), ["t2"])
        XCTAssertNil(crew.tasks[0].delivery)
        XCTAssertEqual(crew.counts["unassigned"], 1)
        XCTAssertEqual(board.team("c" + String(repeating: "0", count: 31))?.waitReason, "The board starts up to 2 Teams at once.")
        XCTAssertEqual(board.held, 3); XCTAssertEqual(board.queued, 1); XCTAssertEqual(board.approvals.map(\.chat), [team])
        XCTAssertEqual(board.limitChoices.first!, nil); XCTAssertEqual(board.limitChoices.last!, 16); XCTAssertEqual(board.limitChoices.count, 17)
        XCTAssertNil(RemoteTasksBoard(.null))
        var refused = store
        try refused.receive(["method": "session.delta", "params": ["cursor": 2, "event": ["event": "control", "chat": NSNull(), "panel": "tasks",
                                                                    "value": self.board, "notice": "Choose a Team on the board."]]])
        XCTAssertEqual(refused.notices, [], "a refusal the Mac's own sheet asked for is not the phone's notice")
    }

    func testActivityDecodesInHostOrderAndResolvesChatsIndependentlyOfTeamMembership() throws {
        var store = try store()
        XCTAssertEqual(store.tasksBoard?.activity, [], "Older hosts omit activity")
        let lanes: [[String: Any]] = [["owner": "m1", "name": "Sol", "kind": "tasks", "title": "Fix", "status": "blocked", "done": 1, "total": 3, "updated": 19],
                                      ["owner": "m1", "name": "Sol", "kind": "todos", "title": "Review", "status": "completed", "done": 1, "total": 1]]
        var panel = board
        panel["activity"] = [["chat": "b", "title": "Crew", "active": true, "updated": 20, "folders": [["path": "/work/art"]], "lanes": lanes],
                             ["chat": "a", "title": "Crew", "lanes": [lanes[1]]], ["title": "Missing ID", "lanes": lanes]]
        try store.receive(["method": "session.delta", "params": ["cursor": 2, "event": ["event": "control", "panel": "tasks", "value": panel]]])
        let board = try XCTUnwrap(store.tasksBoard)
        XCTAssertEqual(board.activity.map(\.chat), ["b", "a"])
        XCTAssertTrue(board.contains(chat: team)); XCTAssertTrue(board.contains(chat: "b")); XCTAssertFalse(board.contains(chat: "missing"))
        XCTAssertNil(board.team("b")); XCTAssertNil(board.thread(team))
        let thread = try XCTUnwrap(board.thread("b"))
        XCTAssertEqual(thread.stateLabel, "Running"); XCTAssertEqual(thread.updated, 20)
        XCTAssertEqual(thread.folders.first?.name, "art")
        XCTAssertEqual(thread.lanes.map(\.progress), ["1 of 3 tasks done", "1 of 1 to-do done"])
        XCTAssertEqual(Set(thread.lanes.map(\.id)).count, 2)
        XCTAssertEqual(thread.lanes.first?.updated, 19)
        XCTAssertEqual(board.thread("a")?.stateLabel, "Work complete")
        XCTAssertTrue(store.chats.isEmpty)
        XCTAssertEqual(store.chatForCode("b")?.workspace, "/work/art")
        XCTAssertEqual(store.chatForCode(team)?.pendingApproval, true)
        XCTAssertNil(store.chatForCode("missing"))
        XCTAssertEqual(board.running, 1, "Read-only activity leaves the host's scheduled count intact")
    }

    func testCardsInterleaveChatStateAndDrawABoardTeamOnce() throws {
        var panel = board
        func activity(_ id: String, _ status: String, running: Bool = false) -> [String: Any] {
            ["chat": id, "title": id, "active": running, "lanes": [["kind": "tasks", "status": status, "done": 0, "total": 1]]]
        }
        panel["activity"] = [activity(team, "paused"), activity("running", "in_progress", running: true), activity("blocked", "blocked")]
        let value = try JSONDecoder().decode(RemoteValue.self, from: JSONSerialization.data(withJSONObject: panel))
        let cards = try XCTUnwrap(RemoteTasksBoard(value)).orderedCards
        XCTAssertEqual(cards.prefix(3).map(\.id), [team, "blocked", "running"])
        XCTAssertEqual(cards.filter { $0.id == team }.count, 1)
    }

    private func value(_ json: [String: Any]) throws -> RemoteValue {
        try JSONDecoder().decode(RemoteValue.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testTheBoardIsReadByTheMacsProjects() throws {
        func chat(_ id: String, _ place: Int?, _ status: String = "completed", _ done: Int = 1, active: Bool = false, asks: String? = nil, updated: Int = 1) -> [String: Any] {
            var row: [String: Any] = ["chat": id, "title": id, "active": active, "updated": updated, "folders": [],
                                      "lanes": [["kind": "todos", "owner": "", "name": "This chat", "title": "Item", "status": status, "done": done, "total": 1]]]
            if let place { row["place"] = place }
            if let asks { row["asks"] = asks }
            return row
        }
        func crew(_ id: String, _ place: Int, _ state: String, counts: [String: Int]) -> [String: Any] {
            ["chat": id, "title": id, "state": state, "failure": state == "failed" ? "No balance" : "", "place": place, "counts": counts]
        }
        let panel: [String: Any] = [
            "version": 1, "projects": [["id": "/a", "name": "A"], ["id": "/b", "name": "B"], ["id": "/empty", "name": "Empty"]],
            "inbox": [["id": task, "title": "To do", "place": 1], ["id": "x", "title": "Unplaced"]],
            "teams": [crew("ready", 0, "idle", counts: ["pending": 1, "completed": 1]), crew("over", 0, "idle", counts: ["pending": 0, "completed": 3]),
                      crew("broke", 1, "failed", counts: ["pending": 1])],
            "activity": [chat("old", 0), chat("new", 0, updated: 9), chat("rest", 0, "pending", 0, updated: 5), chat("asks", 0, "in_progress", 0, active: true, asks: "approval"),
                         chat("held", 0, "blocked", 0), chat("run", 1, "in_progress", 0, active: true), chat("far", 99)]]
        let board = try XCTUnwrap(RemoteTasksBoard(value(panel)))
        let sections = board.sections
        XCTAssertEqual(sections.map(\.project.name), ["A", "B", "Other"], "the Mac's order; an empty one is left out; what the Mac did not place is last")
        XCTAssertEqual(sections[0].live.map(\.id), ["asks", "held", "ready"], "an idle Team keeps its card")
        XCTAssertEqual(sections[0].quiet.map(\.id), ["new", "rest", "old", "over"], "latest first; a finished Team folds")
        XCTAssertEqual(sections[0].summary, "2 need you · 1 ready")
        XCTAssertEqual(sections[0].quietSummary, "1 idle · 3 finished")
        XCTAssertEqual(sections[1].summary, "1 needs you · 1 working · 1 to do")
        XCTAssertEqual(sections[1].inbox.map(\.id), [task])
        XCTAssertEqual(sections[2].summary, "1 to do"); XCTAssertEqual(sections[2].quiet.map(\.id), ["far"])
        XCTAssertEqual(sections.flatMap { $0.live + $0.quiet }.count, board.orderedCards.count, "every card is in one project")
        XCTAssertEqual(board.calls.map(\.card.id), ["asks", "broke", "held"], "something to answer, then what failed or is held up")
        XCTAssertEqual(board.calls.map { $0.card.call }, ["Needs your approval", "No balance", "Blocked: Item"])
        XCTAssertEqual(board.calls.map(\.project), ["A", "B", "A"])
        XCTAssertEqual(sections[0].quiet.last?.progress, "3 of 3")
        XCTAssertEqual(board.thread("asks")?.stateLabel, "Needs your approval")
        // A Mac from before the board was grouped.
        XCTAssertEqual(try XCTUnwrap(self.store().tasksBoard).sections.count, 0)
    }

    func testFinishedTasksAreGroupedWhereTheMacSaysTheirProject() throws {
        let result: [String: Any] = ["projects": [["id": "/a", "name": "A"], ["id": "/b", "name": "B"]],
                                     "rows": [["id": "1", "title": "one", "place": 1], ["id": "2", "title": "two", "place": 0],
                                              ["id": "3", "title": "three", "place": 1], ["id": "4", "title": "four"]]]
        let groups = RemoteArchivedTask.sections(RemoteArchivedTask.rows(try value(result)))
        XCTAssertEqual(groups.map(\.name), ["A", "B", "Other"])
        XCTAssertEqual(groups.map { $0.rows.map(\.id) }, [["2"], ["1", "3"], ["4"]])
        let old = RemoteArchivedTask.sections(RemoteArchivedTask.rows(try value(["rows": [["id": "1", "title": "one"]]])))
        XCTAssertEqual(old.count, 1); XCTAssertNil(old[0].name)
        XCTAssertTrue(RemoteArchivedTask.sections([]).isEmpty)
    }

    func testTheBoardSurvivesSelectionAndTeamTasksDoNot() throws {
        var store = try store()
        try store.receive(["method": "session.delta", "params": ["cursor": 2, "event": ["event": "control", "chat": "a", "panel": "teamTasks", "value": [
            "version": 1, "enabled": true, "onBoard": true, "held": 1, "counts": ["pending": 1],
            "members": [["id": "m1", "name": "Sol", "choice": "codex/sol|acct", "route": "codex/sol", "status": "ready"]],
            "tasks": [["id": "t2", "title": "Held one", "owner": "", "status": "pending", "source": "user", "delivery": "held",
                       "detail": "More", "references": [["id": "r", "kind": "file", "name": "a.txt", "size": 1]], "pins": 2, "pinned": [["id": "p1", "kind": "post", "label": "Plan"]],
                       "updated": 10, "completedAt": NSNull()],
                      // A row the Mac shortened: missing keys read as their defaults.
                      ["id": "t9", "title": "Short", "owner": "m1", "status": "blocked"]]], "notice": ""]]])
        let tasks = try XCTUnwrap(store.teamTasks)
        XCTAssertTrue(tasks.onBoard)
        XCTAssertEqual(tasks.tasks[0].pins, 2)
        XCTAssertEqual(tasks.tasks[0].pinned.map(\.id), ["p1"], "pin ids arrive so a companion can unpin")
        let unpin = RemoteTasksCommand.unpin(chat: "a", task: tasks.tasks[0], pin: "p1")
        XCTAssertEqual(unpin.action, "team_task_user")
        XCTAssertEqual(unpin.arguments?["unpin"], .string("p1"))
        XCTAssertEqual(tasks.tasks[0].references.first?.size, 1)
        XCTAssertEqual(tasks.tasks[1].detail, "")
        XCTAssertNil(tasks.tasks[1].delivery)
        XCTAssertEqual(tasks.tasks(of: "m1").map(\.id), ["t9"])
        try store.receive(["method": "session.delta", "params": ["cursor": 3, "event": ["event": "snapshot", "chat": "b", "id": "b", "entries": []]]])
        XCTAssertNil(store.teamTasks, "chat-bound: another chat's inspector has its own")
        XCTAssertEqual(store.tasksBoard?.teams.count, 3, "the board belongs to no chat")
        try store.receive(["method": "session.delta", "params": ["cursor": 4, "event": ["event": "control", "chat": "b", "panel": "teamTasks", "value": NSNull(), "notice": ""]]])
        XCTAssertNil(store.teamTasks, "a chat without a Team")
    }

    func testFromTasksEntriesAreMarked() throws {
        var store = CompanionStore()
        try store.receive(["method": "session.snapshot", "params": ["cursor": 0, "chats": [], "selected": ["id": "a", "entries": [
            ["id": "u1", "role": "user", "text": "From the Tasks board:", "fromTasks": true], ["id": "u2", "role": "user", "text": "Hi"]]]]])
        XCTAssertEqual(store.entries.map(\.fromTasks), [true, false])
    }

    func testCommandsAreGlobalChatControlsWithTheirArguments() {
        func check(_ command: RemoteCommand, _ action: String, _ arguments: [String: RemoteValue], chat: String? = nil,
                   file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(command.method, "chat.control", file: file, line: line)
            XCTAssertEqual(command.action, action, file: file, line: line)
            XCTAssertEqual(command.arguments, arguments, file: file, line: line)
            XCTAssertEqual(command.chat, chat, file: file, line: line)
        }
        check(RemoteTasksCommand.subscribe(), "remote_tasks", [:])
        check(RemoteTasksCommand.archive(), "remote_tasks_archive", [:])
        check(RemoteTasksCommand.uploadBegin(upload: task, name: "a.jpg", size: 3, sha256: "ff"), "task_upload_begin",
              ["upload": .string(task), "name": .string("a.jpg"), "size": .number(3), "sha256": .string("ff")])
        check(RemoteTasksCommand.uploadChunk(upload: task, offset: 0, data: "YWJj"), "task_upload_chunk",
              ["upload": .string(task), "offset": .number(0), "data": .string("YWJj")])
        check(RemoteTasksCommand.uploadFinish(upload: task), "task_upload_finish", ["upload": .string(task)])
        check(RemoteTasksCommand.uploadDrop(upload: task), "task_upload_drop", ["upload": .string(task)])
        check(RemoteTasksCommand.create(title: "T", detail: "D", workspace: "/w", uploads: [task], links: [RemoteTaskLink(url: "https://x.test", name: "X")]),
              "task_create", ["title": .string("T"), "detail": .string("D"), "workspace": .string("/w"), "uploads": .array([.string(task)]),
                              "links": .array([.object(["url": .string("https://x.test"), "name": .string("X")])])])
        check(RemoteTasksCommand.create(title: "T", team: team, owner: "m1"), "task_create",
              ["title": .string("T"), "detail": .string(""), "uploads": .array([]), "links": .array([]), "team": .string(team), "owner": .string("m1")])
        check(RemoteTasksCommand.update(task: task, expectedUpdated: 10, title: "New"), "task_update",
              ["task": .string(task), "expectedUpdated": .number(10), "title": .string("New")])
        check(RemoteTasksCommand.update(task: "t2", team: team, expectedUpdated: 10, detail: ""), "task_update",
              ["task": .string("t2"), "team": .string(team), "expectedUpdated": .number(10), "detail": .string("")])
        check(RemoteTasksCommand.give(task: task, team: team, owner: "m1"), "task_give", ["task": .string(task), "team": .string(team), "owner": .string("m1")])
        check(RemoteTasksCommand.takeBack(task: "t2", team: team), "task_take_back", ["task": .string("t2"), "team": .string(team)])
        check(RemoteTasksCommand.delete(task: task), "task_delete", ["task": .string(task)])
        check(RemoteTasksCommand.delete(task: "t2", team: team), "task_delete", ["task": .string("t2"), "team": .string(team)])
        check(RemoteTasksCommand.sendNow(team: team), "task_send_now", ["team": .string(team)])
        check(RemoteTasksCommand.assign(team: team, task: "t1", owner: "", expectedOwner: "m1"), "task_assign",
              ["team": .string(team), "task": .string("t1"), "owner": .string(""), "expectedOwner": .string("m1")])
        check(RemoteTasksCommand.createTeam(name: "Crew", folders: ["/w"], approvalMode: "manual", members: [.object(["choice": .string("a|b")])]),
              "team_create", ["name": .string("Crew"), "folders": .array([.string("/w")]), "approvalMode": .string("manual"),
                              "members": .array([.object(["choice": .string("a|b")])])])
        check(RemoteTasksCommand.boardAdd(team: team), "board_add", ["team": .string(team)])
        check(RemoteTasksCommand.boardRemove(team: team), "board_remove", ["team": .string(team)])
        check(RemoteTasksCommand.boardLimit(nil), "board_limit", ["limit": .null])
        check(RemoteTasksCommand.boardLimit(4), "board_limit", ["limit": .number(4)])
        check(RemoteTasksCommand.approve(team: team, approval: "11", allow: false), "board_approve",
              ["team": .string(team), "approval": .string("11"), "allow": .bool(false)])
        let row = RemoteTaskItem(.object(["id": .string("t1"), "title": .string("x"), "owner": .string("m1")]))
        check(RemoteTasksCommand.changeTeamTask(chat: "a", task: row, owner: "m2"), "team_task_user",
              ["task": .string("t1"), "expectedOwner": .string("m1"), "owner": .string("m2")], chat: "a")
        check(RemoteTasksCommand.addTeamTask(chat: "a", title: "Add"), "team_task_user", ["title": .string("Add"), "owner": .string("")], chat: "a")
    }

    @MainActor
    func testANewTaskStagesItsPhotoThenCreatesTheTask() async throws {
        final class Transport: CompanionTransport {
            var sent: [RemoteCommand] = []
            func connect(text: String) {}
            func disconnect() {}
            func snapshot() {}
            func send(_ command: RemoteCommand) { sent.append(command) }
        }
        let suite = "companion-tasks-test-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = Transport()
        let model = CompanionModel(preferences: preferences, transport: transport)
        model.status = "Connected"
        model.receiveRemote(["method": "session.snapshot", "params": ["cursor": 0, "chats": [], "selected": NSNull(),
                                                                       "controls": ["version": 1, "extensionVersion": 7]]])
        XCTAssertTrue(model.tasksAvailable)
        model.subscribeTasks()
        XCTAssertEqual(transport.sent.last?.action, "remote_tasks")
        XCTAssertNil(transport.sent.last?.chat)
        let photo = RemoteDraftAttachment(name: "Photo.jpg", data: Data(repeating: 7, count: 20 * 1024))
        let creating = Task { @MainActor in
            try await model.createTask(title: "Fix it", detail: "", workspace: "/w", files: [photo], links: [], team: nil, owner: "")
        }
        // Answer each control as the Mac would, in order.
        var answered = transport.sent.count
        var actions: [String] = []
        for _ in 0..<5 {
            for _ in 0..<200 where transport.sent.count == answered { await Task.yield() }
            let command = try XCTUnwrap(transport.sent.last)
            answered = transport.sent.count
            actions.append(command.action ?? "")
            var result: [String: Any] = [:]
            switch command.action {
            case "task_upload_begin": result = ["upload": photo.id, "offset": 0]
            case "task_upload_chunk":
                let offset = command.arguments?["offset"]?.int ?? 0
                let length = Data(base64Encoded: command.arguments?["data"]?.text ?? "")?.count ?? 0
                result = ["upload": photo.id, "offset": offset + length]
            case "task_create":
                XCTAssertEqual(command.arguments?["uploads"], .array([.string(photo.id)]))
                result = ["task": task]
            default: break
            }
            model.receiveRemote(["method": "session.ack", "params": ["requestId": command.requestId, "ok": true, "result": result]])
        }
        XCTAssertEqual(actions, ["task_upload_begin", "task_upload_chunk", "task_upload_chunk", "task_upload_finish", "task_create"])
        let created = try await creating.value
        XCTAssertEqual(created, task)
    }
}
