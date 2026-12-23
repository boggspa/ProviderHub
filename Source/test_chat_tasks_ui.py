"""The Tasks part on the Mac: its views, its model and the hooks Code gives it.

Source-text tests pin the design rules (the approval switch is the window's
capsule, Team marks come from the shared roster stack, the New Team sheet is
the composer's roster picker, colours come from HubTheme.Semantic) and the
wire contract of PLAN section 15; a compiled case decodes a `tasks_board` as
the Host publishes it and checks the commands the model sends.
"""
from pathlib import Path
import platform
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


SOURCE = Path(__file__).parent


def read(name: str) -> str:
    return (SOURCE / name).read_text()


def between(text: str, start: str, end: str) -> str:
    return text.split(start, 1)[1].split(end, 1)[0]


class TasksViewDesignTests(unittest.TestCase):
    """The reviewed mock's design rules survive the wiring."""

    def setUp(self):
        self.board = read("ChatTasksBoard.swift")
        self.sheets = read("ChatTasksSheets.swift")
        self.model = read("ChatTasksModel.swift")

    def test_approval_switch_is_the_capsule_not_a_stock_control(self):
        switch = between(self.sheets, "struct ChatTasksApprovalSwitch: View {", "\n}\n")
        for stock in ("Picker", "pickerStyle", "NSSegmentedControl", "Toggle("):
            self.assertNotIn(stock, switch)
        for token in ("Capsule().fill(Semantic.raisedSurface)", "Capsule().strokeBorder(Semantic.hairline",
                      "Capsule().fill(Semantic.selection)", "ChatApprovalAccent.color(id)", ".buttonStyle(.plain)",
                      "accessibilityAddTraits(on ? .isSelected : [])"):
            self.assertIn(token, switch)

    def test_team_marks_come_from_the_shared_roster_stack(self):
        stack = between(self.board, "struct ChatTasksStack: View {", "\n}\n")
        self.assertIn("ChatSharedRosterStack(count: seats.count", stack)
        self.assertIn("ChatProviderIcon(presentation:", stack)
        # Cards, the opened-out Team and the task sheet all draw that one stack.
        self.assertIn("ChatTasksStack(team: team, routes: routes, size: 20)", self.board)
        self.assertIn("ChatTasksStack(team: team, routes: routes, size: 24)", self.board)
        self.assertIn("ChatTasksStack(team: team, routes: routes, size: 16)", self.sheets)

    def test_new_team_sheet_embeds_the_roster_picker_as_a_board_team(self):
        team = between(self.sheets, "struct ChatTasksNewTeam: View {", "\n/// Manual, Accept Edits or YOLO")
        self.assertIn("ChatSharedRosterPicker(choices: routes, roster: roster", team)
        self.assertIn('commitTitle: worktreeTask == nil ? "Create Team" : "Run in New Worktree"', team)
        self.assertIn("pending: pending, notice: notice", team)
        self.assertIn("ChatTasksApprovalSwitch(mode: $approval)", team)
        # The app's roster for a new Team is a board Team, so one seat stays one.
        part = between(self.board, "struct ChatTasksPart: View {", "\n}\n")
        self.assertIn("ChatRosterState(seats: [seat], board: true, resumeAvailable: true)", part)
        self.assertIn("], board: true)", between(read("ChatTasksFixtures.swift"), "static func roster()", "\n    }\n"))

    def test_yolo_is_acknowledged_once_per_folder_before_team_create(self):
        team = between(self.sheets, "struct ChatTasksNewTeam: View {", "\n/// Manual, Accept Edits or YOLO")
        commit = between(team, "private func commit(_ commit: ChatRosterCommit) {", "\n    }\n")
        self.assertIn('if approval == "yolo", worktreeTask != nil || !unacknowledged.isEmpty { confirming = (seats, run); return }', commit)
        self.assertLess(commit.index("confirming = (seats, run)"), commit.index("submit(seats, run)"))
        self.assertIn("folders.filter { !ChatYoloAcknowledgement.contains($0) }", team)
        self.assertIn("for folder in folders { ChatYoloAcknowledgement.record(folder) }", team)

    def test_colours_come_only_from_the_theme(self):
        # Fixtures draw a fake game frame and are exempt; the views and model are not.
        for name, text in (("ChatTasksBoard.swift", self.board), ("ChatTasksSheets.swift", self.sheets),
                           ("ChatTasksModel.swift", self.model)):
            for forbidden in (r"Color\(red:", r"Color\(white:", r"Color\.(red|green|blue|orange|yellow|purple|pink|gray|grey)\b",
                              r"NSColor\.system", r"\.foregroundStyle\(\.(red|green|blue|orange|yellow)\)", r'"#[0-9A-Fa-f]{6}"'):
                self.assertIsNone(re.search(forbidden, text), f"{name} draws a colour outside HubTheme.Semantic: {forbidden}")
        self.assertIn("private typealias Semantic = HubTheme.Semantic", self.board)
        self.assertIn("private typealias Semantic = HubTheme.Semantic", self.sheets)

    def test_cards_chips_and_buttons_are_labelled(self):
        for struct in ("private struct ChatTasksTeamCard: View {", "struct ChatTasksFolderChip: View {",
                       "struct ChatTasksApprovalLabel: View {", "private struct ChatTasksOpenInCode: View {",
                       "private struct ChatTasksTaskCard: View {", "private struct ChatTasksApprovalWell: View {"):
            self.assertIn(".accessibilityLabel(", between(self.board, struct, "\n}\n"), struct)
        self.assertIn('.accessibilityHint("Drop a to-do here to give it to this Team.")', self.board)

    def test_each_card_ends_with_a_progress_strip_and_a_consequence(self):
        """A card reports the shape of its work and what happens next, as a
        status page does: one strip in a fixed order, then one line that says
        whether the user has a part."""
        progress = between(self.board, "struct ChatTaskProgress: Equatable {", "\n}\n")
        # Done, in hand, held up, waiting: the order every card reads in.
        self.assertIn('[(done, ChatSharedPatchText.added), (active, Semantic.approvalManual),\n         (stuck, ChatSharedPatchText.removed), (waiting, Semantic.secondaryInk.opacity(0.28))]',
                      progress)
        self.assertNotIn(".sorted", progress, "the strip must not reorder its parts")
        for counted in ('case "completed": done += 1', 'case "in_progress": active += 1', 'case "blocked", "paused": stuck += 1'):
            self.assertIn(counted, progress)
        # Every Team state has a line of its own, and none falls through.
        consequence = between(self.board, "private struct ChatTasksConsequence {", "\n}\n")
        for state in ("case .needsApproval:", "case .failed:", "case .working:", "case .waiting:", "case .idle:"):
            self.assertIn(state, consequence)
        self.assertIn('"Nothing needed from you', consequence)
        # A card that waits on the user is marked before it is opened.
        self.assertIn("if team.needsUser {", between(self.board, "private struct ChatTasksTeamCard: View {", "\n}\n"))
        self.assertIn("state == .needsApproval || state == .failed", between(self.board, "var needsUser: Bool {", "\n    }"))
        # What the footer said before the strip, it still says.
        self.assertIn("Starts when a slot frees", consequence)
        self.assertIn("to send", consequence)
        self.assertIn("ChatRailTime.short(team.updated)", consequence)

    def test_key_roles_and_section_labels_follow_the_status_glyphs(self):
        # The key draws the glyphs the cards draw, in the words the strip uses.
        key = between(self.board, "private struct ChatTasksKey: View {", "\n}\n")
        for status in ('"completed"', '"in_progress"', '"blocked"', '"pending"'):
            self.assertIn(status, key)
        self.assertIn("ChatTasksTaskGlyph(status: item.id, accent: Semantic.approvalManual)", key)
        self.assertIn("ChatTasksKey()", self.board)
        # Roles are read from the responsibility line, and the chip shows only for Teams.
        roles = between(self.board, "enum ChatTasksRoles {", "\n}\n")
        self.assertIn("split(whereSeparator: { !$0.isLetter })", roles)
        self.assertIn("if team.seats.count > 1 { ChatTasksRolesChip(seats: team.seats) }", self.board)
        # Section labels share one caption style, so tracked capitals read the same everywhere.
        self.assertIn('Text("Unassigned · \\(unassigned.count)").chatTasksCaption()', self.board)
        self.assertIn("Text(title).chatTasksCaption()", self.board)
        self.assertIn(".tracking(0.7).textCase(.uppercase)", self.board)


