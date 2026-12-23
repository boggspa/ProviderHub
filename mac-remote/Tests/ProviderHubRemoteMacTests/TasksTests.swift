import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The Tasks board (PLAN.md §15.7) as the remote reads, draws and asks for
/// it, from the fixtures: no host has served it yet.
final class TasksTests: RemoteTestCase {
    private func boardView(_ model: RemoteModel, width: CGFloat = 860) -> TasksBoardView {
        let view = TasksBoardView()
        view.frame = NSRect(x: 0, y: 0, width: width, height: 700)
        view.update(BoardState(board: model.board, models: model.models, connected: true, available: true))
        return view
    }

    private func controller(_ model: RemoteModel) -> MainWindowController {
        MainWindowController(model: model, preferences: defaults(), fixed: true)
    }

    func testTheBoardIsReadFromTheTasksPanelAndOutlivesASelect() throws {
        let (model, transport) = make("tasks")
        XCTAssertTrue(model.tasksAvailable)
        XCTAssertNotNil(control(transport, "remote_tasks"), "a snapshot from a Mac with Tasks asks for the board")
        XCTAssertNil(control(transport, "remote_tasks")?.chat, "the board is global")
        let board = try XCTUnwrap(model.board)
        XCTAssertEqual(board.limit, 3)
        XCTAssertEqual(board.limitChoices.first, .some(nil), "No limit, then 1 to the ceiling")
        XCTAssertEqual(board.limitChoices.compactMap { $0 }, Array(1...16))
        XCTAssertEqual(board.inbox.map(\.title).first, "Fix the seam where the sky dome meets the horizon")
        XCTAssertEqual(board.inbox.first?.images, 2)
        XCTAssertEqual(board.inbox.first?.workspace?.name, "BF2-Rework")
        XCTAssertEqual(board.ordered().map(\.title), ["Release 0.5.72", "Gateway keepalives", "Kamino renderer", "Remote client parity",
                                                      "Water shader", "Docs sweep"])
        XCTAssertEqual(board.ordered(in: Fixtures.workspace).map(\.title), ["Kamino renderer", "Water shader"])
        XCTAssertEqual(board.team(Fixtures.parity)?.tasks.first { $0.title.hasPrefix("Check Big Sur") }?.isHeld, true)
        // The store keeps only its own few controls through a select; the remote keeps the board.
        deliver(model, ["event": "selected", "id": Fixtures.solo, "chat": Fixtures.solo, "entries": [Any](), "hasMore": false, "busy": false])
        XCTAssertEqual(model.board?.teams.count, 6)
        XCTAssertNil(model.teamTaskBoard?.tasks.first, "teamTasks belongs to the chat it came with")
    }

