"""Lanes: one lane per agent, read from the records Code and Tasks already draw.

The lane model is compiled against the app's own types and driven with Host
events, so these cases hold what a lane says about an agent, what is put in
front of the user, where each lane stands, and what the composer sends. One
run comes from the real Host, so its events and Lanes cannot drift apart."""
import copy
import json
from pathlib import Path
import platform
import subprocess
import tempfile
import time
import unittest

import chat_agents
from chat_runtime import ChatStore
from chat_sessions import ChatHost
from test_chat_agents import call
from test_chat_runtime import FakeTransport, response


SOURCE = Path(__file__).parent


def read(name: str) -> str:
    return (SOURCE / name).read_text()


def between(text: str, start: str, end: str) -> str:
    return text.split(start, 1)[1].split(end, 1)[0]


VIEWS = ("ChatLanesView.swift", "ChatLanesNeeds.swift", "ChatLanesPart.swift")


class LanesSourceTests(unittest.TestCase):
    """What the compiled cases cannot see: which files ship, and what the part draws."""

    def test_every_lanes_file_is_built(self):
        sources = read("build.sh")
        for name in ("ChatLaneRules.swift", "ChatLanes.swift", *VIEWS):
            self.assertIn(name, sources)

    def test_lanes_has_no_transcript_of_its_own(self):
        part = read("ChatLanesPart.swift")
        self.assertNotIn("ChatTranscript", part)
        self.assertNotIn("ChatDetail(", part)
        # Its composer is Code's, with the draft and controls that come with it.
        self.assertIn("ChatLanesComposer(model: model", part)
        self.assertIn("ChatComposer(model: model", between(read("ChatWindow.swift"), "struct ChatLanesComposer: View {", "\n}\n"))

    def test_the_host_words_a_members_approval_as_the_cards_expect(self):
        # ChatApproval.command drops this before it looks for "Run in <folder>:".
        self.assertIn('parent.approved("Team · " + child.team_member["name"] + ": " + summary', read("chat_team.py"))
        self.assertIn('"Team · " + memberName + ": "', read("ChatTasksBoard.swift"))

    def test_a_lane_wears_its_providers_own_mark(self):
        for name in VIEWS:
            text = read(name)
            self.assertNotIn('Image("', text)
            self.assertNotIn("NSImage(named", text)
        self.assertIn("ChatProviderIcon(presentation: route?.presentation", read("ChatLanesView.swift"))

    def test_the_lists_scroller_takes_no_room(self):
        # A legacy scroller would push the lanes out from under the composer.
        self.assertIn(".scrollIndicators(.never)", between(read("ChatLanesView.swift"), "struct ChatLanesList: View {", "\n}\n"))

    def test_a_card_keeps_its_state_and_its_parts_in_a_short_pane(self):
        # Two copies, one that fits and one that scrolls, each kept its own
        # "Show details": in a small window the first click opened nothing.
        # Only the lines over the card, which hold nothing, come in sizes.
        needs = read("ChatLanesNeeds.swift")
        stack = between(needs, "struct ChatLanesNeeds: View {", "\n}\n")
        self.assertEqual(stack.count("card(open)"), 1)
        self.assertNotIn("card(", between(stack, "ViewThatFits(in: .vertical) {", "\n                }\n"))
        # What gives way is the words between a card's name and its answers, so
        # Allow is never on screen without the command it allows.
        self.assertNotIn("ScrollView", stack)
        self.assertIn("ChatCappedHeight(ceiling: ceiling, yields: true)", between(needs, "private struct ChatLaneWords<Content: View>: View {", "\n}\n"))
        self.assertIn("ChatLaneWords(ceiling: textStyle.scaled(ceiling), content: content)", between(needs, "private struct ChatLaneApproval: View {", "\n}"))

    def test_lanes_draws_the_windows_panes(self):
        # One arrangement for Code and Lanes, kept by the app and drawn by one view.
        part = between(read("ChatLanesPart.swift"), "struct ChatLanesPart: View {", "\n}\n")
        self.assertIn("ChatWorkspaceContent(model: model, workspace: workspace, browser: browser,", part)
        self.assertIn("ChatWorkspaceContent(model: model, workspace: workspace, browser: browser,", read("ChatWindow.swift"))
        self.assertIn(".environment(\\.chatPaneOpener, workspace.paneOpener(model: model))", part)
        # A chat's open card and folded lanes are its own, in whichever pane.
        self.assertIn("ChatLanesPane(model: pane, memory: memories[pane.stateChatID]", part)
        # Its keys act for the pane with the focus, and no other.
        for name, key in (("ChatWindow.swift", "KeyboardShortcut(.return, modifiers: [.command, .option])"),
                          ("ChatWindow.swift", 'KeyboardShortcut(".", modifiers: .command)')):
            self.assertIn("model.hasPaneFocus ? " + key, read(name))
        self.assertIn("ComposerTextView.focusShown(chat: model.stateChatID)", read("ChatLanesPart.swift"))

    def test_every_lane_can_be_taken_to_one_row(self):
        row = between(read("ChatLanesView.swift"), "struct ChatLaneRow: View {", "\n}\n")
        self.assertIn("NSEvent.modifierFlags.contains(.option) { actions.fold(nil, open) }", row)
        self.assertIn('Button(collapsed ? "Expand All" : "Collapse All")', row)
        self.assertIn('(open ? "Collapse " : "Expand ") + lane.name', row)
        # A card's words travel with it, and none show outside it as it closes.
        self.assertIn(".geometryGroup()", between(read("ChatLanesView.swift"), "struct ChatLanesList: View {", "\n}\n"))
        self.assertLess(row.index(".clipShape(RoundedRectangle"), row.index(".modifier(ChatLaneSurface("))
        # What was folded by hand is the window's to remember, chat by chat.
        self.assertIn("@Published var folded: [String: Bool]", between(read("ChatLanesNeeds.swift"), "final class ChatLanesMemory: ObservableObject {", "\n}\n"))

    def test_an_option_and_a_quiet_action_are_easy_to_hit(self):
        needs = read("ChatLanesNeeds.swift")
        self.assertIn(".frame(minHeight: 26).contentShape(Rectangle())", between(needs, "struct ChatLaneQuietButton: ButtonStyle {", "\n}\n"))
        for action in ('Button("Dismiss") { memory', 'Button("Dismiss") { answer', 'Button("Open in Code", action: actions.openInCode).buttonStyle(ChatLaneQuietButton())'):
            self.assertIn(action, needs)

    def test_a_helper_says_which_member_sent_for_it(self):
        helper = {"id": "h", "route": "r", "entries": [], "memberID": "m1"}
        self.assertEqual(chat_agents.visible(helper)["memberID"], "m1")
        self.assertIsNone(chat_agents.visible({"id": "h", "route": "r", "entries": []})["memberID"])


# The app's own files, and the few views they name that a lane never draws.
FILES = ("ChatLaneRules", "ChatLanes", "ChatPaneSizing", "ChatModel", "ChatOutboundWriter", "ChatMentions", "ChatInspectorModel", "ChatWorkspaces", "ChatFolderPicker",
         "ChatSharedTime", "ChatBlackboardModel", "ChatGitOverview", "ChatTeamControls", "ChatNotifications", "ChatPickerRules", "ChatTranscriptLayout",
         "ChatActivityStrip", "ChatQuestions", "ChatSharedActivity", "ChatToolGlyph", "HubTheme", "ChatProviderActivity", "ChatFonts")