class TasksWiringTests(unittest.TestCase):
    """Every control sends the Host's command (PLAN 15.3) through the model."""

    def setUp(self):
        self.board = read("ChatTasksBoard.swift")
        self.sheets = read("ChatTasksSheets.swift")
        self.model = read("ChatTasksModel.swift")

    def test_model_sends_every_board_command(self):
        for command in ("task_create", "task_update", "task_give", "task_take_back", "task_delete", "task_send_now",
                        "team_folders", "board_remove", "board_limit", "tasks_archive", "archive_clear"):
            self.assertIn(f'"command": "{command}"', self.model, command)
        for command in ("team_create", "task_run_worktree"):
            self.assertIn(f'command["command"] = "{command}"', self.model, command)
        # Every board write carries a request, so a refusal lands where it was sent from.
        dispatch = between(self.model, "@discardableResult private func dispatch(", "\n    }\n")
        self.assertIn('command["request"] = request', dispatch)
        settle = between(self.model, "private func settle(request: String?, refusal: String, created: String?) {", "\n    }\n")
        self.assertIn("case .sheet, .worktree: sheetPending = false; sheetNotice = refusal", settle)
        self.assertIn("case .board: notice = refusal", settle)

    def test_approvals_answer_any_chat_with_code_s_command(self):
        answer = between(self.model, "func answer(_ approval: ChatApproval, team: String, allow: Bool) {", "\n    }\n")
        self.assertIn('write(["command": "approve", "chat": team, "id": approval.id, "allow": allow])', answer)
        self.assertIn("answer: { allow in model?.answer(approval, team: team.id, allow: allow) }", self.board)
        well = between(self.board, "private struct ChatTasksApprovalWell: View {", "\n}\n")
        self.assertIn('Button("Deny") { answer(false) }', well)
        self.assertIn('Button("Allow once") { answer(true) }', well)

    def test_drags_give_inbox_tasks_and_assign_between_lanes(self):
        drag = between(self.board, "enum ChatTasksDrag {", "\n}\n")
        self.assertIn("registerDataRepresentation(for: .chatTeamTask, visibility: .ownProcess)", drag)
        card = between(self.board, "private struct ChatTasksTeamCard: View {", "\n}\n")
        self.assertIn("if source.isEmpty { model?.give(task, to: team.id) }", card)
        lanes = between(self.board, "private struct ChatTasksTeamBoard: View {", "\n/// A Team's menu")
        self.assertIn("guard source == team.id, let task = tasks.first(where: { $0.id == id }) else { return }", lanes)
        self.assertIn("model?.assign(task, to: lane.id)", lanes)
        assign = between(self.model, "func assign(_ task: ChatTaskItem, to owner: String) {", "\n    }\n")
        self.assertIn('"command": "team_task_user", "chat": team, "id": team, "task": task.id, "owner": owner, "expectedOwner": task.owner', assign)

    def test_held_tasks_have_send_now_take_back_and_delete(self):
        lanes = between(self.board, "private struct ChatTasksTeamBoard: View {", "\n/// A Team's menu")
        menu = between(lanes, ".contextMenu {", "\n            }\n    }")
        for item in ('Button("Send now") { model?.sendNow(team: team.id) }', 'Button("Take back to To do") { model?.takeBack(task) }',
                     'Button("Delete") { model?.delete(task) }'):
            self.assertIn(item, menu)
        self.assertIn("if task.isHeld {", menu)

    def test_limit_menu_offers_no_limit_and_one_to_the_ceiling(self):
        header = between(self.board, "private struct ChatTasksHeader: View {", "\n// MARK: - Tasks")
        self.assertIn("Button { setLimit(nil) }", header)
        self.assertIn("ForEach(Array(1...max(1, snapshot.hostCeiling)), id: \\.self)", header)
        self.assertIn("Button { setLimit(count) }", header)
        self.assertIn('guard let limit = snapshot.limit else { return "\\(running) running" }', header)
        limit = between(self.model, "func setLimit(_ limit: Int?) {", "\n    }\n")
        self.assertIn('"command": "board_limit", "limit": limit.map { $0 as Any } ?? NSNull()', limit)

    def test_the_project_shown_and_the_folds_are_the_viewer_s_own(self):
        self.assertIn('@AppStorage("tasksWorkspaceFilter") private var chosenProject = ""', self.board)
        self.assertIn('@AppStorage("tasksFoldedProjects") private var folded = ""', self.board)
        for key in ("tasksWorkspaceFilter", "tasksFoldedProjects"):
            self.assertNotIn(key, self.model)

    def test_the_board_is_grouped_by_code_s_own_projects(self):
        part = between(self.board, "struct ChatTasksPart: View {", "\n}\n")
        # The same groups, names and order as Code's sidebar, and the same word on what a chat waits for.
        self.assertIn("ChatWorkspaceGroup.rail(chats: [], folders: chat.recentFolders, projects: chat.workspaceProjects,", part)
        self.assertIn("standing: chat.standing)", part)
        window = between(self.board, "struct ChatTasksWindow: View {", "\n/// What the board says")
        self.assertIn("ChatTasksProject.group(snapshot, places: places, standing: standing)", window)
        # Shown alone, a project never hides what waits on the user in another.
        self.assertIn("ChatTasksCallStrip.Call.urgentFirst(projects.filter { $0.id != scope?.id }.flatMap { project in", window)

    def test_the_app_declares_every_type_it_drags(self):
        """SwiftUI refuses a drop of a type no installed app declares, so every
        task drag did nothing until the bundle declared this one."""
        text = between(read("build.sh"), "Contents/Info.plist\" <<'PLIST'\n", "\nPLIST\n")
        declared = {row["UTTypeIdentifier"] for row in plistlib.loads(text.encode())["UTExportedTypeDeclarations"]}
        used = set()
        for path in SOURCE.glob("*.swift"):
            used |= set(re.findall(r'UTType\(exportedAs: "([^"]+)"', path.read_text()))
        self.assertIn("com.mistralbridge.providerhub.team-task", used)
        self.assertEqual(declared, used)

    def test_a_to_do_moves_to_another_project_by_drag_or_menu(self):
        projects = read("ChatTasksProjects.swift")
        rail = between(projects, "struct ChatTasksRail: View {", "\n}\n")
        self.assertEqual(rail.count(".modifier(target("), 2, "projects with work, and those without")
        self.assertIn("showsOthers = true", rail)
        drop = between(projects, "struct ChatTasksProjectDrop: ViewModifier {", "\n}\n")
        self.assertIn("if team.isEmpty { drop(task, place) }", drop)
        window = between(self.board, "struct ChatTasksWindow: View {", "\n/// What the board says")
        # A Team's own task can be dragged only while the Team is open; it stays with the Team.
        self.assertIn("drop: focus == .board ? { id, place in move(id, to: place) } : nil)", window)
        self.assertIn("places.place(folder: task.workspace, project: task.project, host: task.place) != place.id else { return }", window)
        self.assertIn("ChatTasksProjectDrop(place: project.place, over: $dropTarget, drop: move, inset: 8)", self.board)
        self.assertIn('Menu("Move to") {', self.board)

    def test_a_to_do_can_be_dragged_given_run_in_a_worktree_or_deleted(self):
        row = between(self.board, "private func todo(_ task: ChatTaskItem", "// MARK: Idle and finished")
        for action in ("ChatTasksDrag.provider(team: nil, task: task.id)", "model?.give(task.id, to: team.id)",
                       "runInWorktree(task)", "model?.delete(task)"):
            self.assertIn(action, row)
        # A folded Team still takes a task.
        quiet = between(self.board, "private struct ChatTasksQuietRow: View {", "\n}\n")
        self.assertIn("if source.isEmpty { model?.give(task, to: team.id) }", quiet)

    def test_queued_cards_say_why(self):
        card = between(self.board, "private struct ChatTasksTeamCard: View {", "\n}\n")
        self.assertIn("if team.state == .waiting, !team.waitReason.isEmpty {", card)
        self.assertIn("Text(team.waitReason)", card)

    def test_new_task_and_new_team_keys_belong_to_the_tasks_part(self):
        window = between(self.board, "struct ChatTasksWindow: View {", "\n/// What the board says")
        self.assertIn('Button("New task") { newTask(in: scope) }.keyboardShortcut("n", modifiers: .command)', window)
        self.assertIn('Button("New Team") { newTeam(in: scope) }.keyboardShortcut("n", modifiers: [.command, .shift])', window)
        # Code's own ⌘N is untouched.
        self.assertIn('KeyboardShortcut("n", modifiers: .command)', read("ChatWindow.swift"))

    def test_references_come_from_panels_drops_pastes_and_links(self):
        editor = between(self.sheets, "struct ChatTaskEditor: View {", "\n/// A new Team:")
        self.assertIn("NSOpenPanel()", editor)
        self.assertIn(".onDrop(of: [.fileURL, .url, .image]", editor)
        self.assertIn(".onPasteCommand(", editor)
        self.assertIn("ChatTasksModel.reference(link: text)", editor)
        wire = between(self.model, "static func wire(_ references: [ChatTaskReference]) throws -> [[String: Any]] {", "\n    }\n")
        self.assertIn('guard reference.local else { return ["id": reference.id] }', wire)
        self.assertIn('["url": reference.location, "name": reference.name]', wire)
        self.assertIn('item["extractedText"] = text', wire)