    func testAMacWithoutTasksShowsNoSwitchAndNoBoard() {
        let (model, transport) = make("team")
        XCTAssertFalse(model.tasksAvailable)
        XCTAssertNil(model.board)
        XCTAssertNil(control(transport, "remote_tasks"))
        let window = controller(model)
        defer { window.window?.close() }
        let tasks = NSMenuItem(title: "Tasks", action: #selector(MainWindowController.showTasks(_:)), keyEquivalent: "2")
        XCTAssertFalse(window.validateMenuItem(tasks))
        window.setTasksMode(true)
        XCTAssertFalse(window.tasksMode)
    }

    func testCardsSayWhatTheMacsCardsSay() throws {
        let (model, _) = make("tasks")
        let view = boardView(model)
        let cards = view.cards
        XCTAssertEqual(cards.count, 5, "six Teams, the finished one folded into its project's line")
        let release = try XCTUnwrap(cards.first { $0.shown.first == "Release 0.5.72 · Needs approval" })
        XCTAssertEqual(Array(release.shown.dropFirst().dropLast()),
                       ["Opus: Notarise and staple the build", "Sol: Write the release notes", "Deny | Allow once"])
        XCTAssertTrue(release.shown.last?.hasPrefix("1 of 3 done · ") == true)
        let gateway = try XCTUnwrap(cards.first { $0.shown.first == "Gateway keepalives · Failed" })
        XCTAssertEqual(gateway.shown[1], "Sol: The provider refused the request (402): not enough balance.")
        let water = try XCTUnwrap(cards.first { $0.shown.first == "Water shader · Queued" })
        XCTAssertEqual(water.shown.last, "0 of 2 done · starts when a slot frees")
        XCTAssertTrue(water.shown.contains("Unassigned · 1"))
        let shown = view.header.shown
        XCTAssertEqual(shown.title, "Teams")
        XCTAssertEqual(shown.limit, "Up to 3 at once")
        XCTAssertEqual(shown.filter, "", "the rail picks the project while it shows")
        XCTAssertTrue(shown.summary.contains("1 needs you") && shown.summary.contains("1 failed") && shown.summary.contains("2 working · 1 queued"),
                      shown.summary)
        // Four columns need room; a narrow window stacks one.
        let narrow = boardView(model, width: 420)
        XCTAssertEqual(Set(narrow.cards.map(\.frame.minX)).count, 1)
        XCTAssertEqual(Set(view.cards.map(\.frame.minX)).count, 2)
    }

    func testTheBoardAnswersApprovalsAndOpensTeamsInCode() throws {
        let (model, transport) = make("tasks")
        let window = controller(model)
        defer { window.window?.close() }
        window.setTasksMode(true)
        XCTAssertTrue(window.tasksMode)
        XCTAssertEqual(window.tasks.board.cards.count, 5)
        let release = try XCTUnwrap(window.tasks.board.cards.first { $0.shown.first?.hasPrefix("Release") == true })
        release.onDecide?(true)
        let approve = try XCTUnwrap(control(transport, "board_approve"))
        XCTAssertNil(approve.chat)
        XCTAssertEqual(approve.arguments?["team"]?.text, Fixtures.release)
        XCTAssertEqual(approve.arguments?["approval"]?.text, Fixtures.hex("a9"))
        XCTAssertEqual(approve.arguments?["allow"], .bool(true))
        let kamino = try XCTUnwrap(window.tasks.board.cards.first { $0.shown.first?.hasPrefix("Kamino") == true })
        kamino.onOpen?()
        XCTAssertEqual(transport.sent.last { $0.method == "chat.select" }?.chat, Fixtures.kamino)
        XCTAssertFalse(window.tasksMode, "Open in Code goes back to Code")
        // ⌘2 and ⌘1 switch, and ⌘N follows the part on screen.
        let new = NSMenuItem(title: "New Chat…", action: #selector(MainWindowController.newChat(_:)), keyEquivalent: "n")
        window.showTasks(nil)
        _ = window.validateMenuItem(new)
        XCTAssertEqual(new.title, "New Task…")
        window.showCode(nil)
        _ = window.validateMenuItem(new)
        XCTAssertEqual(new.title, "New Chat…")
    }

    func testAnOpenedTeamHasLanesThatReassign() throws {
        let (model, transport) = make("tasks")
        let window = controller(model)
        defer { window.window?.close() }
        window.setTasksMode(true)
        let board = window.tasks.board
        board.expand(Fixtures.kamino)
        let lanes = board.lanes
        XCTAssertEqual(lanes.count, 4, "Unassigned, then Sol, Opus and Medium")
        XCTAssertEqual(lanes[0].listed, ["Capture Kamino at dusk", "Check the water shader against −8 m"])
        let sol = try XCTUnwrap(lanes.first { $0.kind != .unassigned && $0.listed.contains("Read the sun direction from the sky file") })
        XCTAssertEqual(sol.listed, ["Read the sun direction from the sky file", "Convert quaternions to simd order", "Read the msh placement format"])
        let task = try XCTUnwrap(model.board?.team(Fixtures.kamino)?.unassigned.first)
        let menu = lanes[0].menu(for: task)
        XCTAssertEqual(menu.items.map(\.title), ["Assign to"], "a sent task can only move")
        let people = try XCTUnwrap(menu.items.first?.submenu)
        XCTAssertEqual(people.items.map(\.title), ["Unassigned", "Sol", "Opus", "Medium"])
        people.performActionForItem(at: 2)
        let assign = try XCTUnwrap(control(transport, "task_assign"))
        XCTAssertEqual(assign.arguments?["team"]?.text, Fixtures.kamino)
        XCTAssertEqual(assign.arguments?["task"]?.text, task.id)
        XCTAssertEqual(assign.arguments?["owner"]?.text, "m2")
        XCTAssertEqual(assign.arguments?["expectedOwner"]?.text, "")
        // A task given from the board and not yet posted can come back.
        board.expand(Fixtures.parity)
        let held = try XCTUnwrap(model.board?.team(Fixtures.parity)?.tasks.first { $0.isHeld })
        XCTAssertEqual(board.lanes[0].menu(for: held).items.map(\.title),
                       ["Assign to", "", "Edit Task…", "Send Held Tasks Now", "Take Back to Inbox", "Delete Task"])
        board.lanes[0].menu(for: held).performActionForItem(at: 4)
        XCTAssertEqual(control(transport, "task_take_back")?.arguments?["task"]?.text, held.id)
        board.expand(nil)
        XCTAssertEqual(board.header.shown.title, "Teams")
    }

    func testChatActivityRoundTripUsesTheChatIDEvenWithMatchingTitles() throws {
        let (model, transport) = make("tasks")
        let offList = String(repeating: "ed", count: 16)
        XCTAssertFalse(model.store.chats.contains { $0.id == offList })
        let first: [String: Any] = ["kind": "tasks", "owner": "m1", "name": "Sol", "title": "Fix the seam", "status": "blocked", "done": 1, "total": 3]
        let second: [String: Any] = ["kind": "todos", "owner": "m1", "name": "Sol", "title": "Review", "status": "pending", "done": 0, "total": 1]
        func activity(_ chat: String, folder: String) -> [String: Any] {
            ["chat": chat, "title": "Renderer", "active": true, "folders": [["path": folder]], "lanes": [first, second]]
        }
        let board = ["activity": [activity(offList, folder: "/work/art"), activity(Fixtures.team, folder: "/work/models")]]
        deliver(model, ["event": "control", "panel": "tasks", "value": board])
        let window = controller(model)
        defer { window.window?.close() }
        window.setTasksMode(true)
        let view = window.tasks.board
        let cards = views(ChatActivityCard.self, in: view)
        XCTAssertEqual(cards.map(\.thread.chat), [offList, Fixtures.team])
        view.header.onFolder?("/work/art")
        let filtered = views(ChatActivityCard.self, in: view)
        XCTAssertEqual(filtered.map(\.thread.chat), [offList])
        let compact = try XCTUnwrap(filtered.first)
        XCTAssertFalse(views(NSTextField.self, in: compact).contains { $0.stringValue == "Review" })
        let details = try XCTUnwrap(views(NSButton.self, in: compact).first { $0.title.contains("Renderer") })
        details.performClick(nil)
        XCTAssertEqual(view.expanded, offList)
        let expanded = try XCTUnwrap(views(ChatActivityCard.self, in: view).first)
        XCTAssertTrue(views(NSTextField.self, in: expanded).contains { $0.stringValue == "Review" })
        try XCTUnwrap(views(OpenInCodeButton.self, in: expanded).first).performClick(nil)
        XCTAssertFalse(window.tasksMode)
        XCTAssertEqual(transport.sent.last { $0.method == "chat.select" }?.chat, offList)
        deliver(model, ["event": "selected", "id": Fixtures.team, "chat": Fixtures.team, "entries": [Any]()])
        XCTAssertEqual(model.selectedChat?.id, offList, "A late response for the previous chat cannot redirect Code")
        deliver(model, ["event": "selected", "id": offList, "chat": offList, "entries": [Any](), "hasMore": false, "busy": false])
        let content = try XCTUnwrap(window.window?.contentView)
        let inspector = try XCTUnwrap(views(InspectorView.self, in: content).first)
        if inspector.isHidden { window.toggleInspector(nil) }
        content.layoutSubtreeIfNeeded()
        inspector.show(.team)
        inspector.update(model)
        inspector.layoutSubtreeIfNeeded()
        try XCTUnwrap(views(TextButton.self, in: inspector).first { $0.title == "View in Tasks" }).performClick(nil)
        XCTAssertTrue(window.tasksMode)
        XCTAssertEqual(view.expanded, offList)
        XCTAssertNil(control(transport, "board_add"))
        view.update(BoardState(board: RemoteTasksBoard(.object([:])), connected: true, available: true))
        XCTAssertNil(view.expanded)
        XCTAssertNil(view.folder)
    }

    func testTheTaskSheetGivesATaskToATeamMember() throws {
        let (model, transport) = make("tasks")
        let sheet = TaskSheet(model: model, draft: TaskDraft())
        XCTAssertEqual(sheet.primaryTitle, "Add to Inbox")
        XCTAssertEqual(sheet.shownChoices.first, "Inbox")
        XCTAssertEqual(sheet.shownChoices.count, 5, "the Inbox, the three most recent Teams, and another")
        XCTAssertEqual(sheet.shownChoices.last, "Another Team")
        sheet.setTitle("Fix the horizon seam")
        sheet.choose(team: Fixtures.kamino)
        sheet.choose(owner: "m2")
        XCTAssertEqual(sheet.primaryTitle, "Send to Team")
        sheet.submit()
        let create = try XCTUnwrap(control(transport, "task_create"))
        XCTAssertNil(create.chat)
        XCTAssertEqual(create.arguments?["title"]?.text, "Fix the horizon seam")
        XCTAssertEqual(create.arguments?["team"]?.text, Fixtures.kamino)
        XCTAssertEqual(create.arguments?["owner"]?.text, "m2")
        XCTAssertEqual(create.arguments?["uploads"], .array([]))
        // An Inbox task: its words are saved first, then it is given.
        let inbox = try XCTUnwrap(model.board?.inbox.first)
        var draft = TaskSheet.draft(editing: inbox)
        draft.team = Fixtures.water
        let edit = TaskSheet(model: model, draft: draft)
        XCTAssertTrue(edit.shownChoices.contains("Water shader"), "the chosen Team always shows")
        edit.submit()
        let update = try XCTUnwrap(control(transport, "task_update"))
        XCTAssertEqual(update.arguments?["task"]?.text, inbox.id)
        XCTAssertEqual(update.arguments?["expectedUpdated"], .number(Double(try XCTUnwrap(inbox.expectedUpdated))))
        XCTAssertNil(control(transport, "task_give"))
        ack(model, update)
        XCTAssertEqual(control(transport, "task_give")?.arguments?["team"]?.text, Fixtures.water)
        // The Mac's refusal is said in the sheet, word for word.
        ack(model, control(transport, "task_give"), ok: false, error: "The Team task list is full.")
    }

    func testTheTeamSheetCreatesATeamFromThePicker() throws {
        let (model, transport) = make("tasks")
        let sheet = TeamSheet(model: model, presets: defaults())
        XCTAssertEqual(sheet.chosenFolders, [Fixtures.workspace])
        sheet.create(.model(choice: "codex/gpt-6.1-sol|", effort: "high", speed: ""))
        XCTAssertNil(control(transport, "team_create"), "a Team needs a name")
        sheet.setName("Sky and water")
        sheet.choose(approval: "accept_edits")
        let seats = [ChatRosterSeat(name: "Sol", choice: "codex/gpt-6.1-sol|", effort: "high", responsibility: "Importer"),
                     ChatRosterSeat(name: "Opus", choice: "claude/opus|", effort: "max")]
        sheet.create(.team(enabled: true, seats: seats, run: ChatRosterRun(mode: "task", minutes: "60")))
        let create = try XCTUnwrap(control(transport, "team_create"))
        XCTAssertNil(create.chat)
        XCTAssertEqual(create.arguments?["name"]?.text, "Sky and water")
        XCTAssertEqual(create.arguments?["folders"], .array([.string(Fixtures.workspace)]))
        XCTAssertEqual(create.arguments?["approvalMode"]?.text, "accept_edits")
        XCTAssertEqual(create.arguments?["members"]?.rows.map { $0["name"].text }, ["Sol", "Opus"])
        XCTAssertEqual(create.arguments?["members"]?.rows.first?["responsibility"].text, "Importer")
        XCTAssertEqual(create.arguments?["execution"]?["minutes"], .number(60))
    }

    func testNewTeamKeepsOneNamedBossAndWorkMode() throws {
        let (model, transport) = make("tasks")
        let sheet = TeamSheet(model: model, presets: defaults())
        sheet.setName("Review")
        let picker = sheet.picker
        // Options can arrive after the sheet opens. Keep the name already typed.
        let name = try XCTUnwrap(views(NSTextField.self, in: picker.view).first { $0.placeholderString == "Member name" })
        name.stringValue = "Scout"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: name))
        deliver(model, ["event": "control", "panel": "options", "value": ["version": 6], "notice": ""])
        sheet.update()
        picker.view.layoutSubtreeIfNeeded()
        let structure = try XCTUnwrap(views(NSSegmentedControl.self, in: picker.view).first { $0.accessibilityLabel() == "Team or Panel" })
        XCTAssertFalse(structure.isHidden)
        structure.selectedSegment = 1
        structure.sendAction(structure.action, to: structure.target)
        let mode = try XCTUnwrap(views(NSPopUpButton.self, in: picker.view).first { $0.accessibilityLabel() == "Work mode" })
        XCTAssertEqual(mode.itemTitles, ["Task", "One contribution"])
        mode.selectItem(at: 1)
        mode.sendAction(mode.action, to: mode.target)
        picker.perform(NSSelectorFromString("commit:"), with: nil)
        let sent = try XCTUnwrap(control(transport, "team_create")?.arguments)
        XCTAssertEqual(sent["members"]?.rows.map { $0["name"].text }, ["Scout"])
        XCTAssertEqual(sent["members"]?.rows.map { $0["rank"].text }, ["boss"])
        XCTAssertEqual(sent["execution"]?["structure"], .string("panel"))
        XCTAssertEqual(sent["execution"]?["mode"], .string("contribution"))
    }