STUBS = r'''
import AppKit
import SwiftUI

extension ChatEntry: ChatTranscriptItem {
    var hasAttachments: Bool { attachments?.isEmpty == false }
}
final class ChatTranscriptDisclosures {}
struct ProviderPresentation: Decodable { var accent: String; var runtimeProvider: String; var displayProvider: String; var color: Color { .blue } }
@MainActor final class BridgeModel {
    var python: String? = nil
    var helper = URL(fileURLWithPath: "/unused/gateway.py")
    var workerEnvironment: [String: String] = [:]
    func startGateway() async throws {}
}
extension ChatModel {
    func route(named route: String) -> ChatRoute? { models.first { $0.route == route } }
    func label(for route: String) -> String { self.route(named: route)?.label ?? route }
}
enum ChatTasksTeam { static func folderName(_ path: String) -> String { (path as NSString).lastPathComponent } }
enum ChatMarkdownBlocks { static func inline(_ text: String) -> AttributedString { AttributedString(text) } }

struct ProviderMark: View { var presentation: ProviderPresentation; var size: CGFloat; var body: some View { Text("provider") } }
struct ChatProviderIcon: View { var presentation: ProviderPresentation?; var size: CGFloat; var body: some View { Text("provider") } }
struct ChatSharedSpinner: View { var accent: Color; var size: CGFloat = 12; var body: some View { Text("working") } }
struct ChatHoverFill: ViewModifier { func body(content: Content) -> some View { content } }
struct HubSidebarActions<Content: View>: View { @ViewBuilder var content: Content; var body: some View { VStack { content } } }
struct HubSidebarAction: View { var icon: String; var title: String; var hint: String; var selected = false; var action: () -> Void; var body: some View { Button(title, action: action) } }
struct HubSidebarActionLabel: View { var icon: String; var title: String; var hint: String; var body: some View { Text(title) } }
struct HubSidebarSectionHeader: View { var title: String; var count: Int? = nil; var body: some View { Text(title) } }
struct ChatSchedulePanel: View {
    var model: ChatModel; var draft: Bool; var chatID: String?; var dismiss: () -> Void
    var body: some View { Text("schedule") }
}
extension View {
    func hubCard(cornerRadius: CGFloat, accent: Color? = nil) -> some View { self }
    func chatDockedCard() -> some View { self }
}
struct ChatButtonStyle: ButtonStyle {
    var primary = false
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
'''