class CodeHookTests(unittest.TestCase):
    """Code takes part only where the plan says; chats off the board are as before."""

    def setUp(self):
        self.chat = read("ChatModel.swift")

    def test_ready_subscribes_to_the_board_and_forwards_its_events(self):
        ready = between(self.chat, 'case "ready":', 'case "plugins":')
        self.assertIn('write(["command": "tasks_subscribe"])', ready)
        forward = between(self.chat, 'case "tasks_board", "tasks_archive":', "case ")
        self.assertIn("onTasksEvent?(event)", forward)
        self.assertIn('if event["event"] as? String == "tasks_board" { consumeTasksBoard(event) }', forward)
        tasks = read("ChatTasksModel.swift")
        self.assertIn("chat.onTasksEvent = { [weak self] in self?.consume($0) }", tasks)
        self.assertIn("write = { [weak chat] in chat?.tasksCommand($0) ?? false }", tasks)

    def test_board_limit_is_never_sent_from_code(self):
        for name in ("ChatModel.swift", "ChatWorkspaces.swift", "ChatRoster.swift", "ChatWindow.swift", "ChatTeam.swift",
                     "ChatInspectorModel.swift", "ChatTranscriptRows.swift", "MistralBridge.swift"):
            self.assertNotIn("board_limit", read(name), name)

    def test_rail_menu_puts_a_chat_on_the_board_and_takes_it_off(self):
        menu = between(read("ChatWorkspaces.swift"), "private struct ChatRailRow: View {", "private func content(")
        self.assertIn('Button("Remove from Tasks board") { model.setOnBoard(chat.id, false) }', menu)
        self.assertIn('Button("Show on Tasks board") { model.setOnBoard(chat.id, true) }', menu)
        board = between(self.chat, "func setOnBoard(_ chat: String, _ on: Bool) {", "\n    }\n")
        self.assertIn('"command": on ? "board_add" : "board_remove", "chat": chat, "request": request', board)

    def test_roster_is_a_board_roster_only_for_board_chats(self):
        roster = between(read("ChatRoster.swift"), "var roster: ChatRosterState {", "\n    }\n")
        self.assertIn("board: isOnBoard(stateChatID))", roster)
        self.assertIn("func isOnBoard(_ chat: String?) -> Bool { chat.map { rootModel.boardChats.contains($0) } ?? false }", self.chat)

    def test_user_rows_from_the_board_say_so(self):
        self.assertIn("var tasks: [String]?", between(self.chat, "struct ChatEntry: Decodable, Identifiable {", "\n}\n"))
        user = read("ChatTranscriptRows.swift")
        block = between(user, "if entry.fromTasks {", "\n                }\n")
        self.assertIn('Text("From Tasks")', block)

    def test_team_task_rows_carry_the_board_s_fields_and_the_popover_shows_them(self):
        task = between(read("ChatInspectorModel.swift"), "struct ChatTeamTask: Decodable, Identifiable, Equatable {", "\n}\n")
        for field in ("var detail: String?", "var references: [Reference]?", "var source: String?", "var delivery: Delivery?",
                      "var created: String?"):
            self.assertIn(field, task)
        popover = between(read("ChatTeam.swift"), "private struct ChatTeamTaskDetail: View {", "private var meta: String {")
        self.assertIn("if let detail = task.detail, !detail.isEmpty {", popover)
        self.assertIn("ForEach(task.referenceList) { reference in referenceRow(reference) }", popover)