    func testNewTeamAppliesPanelPresetAccordingToOptionsVersion() throws {
        let (panel, _) = make("picker-panel")
        let store = defaults()
        let preset = try XCTUnwrap(ChatTeamPreset(name: "Review", seats: panel.roster.seats, run: panel.roster.run))
        ChatTeamPresets.store([preset], in: store)
        for version in [5, 6] {
            let (model, transport) = make("tasks")
            deliver(model, ["event": "control", "panel": "options", "value": ["version": version], "notice": ""])
            let sheet = TeamSheet(model: model, presets: store)
            sheet.setName("Review")
            let picker = sheet.picker
            let item = try XCTUnwrap(picker.presetsMenu().item(withTitle: "Review"))
            picker.perform(NSSelectorFromString("applyPreset:"), with: item)
            picker.perform(NSSelectorFromString("commit:"), with: nil)
            let sent = try XCTUnwrap(control(transport, "team_create")?.arguments)
            let rows = try XCTUnwrap(sent["members"]).rows
            XCTAssertEqual(rows.map { $0["name"].text }, ["Sol", "Opus", "Medium"])
            XCTAssertTrue(rows.allSatisfy { $0.object["id"] == nil })
            XCTAssertEqual(sent["execution"]?["processes"], .number(8))
            if version == 6 {
                XCTAssertEqual(rows.map { $0["rank"].text }, ["boss", "captain", "member"])
                XCTAssertEqual(sent["execution"]?["structure"], .string("panel"))
            } else {
                XCTAssertTrue(rows.allSatisfy { $0.object["rank"] == nil })
                XCTAssertNil(sent["execution"]?.object["structure"])
            }
        }
    }