CASES = r'''
import AppKit
import Combine
import SwiftUI

typealias Row = [String: Any]

@main struct Cases {
    nonisolated(unsafe) static var failures = 0
    static func check(_ ok: Bool, _ what: String, line: Int = #line) {
        if !ok { failures += 1; print("FAILED line \(line): \(what)") }
    }
    static func decode<T: Decodable>(_ type: T.Type, _ value: Any) -> T {
        try! JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value))
    }

    /// The user's message is at `began`; everything else is that many seconds after it.
    static let began = 1_800_000_000.0
    static func row(_ id: String, _ kind: String, _ after: Double, _ text: String = "", _ more: Row = [:]) -> Row {
        ["id": id, "kind": kind, "text": text, "time": began + after, "route": "r/sol", "isError": kind == "error", "changedFiles": [String]()].merging(more) { $1 }
    }
    static func tool(_ id: String, _ after: Double, _ more: Row = [:]) -> Row {
        row(id, "tool", after, "", ["tool": "run_shell", "summary": "Run in /x:\nls", "detail": "Done."].merging(more) { $1 })
    }
    static func by(_ member: String) -> Row { ["memberID": member, "memberName": member.uppercased(), "contributionID": "c-" + member] }
    static func member(_ id: String, _ status: String, _ more: Row = [:]) -> Row {
        ["id": id, "name": id.uppercased(), "label": "Model", "choice": "c-" + id, "route": "r/" + id, "account": "a", "effort": "high",
         "responsibility": "", "status": status, "nextStep": "", "contributions": 1, "contributionID": "c-" + id].merging(more) { $1 }
    }
    static func team(_ members: [Row], _ more: Row = [:]) -> Row { ["enabled": true, "status": "working", "members": members].merging(more) { $1 } }
    static let panel: Row = ["execution": ["mode": "task", "contextTokens": 200_000, "processes": 16, "structure": "panel"] as Row]
    static func stamp(_ after: Double) -> String { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: began + after)) }
    static func task(_ id: String, _ owner: String, _ status: String, _ after: Double = 60) -> Row {
        ["id": id, "title": "Task " + id, "owner": owner, "status": status, "updated": stamp(after)].merging(status == "completed" ? ["completedAt": stamp(after)] : [:]) { $1 }
    }
    static func todos(_ team: Bool, _ lanes: [(String, [String])]) -> Row {
        ["team": team, "lanes": lanes.map { lane in
            ["id": lane.0, "name": lane.0, "done": 0, "total": lane.1.count,
             "items": lane.1.enumerated().map { ["id": "\($0.offset)", "content": "To-do \($0.offset)", "status": $0.element] }] as Row
        }]
    }
    static func question(_ id: String, _ after: Double, mode: String = "wait", _ more: Row = [:]) -> Row {
        row("row-" + id, "question", after, "", ["question": ["id": id, "status": "pending", "mode": mode, "asker": "M1", "answers": Row(),
            "questions": [["id": "i", "header": "", "question": "Which \(id)?", "multiSelect": false, "options": [["label": "A", "description": ""]]] as Row]] as Row].merging(more) { $1 })
    }
    static func source(_ rows: [Row], team: Row? = nil, tasks: [Row] = [], todos: Row? = nil, busy: Bool = true) -> ChatLaneSource {
        var source = ChatLaneSource()
        source.entries = decode([ChatEntry].self, rows); source.tasks = decode([ChatTeamTask].self, tasks); source.busy = busy
        source.team = team.map { decode(ChatTeamSnapshot.self, $0) }; source.todos = todos.map { decode(ChatTodoSnapshot.self, $0) }
        source.solo = ("Sol", "high", "r/sol", "c-sol"); source.turnStarted = busy ? began : nil
        return source
    }
    static func ids(_ entries: [ChatEntry]) -> [String] { entries.map(\.id) }

    @MainActor static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        if CommandLine.arguments.count > 1 { recorded(CommandLine.arguments[1]); print(failures == 0 ? "LANES_OK" : "\(failures) failed"); exit(failures == 0 ? 0 : 1) }
        solo(); run(); roster(); panels(); tasks(); helpers(); order(); columns(); room(); needs(); endings(); drafts(); words(); model()
        if failures > 0 { print("\(failures) failed"); exit(1) }
        print("LANES_OK")
    }

    // MARK: One model

    static func solo() {
        let user = row("u", "user", 0, "Go")
        func state(_ rows: [Row], busy: Bool = false, _ change: (inout ChatLaneSource) -> Void = { _ in }) -> ChatLane {
            var source = source(rows, busy: busy); change(&source)
            let lanes = ChatLanes.build(source)
            check(lanes.count == 1 && lanes[0].memberID == nil, "a solo chat has one lane")
            return lanes[0]
        }
        check(state([]).state == .ready, "a new chat's model is ready")
        check(state([user], busy: true).state == .working, "it works while the chat runs")
        check(state([user, row("a", "assistant", 5, "Done.")]).state == .done, "and is done after")
        check(state([user, row("a", "assistant", 5, "Half")]) { $0.stopped = true }.state == .stopped, "a run that was stopped is not done")
        let failed = state([user, row("e", "error", 5, "No balance left.")])
        check(failed.state == .failed && failed.reason == "No balance left.", "a failure says why")
        let asks = state([user], busy: true) { $0.asking = ["": .init(text: "bash build.sh", code: true)] }
        check(asks.state == .asks && asks.asksCode && asks.reason == "bash build.sh", "an approval holds it up, with the command")
        let patch = state([user], busy: true) { $0.asking = ["": .init(text: "Apply patch:\nUpdate: # a.swift", code: true)] }
        check(patch.asks == "Apply patch: Update: # a.swift", "on one line it still names the file: \(patch.asks)")
        check(state([user], busy: true) { $0.asking = ["": .init(text: "# Which **one**?")] }.asks == "Which **one**?", "a question is its words")
        let doing = ChatLanes.build(source([user], todos: todos(false, [("solo", ["completed", "in_progress", "pending"])])))[0]
        check(doing.task?.title == "To-do 1" && doing.todoProgress == (1, 3), "the to-do it is on is its task")
        check(doing.identity == "High" && doing.name == "Sol", "the model is not named twice")
    }

    // MARK: What it said, and the work beside that

    static func run() {
        let earlier = [row("u0", "user", -100, "Earlier"), row("old", "assistant", -90, "An answer from the run before.")]
        let rows = earlier + [row("u", "user", 0, "Go"), tool("t1", 5), row("first", "assistant", 10, "First."), tool("t2", 15), row("second", "assistant", 20, "Second.")]
        var lane = ChatLanes.build(source(rows + [tool("t3", 25), tool("t4", 30)]))[0]
        check(lane.message?.id == "second" && ids(lane.fold) == ["t3", "t4"], "the newest message, and the work since it: \(ids(lane.fold))")
        check(lane.started == began + 5, "it started with this run, not the one before")
        lane = ChatLanes.build(source(rows))[0]
        check(lane.message?.id == "second" && ids(lane.fold) == ["t2"], "until there is any, the work that led to it: \(ids(lane.fold))")
        lane = ChatLanes.build(source(earlier + [row("u", "user", 0, "Go"), tool("t1", 5)]))[0]
        check(lane.message == nil && ids(lane.fold) == ["t1"], "nothing said yet is never filled in from an earlier run")
        // An update sent while it works is part of the run it was sent into.
        let updated = rows + [row("u2", "user", 40, "Also this")]
        check(ChatLanes.build(source(updated))[0].message?.id == "second", "an update does not blank the lane")
        check(ChatLanes.build(source(updated + [row("a", "assistant", 50, "Done.")], busy: false))[0].message?.id == "a", "an ended run is read from its last message")
        lane = ChatLanes.build(source([row("u", "user", 0), row("said", "assistant", 5, "Said."), tool("r", 6, ["tool": "react_to_message"]), tool("q", 7, ["tool": "request_user_input"]),
                                       row("blank", "assistant", 8, " \n")]))[0]
        check(lane.message?.id == "said" && lane.fold.isEmpty, "reactions, questions and blank rows are not work: \(ids(lane.fold))")
        var live = source(rows); live.live = ["second"]
        check(ChatLanes.build(live)[0].speaking, "it is speaking while the message arrives")
    }

    // MARK: A Team

    static func roster() {
        func states(_ busy: Bool) -> [ChatLane.State] {
            let members = ["working", "waiting", "queued", "done", "error", "stopped", "needs_input", "ready"].enumerated().map { member("m\($0.offset)", $0.element) }
            return ChatLanes.build(source([row("u", "user", 0)], team: team(members), busy: busy)).map(\.state)
        }
        check(states(true) == [.working, .waiting, .queued, .done, .failed, .stopped, .asks, .ready], "each member's own state: \(states(true))")
        check(states(false) == [.stopped, .stopped, .ready, .done, .failed, .stopped, .asks, .ready], "nobody is at work in a run that is over: \(states(false))")
        let rows = [row("u", "user", 0), row("a", "assistant", 5, "One's.", by("m1")), tool("b", 6, by("m2")), row("c", "assistant", 7, "Two's.", by("m2"))]
        let lanes = ChatLanes.build(source(rows, team: team([member("m1", "waiting", ["waitReason": "Waiting for M2 to finish"]), member("m2", "working"), member("m3", "error", ["failureReason": "Refused."])])))
        check(lanes.map(\.name) == ["M1", "M2", "M3"] && lanes.map { $0.message?.id } == ["a", "c", nil], "each member's rows are its own")
        check(lanes.map(\.reason) == ["Waiting for M2 to finish", "", "Refused."], "and so is what holds it up: \(lanes.map(\.reason))")
        check(ChatLanes.summary(lanes) == "1 working · 1 waiting · 1 failed", ChatLanes.summary(lanes))
        check(ChatLanes.summary(ChatLanes.build(source([], team: team([member("m1", "ready")]), busy: false))) == "Nobody is working", "an idle Team says so")
        // A Team switched off is a solo chat again.
        check(ChatLanes.build(source(rows, team: team([member("m1", "ready")], ["enabled": false]))).map(\.id) == [ChatLanes.soloID], "no Team, no roster")
    }

    static func panels() {
        let dispatches: [Row] = [["id": "d1", "from": "b", "fromName": "B", "to": "m", "task": "t1", "taskTitle": "The first piece", "status": "done", "time": began + 10, "ended": began + 50],
                                 ["id": "d2", "from": "c", "fromName": "C", "to": "m", "task": "t2", "taskTitle": "The second piece", "status": "working", "time": began + 60],
                                 ["id": "d3", "from": "c", "fromName": "C", "to": "q", "task": "t3", "taskTitle": "The third piece", "status": "queued", "time": began + 70]]
        let rows = [row("u", "user", 0), row("old", "assistant", 20, "About the first.", by("m").merging(["dispatchID": "d1"]) { $1 }), tool("new", 65, by("m").merging(["dispatchID": "d2"]) { $1 })]
        let lanes = ChatLanes.build(source(rows, team: team([member("b", "waiting", ["rank": "boss"]), member("c", "working", ["rank": "captain"]), member("m", "working", ["rank": "member"]),
                                                             member("q", "queued", ["rank": "member", "waitReason": "Dispatched by C · The third piece"])], panel.merging(["dispatches": dispatches]) { $1 })))
        check(lanes.map(\.rank.lead) == [true, true, false, false], "the leads are marked")
        check(lanes[2].task == .init(id: "t2", title: "The second piece", status: "in_progress", from: "C"), "a member's task is its dispatch, with who sent it")
        check(lanes[2].message == nil && ids(lanes[2].fold) == ["new"] && lanes[2].started == began + 60, "and its rows and clock are that dispatch's alone")
        check(lanes[3].state == .queued && lanes[3].reason.isEmpty && lanes[3].task?.from == "C", "a queued dispatch does not repeat its task as the reason")
    }

    static func tasks() {
        func lane(_ status: String, _ tasks: [Row], todos list: Row? = nil) -> ChatLane { ChatLanes.build(source([row("u", "user", 0)], team: team([member("m1", status)]), tasks: tasks, todos: list))[0] }
        let mixed = [task("a", "m1", "pending"), task("b", "m1", "in_progress"), task("c", "m1", "completed"), task("d", "m2", "in_progress"), task("e", "", "pending")]
        check(lane("working", mixed).task?.id == "b" && lane("working", mixed).queued == 1, "the task in hand, and how many more it holds")
        check(lane("waiting", [task("a", "m1", "pending"), task("b", "m1", "blocked")]).task?.id == "b", "a blocked task before one not begun")
        check(lane("done", [task("a", "m1", "completed", 60), task("b", "m1", "completed", 90)]).task?.id == "b", "a finished member shows what it finished last")
        let list = todos(true, [("m1", ["completed", "in_progress"])])
        check(lane("working", [], todos: list).task == .init(title: "To-do 1", status: "in_progress"), "without a task, the to-do it is on")
        check(lane("working", mixed, todos: list).task?.id == "b" && lane("working", mixed, todos: list).todoProgress == (1, 2), "with one, its to-dos are its progress")
        check(lane("ready", []).task == nil, "nothing is made up for a member with nothing to do")
    }

    static func helpers() {
        func agent(_ id: String, _ member: Any, _ status: String) -> Row {
            ["id": id, "route": "r/x", "account": "a", "label": "Small model", "task": "Look it up", "status": status, "memberID": member, "changedFiles": [String](), "entries": [tool("h" + id, 30)]]
        }
        var source = source([row("u", "user", 0)], team: team([member("m1", "working"), member("m2", "working")]))
        source.agents = decode([ChatAgent].self, [agent("a", "m2", "working"), agent("b", "m1", "completed"), agent("c", NSNull(), "working")])
        let lanes = ChatLanes.build(source)
        check(lanes.map(\.id) == ["m1", "m2", "helper:a"], "a helper at work stands under the member that sent for it: \(lanes.map(\.id))")
        check(lanes[2].parent == "m2" && lanes[2].task?.title == "Look it up" && lanes[2].started == began + 30, "with what it was sent to do")
        check(ChatLanes.listing(lanes, collapsed: ["m2"]).shown.map(\.id) == ["m1", "m2"], "one row stands for a lane and its helpers")
    }

    // MARK: Where each stands

    static func lanes(_ states: [(String, ChatLane.State)], tasks: Bool = true) -> [ChatLane] {
        states.map { name, state in
            ChatLane(id: name, memberID: name, name: name, model: "", effort: "", route: "", choice: "", state: state, task: tasks ? .init(title: "T", status: "pending") : nil)
        }
    }

    static func order() {
        let few = lanes([("wait", .waiting), ("work", .working), ("fail", .failed), ("done", .done), ("ask", .asks)])
        check(ChatLanes.listing(few).shown.map(\.id) == ["ask", "fail", "work", "wait", "done"], "who needs the user, then who works, then the rest")
        check(ChatLanes.listing(few, columns: 2).shown.map(\.id) == ["ask", "work", "fail", "wait", "done"], "in columns the tall lanes come first, so rows line up")
        var many = lanes([("lead", .waiting), ("work", .working), ("a", .waiting), ("b", .queued), ("c", .waiting), ("x", .done), ("y", .ready)])
        many[0].rank = .boss
        var listing = ChatLanes.listing(many)
        check(listing.shown.map(\.id) == ["work", "lead", "x", "y"] && listing.waiting.map(\.id) == ["a", "b", "c"], "more than two waiting fold into a line, a lead never")
        listing = ChatLanes.listing(many, columns: 2)
        check(listing.waiting.isEmpty && listing.shown.count == 7, "two columns have room for four")
        check(ChatLanes.listing(lanes([("a", .done), ("b", .done), ("c", .done)])).shown.count == 3, "nothing folds once nobody works")
    }

    static func columns() {
        let eight = lanes((0..<8).map { ("m\($0)", $0 < 3 ? .working : .waiting) })
        /// The pane a window of this width leaves beside the sidebar.
        func pane(_ window: CGFloat, rail: Bool = true) -> CGFloat {
            window - (rail ? ChatPaneSizing.layout(window: window, railPreferred: true, inspectorVisible: false, rail: ChatPaneSizing.railDefault, inspector: 0).rail + ChatPaneSizing.divider : 0)
        }
        func grid(_ lanes: [ChatLane], _ window: CGFloat, rail: Bool = true, zoom: CGFloat = 1) -> ChatLanes.Grid { ChatLanes.grid(lanes, pane: pane(window, rail: rail), column: 760 * zoom, zoom: zoom) }
        check(grid(eight, 1100).columns == 1 && grid(eight, 1512).columns == 2 && grid(eight, 1920).columns == 3, "two across at 1512, three at 1920")
        check(grid(eight, 5120, rail: false).columns == 3, "never four, in any window")
        for window in stride(from: CGFloat(720), through: 5120, by: 7) {
            for zoom in [CGFloat(0.8), 1, 1.3, 2] {
                let pane = pane(window), grid = grid(eight, window, zoom: zoom)
                check(grid.width <= pane - 2 * ChatLanes.margin + 0.5, "the lanes stay inside a \(window) pt window at \(zoom)")
                if grid.columns > 1 {
                    check(grid.lane >= ChatLanes.narrowest * zoom - 1 && grid.lane <= ChatLanes.widest * zoom, "a column reads as a sentence: \(grid.lane) at \(window), \(zoom)")
                    check(pane - grid.width >= 2 * ChatLanes.gridMargin - 0.5 && grid.gap == 12, "with its margins")
                }
            }
        }
        check(grid(Array(eight.prefix(2)), 1920).columns == 2 && grid(Array(eight.prefix(1)), 1920).columns == 1, "never more columns than lanes")
        check(grid(lanes([("a", .done), ("b", .ready), ("c", .failed)]), 1920).columns == 1, "a Team at rest keeps the composer's column")

        // Two at rest, or three of one row, are as tall as one at work.
        let two = grid(eight, 1512), listed = ChatLanes.listing(Array(eight.prefix(7)), columns: 2).shown
        check(ChatLanes.folds(eight[0], in: two) && ChatLanes.folds(eight[7], in: two), "in columns every lane has more than one row to put away")
        check(!ChatLanes.folds(eight[7], in: grid(eight, 1100)), "alone in its column a resting lane is one row already")
        let places = ChatLanes.places(listed, in: two)
        check((0..<4).map { places["m\($0)"] } == [0, 1, 0, 1], "each lane goes to the shorter column: \(places)")
        // Putting lanes away moves nobody across, so the same columns have to
        // come out even when every lane is down to one row.
        for across in 2...3 {
            for (working, waiting) in (1...8).flatMap({ working in (0...2 * across).map { (working, $0) } }) where working + waiting >= across {
                let mixed = lanes((0..<working + waiting).map { ("m\($0)", $0 < working ? .working : .waiting) })
                let rows = Dictionary(grouping: ChatLanes.places(mixed, in: .init(columns: across, lane: 500, width: 1600, stacked: true, tasked: true)).values, by: { $0 }).mapValues(\.count)
                check(rows.count == across && rows.values.max()! - rows.values.min()! <= 1, "\(working) at work and \(waiting) waiting, \(across) across: \(rows)")
            }
        }
        var helped = lanes([("a", .working), ("b", .working)]); helped.insert(ChatLane(id: "h", parent: "a", name: "h", model: "", effort: "", route: "", choice: "", state: .working), at: 1)
        check(ChatLanes.places(helped, in: two)["h"] == 0 && !ChatLanes.folds(helped[1], in: two), "a helper stays under its lane")
    }

    static func room() {
        for height in stride(from: CGFloat(420), through: 1600, by: 20) {
            let empty = ChatLanes.room(height: height, above: 0, composer: 110), card = ChatLanes.room(height: height, above: 150, composer: 110)
            check(empty.composer == (height - 110) / 2 && card.composer == empty.composer, "the composer is in the middle, with a card over it or not: \(height)")
            let long = ChatLanes.room(height: height, above: 5000, composer: 110)
            check(long.composer + 110 + ChatLanes.least <= height + 0.5 || long.composer == empty.composer, "a long card leaves room for a lane")
            check(long.above == long.composer, "and scrolls in what it has")
            check(empty.lanes == empty.composer + 110 && empty.lanes + empty.below == height, "the lanes have the rest: \(empty)")
        }
        // Side by side a pane can be too short for halves.
        for height in stride(from: CGFloat(268), to: ChatLanes.short, by: 20) {
            let empty = ChatLanes.room(height: height, above: 0, composer: 110, docked: true), card = ChatLanes.room(height: height, above: 120, composer: 110, docked: true)
            check(empty.composer == height - 110 && card.composer == empty.composer, "the composer is at the foot, and a card moves nothing: \(height)")
            check(empty.lanes == 0 && empty.below == height - 110 && card.below == height - 230 && card.above == 120, "the card's room comes from the lanes: \(card)")
            let long = ChatLanes.room(height: height, above: 5000, composer: 110, docked: true)
            check(long.above == height - 110 && long.below == 0, "to the last of it")
        }
        // The smallest window there is, its sidebar hidden, holds one pane taller than that.
        check(ChatLanes.short <= 536 - 36 - 36 - 37 && ChatLanes.shortest < ChatLanes.short, "a single pane always has its composer in the middle")

        // A short pane starts its lanes at a row each, until one is asked for.
        var several = [("a", ChatLane.State.working), ("b", .asks), ("c", .ready)].map { ChatLane(id: $0.0, name: $0.0, model: "", effort: "", route: "", choice: "", state: $0.1) }
        several.insert(ChatLane(id: "h", parent: "a", name: "h", model: "", effort: "", route: "", choice: "", state: .working), at: 1)
        check(ChatLanes.collapsed(several, folded: [:], docked: false).isEmpty, "a tall one opens them")
        check(ChatLanes.collapsed(several, folded: [:], docked: true) == ["a", "b", "c"], "a short one closes them, and a helper goes with its lane")
        check(ChatLanes.collapsed(several, folded: ["a": false, "c": true], docked: true) == ["b", "c"], "one opened by hand stays open")
        check(ChatLanes.collapsed(several, folded: ["a": false, "c": true], docked: false) == ["c"], "and one closed by hand closed, whatever the height")
        check(ChatLanes.collapsed([several[0]], folded: [:], docked: true).isEmpty, "a lane alone has the pane to itself")
    }

    // MARK: What waits on the user

    static func needs() {
        let rows = [row("u", "user", 0), question("later", 5, mode: "async", by("m1")), question("now", 10, by("m1")), row("a", "assistant", 20, "Report.", by("m2"))]
        let roster = team([member("m1", "waiting"), member("m2", "working"), member("m3", "error", ["failureReason": "Refused."]), member("m4", "needs_input")])
        let done = [task("old", "m2", "completed", -500), task("t1", "m2", "completed", 30), task("t2", "m2", "completed", 40)]
        var source = source(rows, team: roster, tasks: done)
        let questions = source.entries.filter { $0.kind == "question" }.map { ChatPendingQuestion(entryID: $0.id, route: $0.route, memberID: $0.memberID, record: $0.question!) }
        source.asking = ["m1": .init(text: "Which now?")]
        // As the Host words a member's: chat_team puts its name in front.
        let approval = decode(ChatApproval.self, ["id": "ap", "summary": "Team · M2: Run in /x/Hub:\nbash build.sh", "workspace": "/x/Hub", "memberID": "m2", "memberName": "M2"] as Row)
        let lanes = ChatLanes.build(source)
        func list(_ dismissed: Set<String> = [], busy: Bool = true, approval ask: ChatApproval? = nil) -> [ChatLaneNeed] {
            ChatLanes.needs(lanes: lanes, questions: questions, approval: ask, tasks: source.tasks, entries: source.entries, busy: busy, dismissed: dismissed)
        }
        let all = list(approval: approval).map { String($0.id.prefix { $0 != ":" }) + ":" + $0.id.split(separator: ":")[1] }
        check(all == ["question:now", "approval:ap", "input:m4", "failure:m3", "question:later", "task:t2", "task:t1"], "most pressing first, and only this run's tasks: \(all)")
        check(list().filter(\.blocks).count == 3 && list().filter { !$0.opens }.count == 2, "what holds somebody up is told from news")
        let failure = list().first { $0.id.hasPrefix("failure:") }!.id
        check(!list([failure]).contains { $0.id == failure }, "what the user clears stays cleared")
        check(approval.command == "bash build.sh" && approval.heading == "asks to run in Hub", "an approval is put as its action, without the name the card already has: \(approval.command)")
        let own = decode(ChatApproval.self, ["id": "ap", "summary": "Apply patch:\nUpdate: a.swift", "workspace": "/x/Hub"] as Row)
        check(own.command == "Apply patch:\nUpdate: a.swift" && own.heading == "asks: Apply patch", "and a solo chat's as the Host words it")
        // A task finished again after being cleared is news again.
        var again = source; again.tasks = decode([ChatTeamTask].self, [task("t1", "m2", "completed", 90)])
        let cleared = Set(list().map(\.id))
        check(ChatLanes.needs(lanes: lanes, questions: [], approval: nil, tasks: again.tasks, entries: again.entries, busy: true, dismissed: cleared).map(\.id).contains { $0.hasPrefix("task:t1") }, "a task done twice says so twice")
    }

    static func endings() {
        let patch: Row = ["tool": "apply_patch", "summary": "Apply patch:\nUpdate: a.swift", "detail": "--- a/a.swift\n+++ b/a.swift\n@@\n+x\n+y\n-z", "changedFiles": ["a.swift"]]
        let rows = [row("u", "user", 0), tool("p", 60, by("b").merging(patch) { $1 }), row("boss", "assistant", 100, "The answer.", by("b")), row("m", "assistant", 120, "A late report.", by("m"))]
        let source = source(rows, team: team([member("b", "done", ["rank": "boss"]), member("m", "done", ["rank": "member"])], panel), busy: false)
        let lanes = ChatLanes.build(source)
        func list(_ lanes: [ChatLane], stopped: Bool = false, busy: Bool = false) -> [ChatLaneNeed] {
            ChatLanes.needs(lanes: lanes, questions: [], approval: nil, tasks: [], entries: source.entries, busy: busy, stopped: stopped, dismissed: [])
        }
        guard case .answer(let answer, let run)? = list(lanes).first?.kind else { return check(false, "a finished run ends with its answer") }
        check(answer.id == "boss", "a Panel's answer is its Boss's, not the last to speak")
        check(run == ChatLaneRun(stopped: false, seconds: 120, files: 1, added: 2, removed: 1), "with what the run took and changed: \(run)")
        if case .answer(_, let run)? = list(lanes, stopped: true).first?.kind { check(run.stopped, "a stopped run is not called finished") } else { check(false, "a stopped run still shows what it said") }
        check(list(lanes, busy: true).isEmpty, "there is no answer while it runs")
        var failed = lanes; failed[1].state = .failed
        check(list(failed).allSatisfy { if case .answer = $0.kind { return false }; return true }, "nor over a failure")
    }

    // MARK: Words

    static func drafts() {
        let members = ["Sol", "Opus 5"].map { ChatMentionTarget(id: $0.lowercased(), name: $0, route: "", accent: .red) }
        func draft(_ text: String) -> ChatLaneDraft? { ChatLaneDraft(text, members: members) }
        check(draft("Fix the sun")! == draft("  Fix the sun\n")! && draft("Fix the sun")!.owner == "" && draft("Fix the sun")!.detail == "", "a line is a title")
        check(draft("@Sol, fix the sun").map { [$0.title, $0.owner, $0.detail] } == ["fix the sun", "sol", ""], "a name in front says whose it is")
        check(draft("Ask @Opus 5 about the sun").map { [$0.title, $0.owner] } == ["Ask @Opus 5 about the sun", "opus 5"], "a name inside is kept in the sentence")
        check(draft("@Sol and @Opus 5: agree a sun")?.owner == "", "two names are nobody's task")
        check(draft("Fix the sun\n\nIt is upside down.").map { [$0.title, $0.detail] } == ["Fix the sun", "Fix the sun\n\nIt is upside down."], "more than a line is its description")
        check(draft("@Sol ") == nil && draft(" \n") == nil, "nothing to do is no task")
        let long = draft(String(repeating: "word ", count: 60))!
        check(long.title.count <= ChatLaneDraft.titleLimit && long.title.hasSuffix("…") && long.detail.count > 200, "a long line is cut in the title and kept whole below")
    }

    static func words() {
        check(ChatLanes.preview("## Found it\n\n```swift\nlet x = 1\n```\n> The sun is **low**.\n---\nNext.") == "Found it The sun is **low**. Next.", ChatLanes.preview("## Found it\n\n```swift\nlet x = 1\n```\n> The sun is **low**.\n---\nNext."))
        check(ChatLanes.preview(String(repeating: "A sentence.\n", count: 2_000)).count < 500, "a long reply is cut before it is drawn")
        check(ChatLane.clock(247) == "04:07" && ChatLane.clock(3_847) == "01:04:07" && ChatLane.clock(-5) == "00:00", "the composer's clock")
        check(ChatLane.span(42) == "42s" && ChatLane.span(250) == "4m" && ChatLane.span(4_320) == "1h 12m", "how long it took")
        check(ChatLanes.moment("2027-01-15T08:00:00.123456+00:00") == ChatLanes.moment("2027-01-15T08:00:00Z") && ChatLanes.moment("") == nil && ChatLanes.moment(nil) == nil, "the Host's times, with or without fractions")
    }

    // MARK: The chat behind it

    /// Nothing here saves a preference, so no file is left behind.
    static let preferences = UserDefaults(suiteName: "ProviderHub.ChatLanesTests")!

    /// The run `record` below takes from the real Host: a Boss gives two
    /// members a task each, one asks the user and the other wants to run `ls`.
    @MainActor static func recorded(_ folder: String) {
        let model = ChatModel(sendCommand: { _ in true }, uptime: { 100 }, preferences: preferences)
        func replay(_ name: String) -> ([ChatLane], [String], ChatModel) {
            model.consume(try! Data(contentsOf: URL(fileURLWithPath: folder + "/" + name)))
            let chat = model.paneModel(for: model.selectedID ?? ""), lanes = ChatLanes.build(chat.laneSource)
            let needs = ChatLanes.needs(lanes: lanes, questions: chat.pendingQuestions(), approval: chat.approval, tasks: chat.teamTasks, entries: chat.entries,
                                        busy: chat.busy, stopped: chat.runStopped, dismissed: [])
            return (lanes, needs.map { String($0.id.prefix { $0 != ":" }) }, chat)
        }
        var (lanes, needs, chat) = replay("held.jsonl")
        check(chat.arrived, "the Host's own events bring its rows")
        guard lanes.count == 3 else { return check(false, "a lane for each member: \(lanes.map(\.name))") }
        check(lanes.map(\.name) == ["Opus", "Sol", "Kimi"] && lanes[0].rank == .boss && lanes.map(\.state) == [.waiting, .asks, .asks], "who holds whom up: \(lanes.map(\.state))")
        check(lanes[0].reason == "Waiting for Sol and Kimi to finish" && lanes[0].message?.text == "Split in two.", "why the Boss waits: \(lanes[0].reason)")
        check(lanes[1].task?.title == "Read the sun" && lanes[1].task?.from == "Opus" && lanes[1].todoProgress == (1, 2), "a dispatch is the task, to-dos its progress: \(String(describing: lanes[1].task))")
        check(lanes[1].asks == "Which sun?" && lanes[2].asks == "ls" && lanes[2].asksCode, "what each asks: \(lanes.map(\.asks))")
        check(needs == ["question", "approval"] && chat.approval?.heading == "asks to run in project", "both are put to the user: \(needs), \(chat.approval?.heading ?? "")")
        check(lanes.allSatisfy { $0.started != nil && $0.ended == nil }, "each has a clock")
        (lanes, needs, chat) = replay("over.jsonl")
        check(!chat.busy && !chat.runStopped && lanes.map(\.state) == [.done, .done, .done], "all done: \(lanes.map(\.state)), \(chat.status)")
        check(lanes.dropFirst().map { $0.task?.status } == ["completed", "completed"] && lanes[1].todoProgress == (2, 2) && lanes.allSatisfy { $0.ended != nil }, "with what each finished")
        check(needs == ["answer"] && ChatLanes.answer(chat.entries, lanes: lanes)?.text == "The sun is right.", "and the Boss's answer for the user: \(needs)")
        check(chat.teamTasks.allSatisfy { ChatLanes.moment($0.completedAt) != nil }, "the Host's times are read")
        check(model.standing(of: model.selectedID ?? "") == .idle, "nothing is left waiting on the user")
    }

    @MainActor static func model() {
        var commands: [Row] = [], writable = true
        let model = ChatModel(sendCommand: { commands.append($0); return writable }, uptime: { 100 }, preferences: preferences)
        func send(_ event: Row) { model.consume(try! JSONSerialization.data(withJSONObject: event) + Data("\n".utf8)) }
        let chats: [Row] = ["team", "other"].map { ["id": $0, "title": $0, "updated": stamp(0), "lastUserMessage": stamp(0), "route": "r/sol", "account": "a", "workspace": "/x/Hub", "effort": "high", "approvalMode": "manual", "scope": "s"] }
        send(["event": "ready"]); send(["event": "chats", "chats": chats])
        let rows = [row("u", "user", 0), row("a", "assistant", 5, "Hello.", by("m1")), question("q", 6, by("m1"))]
        send(["event": "selected", "id": "team", "entries": rows, "busy": true, "status": "Working…", "approval": NSNull(), "totalEntries": rows.count])
        send(["event": "team", "chat": "team", "team": team([member("m1", "working"), member("m2", "waiting")])])
        send(["event": "team_tasks", "chat": "team", "tasks": [task("t1", "m1", "in_progress")]])
        let chat = model.paneModel(for: "team")
        var lanes = ChatLanes.build(chat.laneSource)
        check(lanes.map(\.state) == [.asks, .waiting] && lanes[0].reason == "Which q?" && lanes[0].task?.id == "t1", "a question from the Host holds its asker up: \(lanes.map(\.state))")
        send(["event": "approval", "chat": "team", "approval": ["id": "ap", "summary": "Team · M2: Run in /x/Hub:\nbash build.sh", "workspace": "/x/Hub", "memberID": "m2", "memberName": "M2"] as Row])
        lanes = ChatLanes.build(chat.laneSource)
        check(lanes[1].state == .asks && lanes[1].asksCode && lanes[1].reason == "bash build.sh", "an approval holds up the member whose action it is, and no other")
        check(model.standing(of: "team") == .asks("M2 needs your approval"), "the rail names it: \(model.standing(of: "team"))")

        // Adding a task writes to the Team's own list, and interrupts nobody.
        commands = []; chat.draft = "@M2 Write the notes"
        chat.addTeamTask(title: "Write the notes", detail: "", owner: "m2")
        check(commands.count == 1 && commands[0]["command"] as? String == "team_task_user" && commands[0]["owner"] as? String == "m2" && commands[0]["title"] as? String == "Write the notes", "one command: \(commands)")
        check(chat.draft.isEmpty && model.hasUnsentDrafts, "the draft is on its way, and still counts as unsent")
        send(["event": "team_tasks", "chat": "team", "tasks": [], "notice": "The list is full."])
        check(chat.draft == "@M2 Write the notes", "a refusal puts it back: \(chat.draft)")
        chat.addTeamTask(title: "Write the notes", detail: "", owner: "m2")
        send(["event": "team_tasks", "chat": "team", "tasks": [["id": "t9", "title": "Write the notes", "owner": "m2", "status": "pending", "updated": stamp(1)] as Row]])
        check(chat.draft.isEmpty && !model.hasUnsentDrafts, "an accepted one is gone from the composer")
        writable = false; chat.draft = "Kept"
        chat.addTeamTask(title: "Kept", detail: "", owner: "")
        check(chat.draft == "Kept", "and one that never left stays"); writable = true
        // On the Tasks board it goes through the board, which has its own refusals.
        send(["event": "tasks_board", "teams": [["chat": "team"]]]); commands = []
        chat.addTeamTask(title: "Kept", detail: "", owner: "m1")
        check(commands.first?["command"] as? String == "task_create" && commands.first?["team"] as? String == "team" && chat.draft.isEmpty, "a board Team's task is the board's: \(commands)")
        send(["event": "tasks_board", "teams": [["chat": "team"]], "request": commands[0]["request"] as! String, "notice": "Not now."])
        check(chat.draft == "Kept" && chat.notice == "Not now.", "refused there, it comes back too: \(chat.draft)")

        // The rail, for a chat no pane shows.
        send(["event": "state", "chat": "other", "busy": true, "status": "Working…", "approval": NSNull()])
        check(model.standing(of: "other") == .working("Working"), "another chat at work")
        send(["event": "team", "chat": "other", "team": team([member("a", "working"), member("b", "queued")])])
        check(model.standing(of: "other") == .working("1 working · 1 waiting"), "and how many of its Team are: \(model.standing(of: "other"))")
        send(["event": "entry", "chat": "other", "entry": question("p", 9)])
        check(model.standing(of: "other") == .asks("Has a question"), "a question asked where nobody looks: \(model.standing(of: "other"))")
        var answered = question("p", 9); var record = answered["question"] as! Row; record["status"] = "answered"; answered["question"] = record
        send(["event": "entry", "chat": "other", "entry": answered]); send(["event": "state", "chat": "other", "busy": false, "status": "Ready", "approval": NSNull()])
        check(model.standing(of: "other") == .idle && model.standing(of: "nobody") == .idle, "answered and over, it is idle: \(model.standing(of: "other"))")
        var moments: [ChatAttention] = []
        model.onAttention = { moments.append($0) }
        send(["event": "entry", "chat": "other", "entry": question("n", 12)])
        check(moments.map(\.kind) == [.question] && moments[0].chat == "other" && moments[0].detail == "Which n?" && moments[0].notify, "the user is told of it: \(moments)")
        model.onAttention = nil
        // The Host's list is the truth of what waits, in any chat.
        func listed(_ open: [String]) {
            send(["event": "chats", "chats": chats.map { $0.merging(["pendingQuestions": $0["id"] as? String == "other" ? open : ["q"]]) { $1 } }])
        }
        listed(["before"])
        check(model.openQuestions(in: "other") == 1 && model.standing(of: "other") == .asks("Has a question") && model.hasBackgroundDaemonWork, "asked before this window opened")
        send(["event": "snapshot", "chat": "other", "id": "other", "entries": [row("late", "assistant", 20, "Later.")], "busy": false, "status": "Ready", "approval": NSNull()])
        check(model.openQuestions(in: "other") == 1, "rows that start after it do not settle it")
        listed([])
        check(model.openQuestions(in: "other") == 0 && model.standing(of: "other") == .idle, "settled out of sight, it is gone")

        // A chat is empty until its rows come, and a new one after that too.
        send(["event": "chats", "chats": chats + ["late", "new"].map { id in chats[0].merging(["id": id]) { $1 } }])
        model.observe(chats: ["team", "late", "new"])
        let late = model.paneModel(for: "late"), fresh = model.paneModel(for: "new")
        check(late.entries.isEmpty && !late.arrived && !fresh.arrived, "an opening chat is no new thread yet")
        var heard = 0; let ear = fresh.objectWillChange.sink { heard += 1 }
        for (id, rows) in [("late", [row("l", "user", 1)]), ("new", [])] {
            send(["event": "snapshot", "chat": id, "id": id, "entries": rows, "transcriptToken": id, "busy": false, "status": "Ready", "approval": NSNull()])
        }
        for _ in 0..<40 where heard == 0 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        ear.cancel()
        check(late.arrived && late.entries.count == 1 && fresh.arrived && fresh.entries.isEmpty && heard > 0, "and is told apart once the Host has answered: \(heard)")
        // Out of every pane its rows are kept until they are out of date.
        model.observe(chats: ["team"])
        check(late.arrived && fresh.arrived, "and is still here if a pane shows it again")
        send(["event": "entry", "chat": "late", "entry": row("l2", "user", 2)])
        send(["event": "state", "chat": "new", "busy": true, "status": "Working"])
        check(late.entries.isEmpty && !late.arrived && !fresh.arrived, "unless it has moved on, when the Host sends it afresh: \(late.arrived), \(fresh.arrived)")
        send(["event": "state", "chat": "new", "busy": false, "status": "Ready"])

        // The keys are the focused pane's, in Lanes as in Code, from the click
        // on: the Host has still to open that chat.
        model.setPaneFocus("other")
        check(model.selectedID == "team" && !chat.hasPaneFocus && model.paneModel(for: "other").hasPaneFocus, "the pane with the focus has the keys, whichever chat is open")
        model.setPaneFocus("team")
        check(chat.hasPaneFocus, "and gives them back")
        // Typing publishes nothing, so the other composer catches up when it shows.
        var told = 0; let watch = chat.objectWillChange.sink { told += 1 }
        model.resyncComposers(); watch.cancel()
        check(told == 1, "the chat's own composer is told once: \(told)")

        send(["event": "state", "chat": "team", "busy": false, "status": "Stopped", "approval": NSNull()])
        check(chat.runStopped && !chat.laneSource.busy, "a stopped run says so in the Host's word")
        send(["event": "state", "chat": "team", "busy": true, "status": "Working…", "approval": NSNull()])
        check(!chat.runStopped, "until the next one")
    }
}
'''