CASES = r'''
import AppKit
import SwiftUI

@main struct Cases {
    @MainActor static func main() {
        func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }
        var sent: [[String: Any]] = []
        let model = ChatTasksModel(send: { sent.append($0); return true })
        // A board as chat_tasks.Board.snapshot publishes it.
        let board: [String: Any] = [
            "event": "tasks_board", "version": 1, "limit": NSNull(), "ceiling": 16, "running": 1, "archived": 3,
            "activity": [["chat": "unlisted", "place": "/work", "title": "Meter", "active": false, "updated": "2026-12-01T10:00:00Z",
                          "folders": ["/work"], "lanes": [["owner": "vex", "name": "Vex", "kind": "tasks", "title": "Read meter",
                          "status": "completed", "done": 1, "total": 1]]], ["chat": 42]],
            "inbox": [["id": "a" + String(repeating: "0", count: 31), "title": "Fix the seam", "detail": "Match the original.", "place": "/work",
                       "workspace": "/Users/x/Developer/BF2", "created": "2026-12-01T10:00:00.123456+00:00",
                       "updated": "2026-12-01T10:00:00.123456+00:00",
                       "references": [["id": "r1", "kind": "image", "name": "a.png", "path": "/Users/x/a.png", "size": 10],
                                      ["id": "r2", "kind": "link", "name": "github.com", "url": "https://github.com/x"]]]],
            "teams": [
                ["chat": "c1", "place": "/work", "title": "Kamino", "updated": "2026-12-01T11:00:00+00:00", "workspace": "/Users/x/Developer/BF2",
                 "folders": ["/Users/x/Developer/BF2", "/Users/x/Developer/msh"], "approvalMode": "accept_edits", "mode": "task",
                 "enabled": true, "state": "needsApproval", "waitReason": "", "failure": "", "busy": true, "active": true,
                 "members": [["id": "m1", "name": "Sol", "choice": "sol", "route": "codex/sol", "effort": "high", "status": "working",
                              "nextStep": "Reading", "failure": "", "responsibility": "", "usage": NSNull(), "context": 950000]],
                 "approval": ["id": "ap1", "summary": "Run in /Users/x/Developer/BF2:\nswift build", "detail": "", "member": "Sol"],
                 "held": 1, "counts": ["pending": 1],
                 "tasks": [["id": "t1", "title": "Held one", "detail": "", "references": [], "owner": "", "ownerName": "",
                            "status": "pending", "source": "user", "delivery": ["state": "held"],
                            "created": "2026-12-01T11:00:00+00:00", "updated": "2026-12-01T11:00:01+00:00"]]],
                ["chat": "c2", "title": "Queued", "state": "queued", "waitReason": "The board starts up to 1 Team at once.",
                 "taskWorktree": ["repository": "/work", "branch": "ph/task-one", "baseBranch": "release", "baseCommit": "23"],
                 "members": [], "tasks": []],
                ["chat": 7]]]
        model.consume(board)
        let snapshot = model.snapshot
        check(snapshot.activity.map(\.id) == ["unlisted"] && snapshot.activity[0].lanes[0].name == "Vex", "activity decoding")
        check(snapshot.activity[0].lanes[0].progress == "1 of 1 task done", "assignment progress")
        var opened: String?
        model.openInCode = { opened = $0 }
        model.open(snapshot.activity[0].id)
        check(opened == "unlisted", "activity must open the source chat")
        check(model.loaded && snapshot.loaded, "the board did not load")
        check(snapshot.teams.map(\.id) == ["c1", "c2"], "teams decoded wrong or a damaged one hid the rest")
        check(snapshot.inbox.count == 1 && snapshot.inbox[0].references.map(\.kind) == [.image, .link], "Inbox references wrong")
        check(snapshot.inbox[0].references[1].location == "https://github.com/x", "a link's address was lost")
        check(snapshot.inbox[0].stamp == "2026-12-01T10:00:00.123456+00:00", "expectedUpdated must be the Host's exact text")
        check(ChatTasksModel.date(snapshot.inbox[0].stamp) != nil, "ISO stamps with fractions did not parse")
        let kamino = snapshot.teams[0]
        check(kamino.state == .needsApproval && kamino.approval?.chat == "c1" && kamino.approvalSeat == "m1", "approval decoded wrong")
        check(kamino.workspaces == ["/Users/x/Developer/BF2", "/Users/x/Developer/msh"] && kamino.held == 1, "folders or held wrong")
        check(snapshot.tasks(of: "c1").first?.isHeld == true, "a held row did not read as held")
        check(snapshot.teams[1].state == .waiting && snapshot.teams[1].waitReason.hasPrefix("The board starts"), "queued reason lost")
        check(snapshot.teams[1].taskWorktree?.baseBranch == "release", "worktree context was lost")
        check(snapshot.limit == nil && snapshot.running == 1 && snapshot.archived == 3, "limit, running or archived wrong")

        // A new Inbox task from the sheet; the refusal stays in the sheet.
        var draft = ChatTaskItem(id: "new-1", title: "  Write it  ", detail: "d")
        draft.references = [ChatTasksModel.reference(link: "https://example.com/a")!]
        model.save(draft, original: nil)
        check(sent.last?["command"] as? String == "task_create" && sent.last?["title"] as? String == "Write it", "task_create not sent")
        check((sent.last?["references"] as? [[String: Any]])?.first?["url"] as? String == "https://example.com/a", "a new link not sent")
        let request = sent.last?["request"] as! String
        check(model.sheetPending, "the sheet did not wait for the Host")
        var refusal = board; refusal["request"] = request; refusal["notice"] = "The Inbox holds at most 200 tasks."
        model.consume(refusal)
        check(!model.sheetPending && model.sheetNotice == "The Inbox holds at most 200 tasks." && model.sheetDone == 0,
              "a refusal did not land in the sheet")

        // Editing an Inbox task and giving it to a Team: the edit, then the give.
        var edited = snapshot.inbox[0]; edited.title = "Fix the horizon seam"; edited.team = "c1"
        model.save(edited, original: snapshot.inbox[0])
        check(sent.last?["command"] as? String == "task_update" && sent.last?["expectedUpdated"] as? String == snapshot.inbox[0].stamp,
              "the edit did not carry expectedUpdated")
        check((sent.last?["references"] as? [[String: Any]])?.map { $0.keys.sorted() } == [["id"], ["id"]], "kept references must go as ids")
        var accepted = board; accepted["request"] = sent.last?["request"]
        model.consume(accepted)
        check(sent.last?["command"] as? String == "task_give" && sent.last?["team"] as? String == "c1", "the give did not follow the edit")
        accepted["request"] = sent.last?["request"]
        model.consume(accepted)
        check(model.sheetDone == 1 && !model.sheetPending, "the sheet did not close on success")

        // A to-do moved to another project: a named one, a folder, or neither.
        model.move(snapshot.inbox[0], folder: "/suite", project: "providerhub:project:p")
        check(sent.last?["command"] as? String == "task_update" && sent.last?["workspace"] as? String == "/suite"
              && sent.last?["project"] as? String == "providerhub:project:p" && sent.last?["title"] == nil
              && sent.last?["expectedUpdated"] as? String == snapshot.inbox[0].stamp, "a move to a named project")
        model.move(snapshot.inbox[0], folder: nil, project: nil)
        check(sent.last?["workspace"] is NSNull && sent.last?["project"] is NSNull, "a move to No Folder clears both")
        check(!model.sheetPending, "a move is the board's command, not a sheet's")

        // The board's own commands.
        model.answer(kamino.approval!, team: "c1", allow: true)
        check(sent.last?["command"] as? String == "approve" && sent.last?["chat"] as? String == "c1" && sent.last?["id"] as? String == "ap1"
              && sent.last?["allow"] as? Bool == true, "an approval was not answered for its own chat")
        check(model.snapshot.teams[0].approval == nil, "an answered approval still offered its buttons")
        model.assign(snapshot.tasks(of: "c1")[0], to: "m1")
        check(sent.last?["command"] as? String == "team_task_user" && sent.last?["expectedOwner"] as? String == "", "a drag did not assign")
        model.setLimit(nil)
        check(sent.last?["command"] as? String == "board_limit" && sent.last?["limit"] is NSNull, "No limit must send null")
        model.setLimit(3)
        check(sent.last?["limit"] as? Int == 3, "a limit was not sent")
        model.createTeam(name: "Sky", folders: ["/Users/x/Developer/BF2"], approvalMode: "manual",
                         seats: [ChatRosterSeat(name: "Sol", choice: "sol", effort: "high")], run: ChatRosterRun())
        let members = sent.last?["members"] as? [[String: Any]]
        check(sent.last?["command"] as? String == "team_create" && members?.first?.keys.sorted() == ["choice", "effort", "name", "rank", "responsibility", "speed"],
              "team_create members must be configure_team's")
        model.closeSheet()
        let inbox = snapshot.inbox[0]
        model.runInWorktree(inbox, workspace: "/Users/x/Developer/BF2", baseBranch: "release", approvalMode: "manual",
                            seats: [ChatRosterSeat(name: "Sol", choice: "sol")], run: ChatRosterRun())
        check(sent.last?["command"] as? String == "task_run_worktree" && sent.last?["task"] as? String == inbox.id
              && sent.last?["expectedUpdated"] as? String == inbox.stamp && sent.last?["baseBranch"] as? String == "release",
              "worktree launch did not send the selected base and task revision")
        accepted["request"] = sent.last?["request"]
        accepted["created"] = "worktree-chat"
        model.consume(accepted)
        check(model.requestedChat == "worktree-chat" && !model.sheetPending, "worktree launch did not focus its Team")
        model.consume(["event": "tasks_archive", "rows": [["id": "x", "chat": "c1", "team": "Kamino", "title": "Done",
                                                         "place": "/work", "completedAt": "2026-12-01T12:00:00+00:00"]]])
        check(model.archive.count == 1 && model.archive[0].completedAt != nil, "archive rows did not decode")
        check(model.archive[0].place == "/work" && snapshot.teams[0].place == "/work" && snapshot.inbox[0].place == "/work"
              && snapshot.activity[0].place == "/work", "the Host's place was lost")
        print("TASKS_MODEL_OK")
    }
}
'''