    func testTheInspectorShowsTheTeamsTasksAndMovesThem() throws {
        let (model, transport) = make("tasks-team-pane")
        XCTAssertEqual(model.teamTaskBoard?.tasks.count, 8)
        let pane = InspectorView()
        pane.frame = NSRect(x: 0, y: 0, width: 320, height: 2400)
        pane.show(.team)
        pane.update(model)
        pane.layoutSubtreeIfNeeded()
        let lanes = views(TaskLane.self, in: pane)
        XCTAssertEqual(lanes.map(\.bare), [false, true, true, true], "Unassigned as a card, then each member's tasks under its card")
        XCTAssertEqual(lanes.first?.listed, ["Capture Kamino at dusk", "Check the water shader against −8 m"])
        var moved: (RemoteTaskItem, String)?
        pane.onMoveTeamTask = { moved = ($0, $1) }
        let task = try XCTUnwrap(model.teamTaskBoard?.unassigned.first)
        lanes[0].onAssign?(task, "m3")
        XCTAssertEqual(moved?.0.id, task.id)
        XCTAssertEqual(moved?.1, "m3")
        model.moveTeamTask(task, to: "m3")
        let move = try XCTUnwrap(control(transport, "team_task_user"))
        XCTAssertEqual(move.chat, Fixtures.team)
        XCTAssertEqual(move.arguments?["owner"]?.text, "m3")
        XCTAssertEqual(move.arguments?["expectedOwner"]?.text, "")
        // "+ Task" adds to the chat on screen, as the Mac's inspector does.
        model.addTeamTask("Capture the reference frame")
        let add = try XCTUnwrap(control(transport, "team_task_user"))
        XCTAssertEqual(add.chat, Fixtures.team)
        XCTAssertEqual(add.arguments?["title"]?.text, "Capture the reference frame")
    }