def record(folder: Path):
    """A Panel run through the real Host with scripted models: its events up to
    where both members are held up on the user, then the rest."""
    def says(text, turn):
        return {**turn, "content": [{"type": "text", "text": text}, *turn["content"]]}

    def plan(*states):
        return {"todos": [{"id": str(index), "content": f"Step {index}", "status": state} for index, state in enumerate(states)]}
    sun = {"questions": [{"id": "sun", "header": "Sun", "question": "Which sun?", "options": [{"label": "The sky file"}, {"label": "The level"}]}]}
    scripts = {
        "Opus": [says("Split in two.", call("panel_dispatch", {"member": "Sol", "task": "Read the sun", "brief": "Once, at load."}, "first")),
                 call("panel_dispatch", {"member": "Kimi", "task": "Check the importer", "brief": "Rotation order."}, "second"),
                 call("team_status", {"state": "waiting", "member_ids": ["Sol", "Kimi"], "next_step": "Combine them"}, "wait"), response("The sun is right.")],
        "Sol": [call("todo_write", plan("completed", "in_progress"), "plan"), call("request_user_input", sun, "ask"),
                call("todo_write", plan("completed", "completed"), "done"), response("Read from the sky file.")],
        "Kimi": [call("run_shell", {"command": "ls"}, "shell"), response("The order is right.")]}

    class Scripted(FakeTransport):
        def stream(self, payload, cancel, delta):
            speaker = next(name for name in scripts if f"Your member name: {name}\n" in payload["system"])
            turn = copy.deepcopy(scripts[speaker].pop(0))
            for block in turn["content"]:
                if block["type"] == "text": delta(block["text"])
            return turn

    root, events = folder.resolve(), []
    (root / "project").mkdir()

    def client():
        transport = Scripted([]); transport.root = root
        return transport

    def until(check, what):
        end = time.monotonic() + 15
        while not check() and time.monotonic() < end: time.sleep(.01)
        if not check(): raise AssertionError(f"the recorded run never reached {what}: {[event.get('event') for event in events[-8:]]}")
    host = ChatHost(ChatStore(root, lock=False), FakeTransport([]), lambda event: events.append(copy.deepcopy(event)), child_factory=client)
    try:
        host.models = FakeTransport([]).catalogue()
        host.handle({"command": "create", "choice": host.models[0]["id"], "workspace": str(root / "project")})
        chat = host.view_id
        host.handle({"command": "configure_team", "chat": chat, "id": chat, "enabled": True, "request": "roster", "execution": {"mode": "task", "structure": "panel"},
                     "members": [{"choice": host.models[0]["id"], "name": name, "effort": "", "responsibility": "", "rank": "member" if index else "boss"}
                                 for index, name in enumerate(scripts)]})
        service = host.session(chat)

        def asked():
            return next((row["question"] for row in service.chat["entries"] if (row.get("question") or {}).get("status") == "pending"), None)

        def waiting():
            return service.chat["team"]["members"][0]["status"] == "waiting"
        host.handle({"command": "send", "chat": chat, "id": chat, "request": "go", "text": "Get the sun right."})
        until(lambda: asked() and service.approval and waiting(), "a question and an approval")
        # The last state events are written just after what they report.
        time.sleep(.2)
        held, question, approval = len(events), asked(), service.approval["id"]
        host.handle({"command": "answer_question", "chat": chat, "question_id": question["id"], "answers": {"sun": ["The sky file"]}})
        host.handle({"command": "approve", "chat": chat, "id": approval, "allow": True})
        until(lambda: not service.busy, "its end")
        time.sleep(.2)
        for name, rows in (("held.jsonl", events[:held]), ("over.jsonl", events[held:])):
            (root / name).write_text("".join(json.dumps(row) + "\n" for row in rows))
    finally:
        host.shutdown()