STUBS = r'''
import AppKit
import SwiftUI

struct ChatApproval: Decodable, Identifiable {
    var id: String; var summary: String; var workspace: String; var detail: String?; var chat: String?
}
struct ChatTeamExecution {
    var mode = "task"; var contextTokens = 200_000; var processes = 16; var minutes: Int?; var tokens: Int?; var structure: String?
    var resumeAtReset: Bool?
    var wire: [String: Any] { ["mode": mode] }
}
@MainActor final class ChatModel {
    var onTasksEvent: (([String: Any]) -> Void)?
    func tasksCommand(_ command: [String: Any]) -> Bool { true }
    func refresh() {}
}
@MainActor final class ChatInvalidationGate {
    static let shared = ChatInvalidationGate()
    enum Kind { case stream, background, state }
    func run(_ kind: Kind, _ work: @escaping () -> Void) { work() }
}
'''


GROUPING = r'''
import SwiftUI

enum ChatStanding: Equatable { case asks(String), working(String), failed(String), idle }

@main struct Cases {
    static func thread(_ id: String, _ folder: String, _ lanes: [(String, Int, Int)] = [("completed", 1, 1)], active: Bool = false) -> ChatTaskThread {
        let value: [String: Any] = ["chat": id, "title": id, "updated": "", "active": active, "folders": folder.isEmpty ? [] : [folder],
            "lanes": lanes.enumerated().map { ["owner": "\($0.offset)", "name": "A", "kind": "tasks", "title": "Item", "status": $0.element.0,
                                               "done": $0.element.1, "total": $0.element.2] }]
        return try! JSONDecoder().decode(ChatTaskThread.self, from: JSONSerialization.data(withJSONObject: value))
    }
    static func main() {
        func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }
        typealias Place = ChatTasksPlaces.Place
        let places = ChatTasksPlaces(
            order: [Place(id: "providerhub:project:p", name: "Suite", folders: ["/suite", "/shared"], named: true),
                    Place(id: "/work", name: "work", folders: ["/work", "/attached"]), Place(id: "/empty", name: "empty", folders: ["/empty"])],
            chats: ["named": "providerhub:project:p", "scratch": ChatTasksPlaces.noFolder, "tree": "/trees/abc"],
            resolve: { $0 == "/link" ? "/work" : $0 })
        func team(_ id: String, _ folder: String, _ state: ChatTasksTeam.State, tree: String? = nil) -> ChatTasksTeam {
            ChatTasksTeam(id: id, name: id, seats: [], workspaces: [folder, "/shared"], approvalMode: "manual", state: state,
                          taskWorktree: tree.map { .init(repository: $0, branch: "ph/task", baseBranch: "", baseCommit: "1") })
        }
        var board = ChatTasksSnapshot(teams: [team("tree", "/trees/abc", .idle, tree: "/work"), team("asks", "/link", .needsApproval),
                                              team("over", "/work", .idle)],
            tasks: [ChatTaskItem(id: "d", title: "d", team: "over", status: "completed"), ChatTaskItem(id: "i1", title: "i", workspace: "/work"),
                    ChatTaskItem(id: "i2", title: "i"), ChatTaskItem(id: "i3", title: "i", workspace: "/suite"),
                    ChatTaskItem(id: "i4", title: "i", workspace: "/work", project: "providerhub:project:p"),
                    ChatTaskItem(id: "i5", title: "i", workspace: "/empty", project: "providerhub:project:deleted")], limit: nil)
        board.activity = [thread("scratch", "/hidden/scratch"), thread("named", "/work"), thread("stray", "/elsewhere"), thread("asks", "/work"),
                          thread("run", "/work", [("in_progress", 0, 2)], active: true), thread("held", "/work", [("completed", 1, 1), ("blocked", 1, 3)]),
                          thread("rest", "/work", [("pending", 0, 2)])]
        let projects = ChatTasksProject.group(board, places: places) { $0 == "rest" ? .asks("Has a question") : .idle }
        check(projects.map(\.id) == ["providerhub:project:p", "/work", "/empty", "/elsewhere", ChatTasksPlaces.noFolder],
              "Code's order, then what it does not list, then no folder: \(projects.map(\.id))")
        let all = projects.flatMap(\.cards).map(\.chat) + projects.flatMap(\.inbox).map(\.id)
        check(all.count == Set(all).count && all.count == 14, "everything on the board is in exactly one project: \(all)")
        let work = projects[1]
        // A worktree is its repository's; a link is what it points to; a pinned Team that is idle keeps its card.
        check(work.live.map(\.chat) == ["asks", "rest", "held", "run", "tree"], "cards out of order: \(work.live.map(\.chat))")
        check(work.quiet.map(\.chat) == ["over"] && work.inbox.map(\.id) == ["i1"], "a finished Team folds and a to-do stays with its folder")
        check(work.calls.map(\.reason) == ["Has a question", "Has a question", "Blocked: Item"], "reasons: \(work.calls.map(\.reason))")
        check(work.summary == "3 need you · 1 working · 1 ready · 1 to do", work.summary)
        check(projects[0].cards.map(\.chat) == ["named"] && projects[0].inbox.map(\.id) == ["i3", "i4"], "a named project keeps its chats, its folder's to-dos and those put in it")
        check(projects[2].inbox.map(\.id) == ["i5"], "a to-do whose project is gone goes by its folder")
        var told = board
        told.teams[2].place = "/empty"; told.tasks[1].place = "providerhub:project:p"; told.activity[4].place = "/link"
        let hosted = ChatTasksProject.group(told, places: places)
        check(hosted.first { $0.id == "/empty" }?.cards.map(\.chat) == ["over"], "a Team goes where the Host says")
        check(hosted[0].inbox.map(\.id) == ["i1", "i3", "i4"], "a to-do goes where the Host says: \(hosted[0].inbox.map(\.id))")
        check(hosted.first { $0.id == "/work" }?.cards.contains { $0.chat == "run" } == true, "the Host's path is compared as Code's are")
        check(places.inOrder([ChatTasksPlaces.noFolder, "/x"]).map(\.id).suffix(2) == ["/x", ChatTasksPlaces.noFolder], "No Folder is last")
        check(projects[0].place.teamFolders == ["/suite", "/shared"] && work.place.teamFolders == ["/work"], "a new Team's folders")
        check(projects[4].place.name == "No Folder" && projects[4].quietSummary == "1 finished", "no folder: \(projects[4].quietSummary)")
        print("TASKS_GROUPING_OK")
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "the grouping test compiles Swift")
class TasksGroupingCompiledTests(unittest.TestCase):
    def test_everything_lands_in_one_project(self):
        board = read("ChatTasksBoard.swift")
        values = board[board.index("// MARK: - What the board draws"):board.index("/// The words, glyphs and tones")]
        grouping = between(read("ChatTasksProjects.swift"), "// MARK: - Projects", "// MARK: - Views")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Values.swift").write_text("import AppKit\nimport SwiftUI\n" + values)
            (root / "Projects.swift").write_text("import SwiftUI\n" + grouping)
            (root / "Stubs.swift").write_text("import Foundation\nstruct ChatApproval { var id: String }\n")
            (root / "Cases.swift").write_text(GROUPING)
            binary = root / "tasks-grouping-tests"
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0", "-module-cache-path", str(root / "cache"),
                *(str(root / name) for name in ("Values.swift", "Projects.swift", "Stubs.swift", "Cases.swift")), "-o", str(binary)],
                capture_output=True, text=True, timeout=300)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("TASKS_GROUPING_OK", ran.stdout)


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "the model test compiles Swift")
class TasksModelCompiledTests(unittest.TestCase):
    def test_board_decodes_and_commands_go_out(self):
        board = read("ChatTasksBoard.swift")
        # The board's value types, without its views.
        values = board[board.index("// MARK: - What the board draws"):board.index("/// The words, glyphs and tones")]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Values.swift").write_text("import AppKit\nimport SwiftUI\n" + values)
            (root / "Stubs.swift").write_text(STUBS)
            (root / "Cases.swift").write_text(CASES)
            binary = root / "tasks-model-tests"
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0", "-module-cache-path", str(root / "cache"),
                str(root / "Values.swift"), str(root / "Stubs.swift"), str(SOURCE / "ChatTasksModel.swift"),
                str(SOURCE / "ChatPickerRules.swift"), str(root / "Cases.swift"),
                "-framework", "AppKit", "-framework", "SwiftUI", "-framework", "PDFKit", "-o", str(binary)],
                capture_output=True, text=True, timeout=300)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("TASKS_MODEL_OK", ran.stdout)


if __name__ == "__main__":
    unittest.main()