    func testTheInboxRailListsTasksAndTheSwitchSaysTasks() {
        let (model, _) = make("tasks")
        let rail = TasksRail()
        rail.frame = NSRect(x: 0, y: 0, width: 252, height: 700)
        rail.update(inbox: model.board?.inbox ?? [], connected: true, connection: ConnectionSummary(tone: .connected, title: "Connected", detail: ""))
        rail.resizeSubviews(withOldSize: rail.bounds.size)
        XCTAssertEqual(rail.listed.count, 4)
        XCTAssertTrue(rail.modes.tasks)
        XCTAssertEqual(TaskMeta.text(model.board!.inbox[1], showsWorkspace: true, showsAge: false), "Provider Hub")
    }

    // MARK: Part 3b

    func testTheBoardAndItsRailAreByProject() throws {
        let (model, transport) = make("tasks")
        let window = controller(model)
        defer { window.window?.close(); UserDefaults.standard.removeObject(forKey: "tasksFoldedProjects") }
        window.setTasksMode(true)
        let view = window.tasks.board, rail = window.tasks.rail
        let before = transport.sent.count
        func lines() -> [BoardLine] { views(BoardLine.self, in: view) }
        func project(_ name: String) throws -> BoardLine {
            try XCTUnwrap(lines().first { if case .project = $0.kind { return $0.title == name } else { return false } })
        }
        // The rail lists the projects in place of the Inbox; the board has each one's to-dos.
        XCTAssertEqual(rail.projectLines.map(\.title), ["All projects", "BF2-Rework", "Provider Hub", "No Folder"])
        XCTAssertEqual(rail.projectLines.map(\.trailing), ["10", "3", "6", "1"])
        XCTAssertEqual(rail.listed, [])
        XCTAssertEqual(views(InboxRow.self, in: view).count, 4)
        XCTAssertEqual(views(TeamCard.self, in: view).count, 5, "the finished Team is folded")
        let calls = lines().filter { if case .call = $0.kind { return true } else { return false } }
        XCTAssertEqual(calls.map(\.title), ["Release 0.5.72", "Gateway keepalives"])
        XCTAssertEqual(calls.map(\.trailing), ["Provider Hub", "Provider Hub"])
        // Folding keeps the header, and is remembered.
        try project("BF2-Rework").onPress?()
        XCTAssertEqual(views(TeamCard.self, in: view).count, 3)
        XCTAssertEqual(view.foldedProjects, [Fixtures.workspace])
        try project("BF2-Rework").onPress?()
        XCTAssertEqual(view.foldedProjects, [])
        // Finished work opens under its line, and a line opens the Team.
        try XCTUnwrap(lines().first { if case .fold = $0.kind { return true } else { return false } }).onPress?()
        try XCTUnwrap(lines().first { $0.title == "Docs sweep" }).onPress?()
        XCTAssertEqual(view.expanded, Fixtures.docs)
        // One project alone: its own cards, and only the other projects' calls.
        rail.projectLines[1].onPress?()
        XCTAssertEqual(view.folder, Fixtures.workspace)
        XCTAssertNil(view.expanded)
        XCTAssertEqual(rail.selected, Fixtures.workspace)
        XCTAssertEqual(Set(views(TeamCard.self, in: view).map(\.team.chat)), [Fixtures.kamino, Fixtures.water])
        XCTAssertEqual(lines().filter { if case .call = $0.kind { return true } else { return false } }.count, 2)
        rail.projectLines[2].onPress?()
        XCTAssertTrue(lines().allSatisfy { if case .call = $0.kind { return false } else { return true } }, "its own cards say it")
        rail.projectLines[0].onPress?()
        XCTAssertNil(view.folder)
        // With the rail hidden the header picks the project.
        view.update(BoardState(board: model.board, connected: true, available: true, railVisible: false))
        XCTAssertEqual(view.header.shown.filter, "All projects")
        XCTAssertEqual(transport.sent.dropFirst(before).map { $0.action ?? $0.method }, [], "looking sends nothing")
    }

    func testDraggingAnInboxTaskGivesItAndALaneTaskMoves() throws {
        let drag = TaskDrag(task: Fixtures.seamTask, team: nil, owner: "")
        XCTAssertEqual(TaskDrag(string: drag.string), drag)
        XCTAssertNil(TaskDrag(string: "nonsense"))
        let (model, transport) = make("tasks")
        let window = controller(model)
        defer { window.window?.close() }
        window.setTasksMode(true)
        let board = window.tasks.board
        let kamino = try XCTUnwrap(board.cards.first { $0.team.chat == Fixtures.kamino })
        XCTAssertFalse(kamino.drops.accept(TaskDrag(task: Fixtures.hex("d1"), team: Fixtures.parity, owner: "p1")),
                       "a Team's task never moves to another Team")
        XCTAssertTrue(kamino.drops.accept(drag))
        let give = try XCTUnwrap(control(transport, "task_give"))
        XCTAssertNil(give.chat)
        XCTAssertEqual(give.arguments?["task"]?.text, Fixtures.seamTask)
        XCTAssertEqual(give.arguments?["team"]?.text, Fixtures.kamino)
        XCTAssertEqual(give.arguments?["owner"]?.text, "")
        board.expand(Fixtures.kamino)
        let opus = try XCTUnwrap(board.lanes.first { $0.owner == "m2" })
        XCTAssertTrue(opus.drops.accept(TaskDrag(task: Fixtures.hex("e5"), team: nil, owner: "")))
        XCTAssertEqual(control(transport, "task_give")?.arguments?["owner"]?.text, "m2", "dropped on a member, given to that member")
        let capture = try XCTUnwrap(model.board?.team(Fixtures.kamino)?.unassigned.first)
        XCTAssertFalse(board.lanes[0].drops.accept(TaskDrag(capture, team: Fixtures.kamino)), "already unassigned")
        XCTAssertTrue(opus.drops.accept(TaskDrag(capture, team: Fixtures.kamino)))
        let assign = try XCTUnwrap(control(transport, "task_assign"))
        XCTAssertEqual(assign.arguments?["owner"]?.text, "m2")
        XCTAssertEqual(assign.arguments?["expectedOwner"]?.text, "")
    }