@unittest.skipUnless(platform.system() == "Darwin", "Lanes requires the macOS SDK")
class LanesModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory(); cls.addClassCleanup(directory.cleanup)
        root = Path(directory.name)
        approval = "extension ChatApproval {" + between(read("ChatTasksBoard.swift"), "extension ChatApproval {", "\n}\n") + "\n}\n"
        (root / "Stubs.swift").write_text(STUBS + approval)
        (root / "Cases.swift").write_text(CASES)
        cls.binary = root / "chat-lanes-tests"
        compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
            "-target", platform.machine() + "-apple-macosx14.0", "-module-cache-path", str(root / "cache"),
            str(root / "Stubs.swift"), *(str(SOURCE / (name + ".swift")) for name in FILES), str(root / "Cases.swift"),
            "-framework", "AppKit", "-framework", "SwiftUI", "-framework", "PDFKit", "-o", str(cls.binary)],
            capture_output=True, text=True, timeout=300)
        if compiled.returncode: raise AssertionError(compiled.stderr)

    def cases(self, *arguments):
        ran = subprocess.run([str(self.binary), *arguments], capture_output=True, text=True, timeout=60)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertIn("LANES_OK", ran.stdout)

    def test_what_lanes_say_and_where_they_stand(self):
        self.cases()

    def test_a_run_from_the_real_host_reads_as_its_lanes(self):
        with tempfile.TemporaryDirectory() as directory:
            record(Path(directory))
            self.cases(str(Path(directory).resolve()))


if __name__ == "__main__":
    unittest.main()