    func testTheArchiveOpensFromTheRailAndShowsFinishedTasks() throws {
        let (model, transport) = make("tasks")
        let window = controller(model)
        defer { window.window?.close() }
        window.setTasksMode(true)
        window.openArchive()
        let board = window.tasks.board
        XCTAssertNotNil(board.archive)
        XCTAssertEqual(board.header.shown.title, "< Teams")
        let ask = try XCTUnwrap(control(transport, "remote_tasks_archive"))
        XCTAssertNil(ask.chat)
        ack(model, ask, result: ["rows": Fixtures.archive(), "projects": Fixtures.projects])
        XCTAssertEqual(Array(board.archived.prefix(2)), ["Convert quaternions to simd order", "Check every link on providerhub.dev"], "by project, newest first in each")
        XCTAssertEqual(board.archived.count, 5)
        XCTAssertEqual(views(NSTextField.self, in: board).filter { $0.accessibilityIdentifier() == "archive-project" }.map(\.stringValue), ["BF2-Rework  1", "Provider Hub  4"])
        XCTAssertEqual(ArchiveRow.meta(Fixtures.archiveRows()[2], now: Date()), "Kamino renderer · Sol · 1d")
        board.expand(nil)
        XCTAssertNil(board.archive)
        XCTAssertEqual(board.cards.count, 5)
    }

    func testTheChatOnScreenGoesOnAndOffTheBoardFromCode() throws {
        let (model, transport) = make("tasks")
        XCTAssertEqual(model.selectedOnBoard, true, "the Kamino Team chat is on the board")
        let window = controller(model)
        defer { window.window?.close() }
        let item = NSMenuItem(title: "", action: #selector(MainWindowController.toggleBoard(_:)), keyEquivalent: "")
        XCTAssertTrue(window.validateMenuItem(item))
        XCTAssertEqual(item.title, "Remove from Tasks Board")
        window.toggleBoard(nil)
        XCTAssertEqual(control(transport, "board_remove")?.arguments?["team"]?.text, Fixtures.kamino)
        model.setOnBoard(true, chat: Fixtures.solo)
        XCTAssertEqual(control(transport, "board_add")?.arguments?["team"]?.text, Fixtures.solo)
        let pane = InspectorView()
        pane.frame = NSRect(x: 0, y: 0, width: 320, height: 2400)
        pane.show(.team)
        pane.update(model)
        pane.layoutSubtreeIfNeeded()
        var change: Bool?
        pane.onBoardChange = { change = $0 }
        let remove = try XCTUnwrap(views(TextButton.self, in: pane).first { $0.title == "Remove from Board" })
        remove.performClick(nil)
        XCTAssertEqual(change, false)
        // A Mac without Tasks offers neither.
        let (old, _) = make("team")
        XCTAssertNil(old.selectedOnBoard)
    }

    func testHeldTasksAreSentNowOrEditedWhereTheyAre() throws {
        let (model, transport) = make("tasks")
        let window = controller(model)
        defer { window.window?.close() }
        window.setTasksMode(true)
        let board = window.tasks.board
        board.expand(Fixtures.water)
        let water = try XCTUnwrap(model.board?.team(Fixtures.water))
        let held = try XCTUnwrap(water.tasks.first { $0.isHeld && !$0.owner.isEmpty })
        let lane = try XCTUnwrap(board.lanes.first { $0.owner == held.owner })
        let menu = lane.menu(for: held)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Send Held Tasks Now"))
        XCTAssertEqual(control(transport, "task_send_now")?.arguments?["team"]?.text, Fixtures.water)
        // Its words change where it is; an unchanged description is not sent back.
        let sheet = TaskSheet(model: model, draft: TaskSheet.draft(editingHeld: held, team: water.chat))
        XCTAssertEqual(sheet.primaryTitle, "Save")
        sheet.setTitle("Match the water tint to the reference capture")
        sheet.submit()
        let update = try XCTUnwrap(control(transport, "task_update"))
        XCTAssertEqual(update.arguments?["team"]?.text, Fixtures.water)
        XCTAssertEqual(update.arguments?["title"]?.text, "Match the water tint to the reference capture")
        XCTAssertNil(update.arguments?["detail"])
        XCTAssertNil(update.arguments?["workspace"])
        ack(model, update)
        XCTAssertNil(control(transport, "task_give"), "a held task stays with its Team")
        // A description the panel clipped is left alone.
        var long = TaskSheet.draft(editing: try XCTUnwrap(model.board?.inbox.first))
        long.detail = String(repeating: "x", count: 1_000)
        long.sentDetail = long.detail
        long.detailClipped = true
        long.detail += " more"
        model.saveTask(long) { _ in }
        XCTAssertNil(control(transport, "task_update")?.arguments?["detail"])
    }

    func testTheInspectorSetsStatusAndPinsContext() throws {
        let (model, transport) = make("tasks-team-pane")
        deliver(model, ["event": "control", "chat": Fixtures.team, "panel": "blackboard",
                        "value": Fixtures.panels(Fixtures.team, busy: true)["blackboard"] ?? NSNull()])
        let pane = InspectorView()
        pane.frame = NSRect(x: 0, y: 0, width: 320, height: 2400)
        pane.show(.team)
        pane.update(model)
        pane.layoutSubtreeIfNeeded()
        let sol = try XCTUnwrap(views(TaskLane.self, in: pane).first { $0.owner == "m1" })
        XCTAssertTrue(sol.annotates)
        XCTAssertEqual(sol.pins.map(\.kind).first, "post")
        XCTAssertTrue(sol.pins.contains(TaskPin(kind: "todo", ref: "shared:s", label: "Write up the coordinate conventions")))
        let task = try XCTUnwrap(model.teamTaskBoard?.tasks.first { $0.id == Fixtures.hex("c1") })
        let menu = sol.menu(for: task)
        XCTAssertEqual(menu.items.map(\.title), ["Assign to", "Status", "Pin (2 pinned)"])
        var status: String?
        pane.onTeamTaskStatus = { status = $1 }
        menu.items[1].submenu?.performActionForItem(at: 2)
        XCTAssertEqual(status, "blocked")
        model.setTeamTaskStatus(task, "blocked")
        let change = try XCTUnwrap(control(transport, "team_task_user"))
        XCTAssertEqual(change.chat, Fixtures.team)
        XCTAssertEqual(change.arguments?["status"]?.text, "blocked")
        XCTAssertEqual(change.arguments?["expectedOwner"]?.text, "m1")
        model.pinToTeamTask(task, sol.pins[0])
        XCTAssertEqual(control(transport, "team_task_user")?.arguments?["pin"], .object(["kind": .string("post"), "ref": .string("post1")]))
        // The board's lanes do not offer them: status is the chat's own control.
        XCTAssertFalse(TaskLane(.unassigned, team: try XCTUnwrap(model.board?.team(Fixtures.kamino)), models: []).annotates)
    }

    func testListsTheMacCutToFitSaySoQuietly() throws {
        let (model, _) = make("tasks-truncated")
        let view = boardView(model)
        XCTAssertEqual(view.notes, [TasksBoardView.truncatedNote])
        view.expand(Fixtures.kamino)
        XCTAssertEqual(view.notes, [TasksBoardView.truncatedNote])
        view.expand(Fixtures.water)
        XCTAssertTrue(view.notes.isEmpty, "only the Team that was cut")
        let (whole, _) = make("tasks")
        XCTAssertTrue(boardView(whole).notes.isEmpty)
    }

    // MARK: The Mac's smaller pieces (extension 10)

    private var rightClick: NSEvent {
        NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                           eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    func testATeamsMenuOpensItSendsWhatItHoldsAndTakesItOff() throws {
        let (model, transport) = make("tasks")
        let window = controller(model)
        defer { window.window?.close() }
        window.setTasksMode(true)
        let board = window.tasks.board
        let parity = try XCTUnwrap(board.cards.first { $0.team.chat == Fixtures.parity })
        let menu = try XCTUnwrap(parity.menu(for: rightClick))
        XCTAssertEqual(menu.items.map(\.title), ["Open the Team", "Open in Code", "Send the waiting task now", "", "Remove from Board"])
        menu.performActionForItem(at: 2)
        XCTAssertEqual(control(transport, "task_send_now")?.arguments?["team"]?.text, Fixtures.parity)
        menu.performActionForItem(at: 0)
        XCTAssertEqual(board.expanded, Fixtures.parity, "Open the Team opens it out on the board")
        // A Team holding nothing has no Send; opened out, the menu is the "…" button's.
        board.expand(nil)
        let kamino = try XCTUnwrap(board.cards.first { $0.team.chat == Fixtures.kamino })
        XCTAssertEqual(kamino.menu(for: rightClick)?.items.map(\.title), ["Open the Team", "Open in Code", "", "Remove from Board"])
        board.expand(Fixtures.kamino)
        let more = try XCTUnwrap(board.identity?.moreMenu)
        XCTAssertEqual(more.items.map(\.title), ["Open in Code", "", "Remove from Board"])
        more.performActionForItem(at: 2)
        XCTAssertEqual(control(transport, "board_remove")?.arguments?["team"]?.text, Fixtures.kamino)
    }

    func testTheRolesChipReadsEachMembersResponsibility() throws {
        let (model, _) = make("tasks")
        let board = try XCTUnwrap(model.board)
        XCTAssertEqual(BoardRoles.label(try XCTUnwrap(board.team(Fixtures.kamino)).members), "2 writers · 1 reviewer")
        XCTAssertEqual(BoardRoles.label(try XCTUnwrap(board.team(Fixtures.release)).members), "2 writers · 0 reviewers")
        XCTAssertEqual(BoardRoles.label(try XCTUnwrap(board.team(Fixtures.gateway)).members), "1 writer · 1 reviewer",
                       "verify is a review word")
        XCTAssertFalse(BoardRoles.shows(try XCTUnwrap(board.team(Fixtures.water)).members), "a Team of one has no roles to show")
        XCTAssertTrue(BoardRoles.shows(try XCTUnwrap(board.team(Fixtures.kamino)).members))
        // A Mac before extension 10 sends no responsibilities, so the chip waits.
        var older = try XCTUnwrap(board.team(Fixtures.kamino)).members
        older[0].responsibility = nil
        XCTAssertFalse(BoardRoles.shows(older))
    }

    func testTheKeyHeadsTheBoard() {
        let (model, _) = make("tasks")
        let view = boardView(model)
        XCTAssertTrue(view.showsKey)
        XCTAssertEqual(TasksKey.items.map(\.1), ["Done", "In progress", "Blocked or paused", "Waiting"])
        XCTAssertGreaterThanOrEqual(view.cards.map(\.frame.minY).min() ?? 0, 40, "the cards start under the key")
        view.expand(Fixtures.kamino)
        XCTAssertFalse(view.showsKey, "an opened Team has its own lanes")
    }

    func testClearEmptiesTheArchiveOnAMacThatTakesIt() throws {
        let (model, _) = make("tasks")
        let view = TasksBoardView()
        view.frame = NSRect(x: 0, y: 0, width: 860, height: 700)
        var cleared = 0
        view.onClearArchive = { cleared += 1 }
        view.update(BoardState(board: model.board, models: model.models, connected: true, available: true, edits: true))
        view.showArchive([], loading: true)
        XCTAssertNil(view.clearButton, "nothing to clear while it loads")
        view.showArchive(Fixtures.archiveRows())
        let clear = try XCTUnwrap(view.clearButton)
        XCTAssertEqual(clear.title, "Clear…")
        clear.performClick(nil)
        XCTAssertEqual(cleared, 1)
        view.update(BoardState(board: model.board, models: model.models, connected: true, available: true, edits: false))
        view.showArchive(Fixtures.archiveRows())
        XCTAssertNil(view.clearButton, "a Mac before extension 10 keeps its archive to itself")
        XCTAssertEqual(RemoteTasksCommand.archiveClear().action, "archive_clear")
        XCTAssertNil(RemoteTasksCommand.archiveClear().chat)
    }

    func testOneOfATeamsOwnFoldersCanBeTakenAway() throws {
        let (model, _) = make("tasks")
        let view = TasksBoardView()
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        let host = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
        host.isReleasedWhenClosed = false
        host.contentView = view
        defer { host.close() }
        var asked: (String, [String])?
        view.onTeamFolders = { team, folders in asked = (team.chat, folders) }
        view.update(BoardState(board: model.board, models: model.models, connected: true, available: true, edits: true))
        view.expand(Fixtures.kamino)
        let identity = try XCTUnwrap(view.identity)
        // The chips are drawn, so a draw tells the identity where they are.
        if let bitmap = identity.bitmapImageRepForCachingDisplay(in: identity.bounds) { identity.cacheDisplay(in: identity.bounds, to: bitmap) }
        XCTAssertEqual(identity.removableFolders, ["msh-tools"], "the primary folder stays")
        XCTAssertNil(identity.folderMenu("BF2-Rework"))
        let menu = try XCTUnwrap(identity.folderMenu("msh-tools"))
        XCTAssertEqual(menu.items.map(\.title), ["Remove from this Team"])
        menu.performActionForItem(at: 0)
        XCTAssertEqual(asked?.0, Fixtures.kamino)
        XCTAssertEqual(asked?.1, [], "what is left of the Team's own folders")
        XCTAssertEqual(identity.accessibilityCustomActions()?.map(\.name), ["Remove msh-tools from this Team"])
        let command = RemoteTasksCommand.teamFolders(team: Fixtures.kamino, folders: ["/Users/x/a"])
        XCTAssertEqual(command.action, "team_folders")
        XCTAssertEqual(command.arguments?["folders"]?.rows.map(\.text), ["/Users/x/a"])
        // A Mac before extension 10 cannot take folders away.
        view.update(BoardState(board: model.board, models: model.models, connected: true, available: true, edits: false))
        view.expand(Fixtures.kamino)
        XCTAssertEqual(view.identity?.removableFolders, [])
    }

    func testATaskDroppedOnAMemberCardInTheInspectorMovesToIt() throws {
        let (model, _) = make("tasks-team-pane")
        let pane = InspectorView()
        pane.frame = NSRect(x: 0, y: 0, width: 320, height: 2400)
        pane.show(.team)
        pane.update(model)
        pane.layoutSubtreeIfNeeded()
        var moved: (String, String)?
        pane.onMoveTeamTask = { moved = ($0.id, $1) }
        let cards = views(MemberCard.self, in: pane)
        XCTAssertEqual(cards.count, 3)
        let task = try XCTUnwrap(model.teamTaskBoard?.unassigned.first)
        let medium = cards[2]
        XCTAssertTrue(medium.drops.accept(TaskDrag(task, team: Fixtures.team)))
        XCTAssertEqual(moved?.0, task.id)
        XCTAssertEqual(moved?.1, "m3")
        // Its own task stays put, and another Team's never comes in.
        let held = try XCTUnwrap(model.teamTaskBoard?.tasks.first { $0.owner == "m3" })
        XCTAssertFalse(medium.drops.accept(TaskDrag(held, team: Fixtures.team)))
        XCTAssertFalse(medium.drops.accept(TaskDrag(task: task.id, team: Fixtures.parity, owner: "")))
    }
}
