"""Run the actual Swift ChatModel against a fake JSONL worker on macOS."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


class GatewayReadyCallbackTests(unittest.TestCase):
    """The gateway's Ready callback starts Chat, and Chat's start calls
    startGateway. Only the transition to Ready may fire it, or each start
    schedules the next and the worker is flooded with refreshes."""

    def test_only_the_transition_to_ready_starts_chat(self):
        bridge = (Path(__file__).with_name("MistralBridge.swift")).read_text()
        start = bridge.split("func startGateway() async throws {", 1)[1].split("\n    func ", 1)[0]
        self.assertNotIn("onGatewayStarted", start)
        self.assertIn("if running { return }", start)
        consume = bridge.split("func consumeOutput(_ data: Data) {", 1)[1].split("\n    func ", 1)[0]
        self.assertIn("let announced = running", consume)
        self.assertIn("if !announced { onGatewayStarted?() }", consume)
        self.assertEqual(bridge.count("onGatewayStarted?()"), 1)


class ChatAttentionWiringTests(unittest.TestCase):
    """A chat's attention moments reach the notifier, which the user can
    turn off, and coming back to Chat marks the chat in front read."""

    def test_the_notifier_is_wired_and_has_its_setting(self):
        source = Path(__file__).parent
        bridge = (source / "MistralBridge.swift").read_text()
        self.assertIn("chatModel.onAttention = { ChatNotifications.shared.post($0) }", bridge)
        # Chat is in front when the app is active, its window in view and on
        # the Code half; each of the three coming true marks the chat read.
        # A chat shown in Code or in Lanes has been seen.
        self.assertIn("chatModel.markFrontChatRead()", bridge.split("if tab.showsChat {", 1)[1].split("\n        }\n", 1)[0])
        became_active = bridge.split("func applicationDidBecomeActive(_ notification: Notification) {", 1)[1].split("\n    }", 1)[0]
        self.assertIn("chatModel?.markFrontChatRead()", became_active)
        self.assertIn("func windowDidChangeOcclusionState(_ notification: Notification) { chatModel?.markFrontChatRead() }", bridge)
        self.assertIn('static let defaultsKey = "chatNotifications"', (source / "ChatNotifications.swift").read_text())
        self.assertIn('Toggle("Notify when a chat finishes or needs you", isOn: $notifications)', (source / "ChatSettings.swift").read_text())


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Swift/AppKit state test needs macOS")
class ChatModelStateTests(unittest.TestCase):
    def test_drafts_acknowledgements_approval_and_split_transport(self):
        stubs = r'''
import AppKit
import SwiftUI
final class ChatTranscriptDisclosures {}
struct ProviderPresentation: Decodable { var accent: String; var runtimeProvider: String; var displayProvider: String; var color: Color { .blue } }
enum HubTheme {
    enum Semantic {
        static let ink = Color.primary; static let secondaryInk = Color.secondary; static let selection = Color.gray
        static let raisedSurface = Color.gray; static let approvalManual = Color.blue; static let approvalYolo = Color.red
    }
    enum Typography { static let detail = Font.system(size: 11) }
    enum Radius { static let row: CGFloat = 6 }
}
struct ProviderMark: View { var presentation: ProviderPresentation; var size: CGFloat; var body: some View { Text("provider") } }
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
@MainActor final class BridgeModel {
    var python: String? = nil
    var helper = URL(fileURLWithPath: "/unused/gateway.py")
    var workerEnvironment: [String: String] = [:]
    func startGateway() async throws {}
}
'''
        cases = r'''
import AppKit
import SwiftUI
import Combine
@main struct Cases {
    @MainActor static func main() async throws {
        var commands: [[String: Any]] = []
        let decoder = JSONDecoder()
        let timed = try decoder.decode(ChatEntry.self, from: Data(#"{"id":"timed","kind":"assistant","text":"Hi","route":"test","isError":false,"changedFiles":[],"time":1791763020.5}"#.utf8))
        let legacy = try decoder.decode(ChatEntry.self, from: Data(#"{"id":"legacy","kind":"assistant","text":"Hi","route":"test","isError":false,"changedFiles":[]}"#.utf8))
        precondition(timed.time == 1791763020.5 && legacy.time == nil, "Recorded/legacy time decoding")
        var clock: TimeInterval = 100
        var writable = true
        let preferencesID = "ProviderHub.ChatSearchTests." + UUID().uuidString
        let preferences = UserDefaults(suiteName: preferencesID)!
        defer { preferences.removePersistentDomain(forName: preferencesID) }
        let model = ChatModel(sendCommand: { commands.append($0); return writable }, uptime: { clock }, preferences: preferences)
        let diagnostics = ChatWorkerDiagnostics()
        diagnostics.append(Data(repeating: 120, count: 100_000))
        diagnostics.append(Data("\nstartup traceback".utf8))
        precondition(diagnostics.text.utf8.count <= 8192 && diagnostics.text.hasSuffix("startup traceback"), "stderr must have a bounded diagnostic tail")
        let workerFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workerFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workerFolder) }
        let worker = workerFolder.appendingPathComponent("chat_runtime.py")
        let bridge = BridgeModel()
        bridge.python = "/usr/bin/python3"
        bridge.helper = workerFolder.appendingPathComponent("gateway.py")
        let startup = ChatModel(bridge: bridge)
        func awaitConnection(_ condition: () -> Bool) async throws {
            for _ in 0..<250 {
                if condition() { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            preconditionFailure("worker connection did not settle")
        }
        try "import sys, time\nprint('ImportError: missing startup module', file=sys.stderr, flush=True)\ntime.sleep(.1)\nsys.exit(7)\n".write(to: worker, atomically: true, encoding: .utf8)
        await startup.start()
        try await awaitConnection { !startup.connectionError.isEmpty }
        precondition(!startup.connected && startup.connectionError.contains("status 7") && startup.connectionError.contains("missing startup module"), "worker exit must expose stderr and exit status")
        try "import json, time\nprint(json.dumps({'event':'error','message':'Saved chat could not be opened'}), flush=True)\ntime.sleep(.15)\n".write(to: worker, atomically: true, encoding: .utf8)
        await startup.start()
        try await awaitConnection { startup.connectionError.contains("Retry the connection") }
        precondition(startup.connectionError.contains("Saved chat could not be opened"), "termination must preserve the worker's startup error")
        try "import json, sys\nprint(json.dumps({'event':'ready'}), flush=True)\nfor line in sys.stdin:\n if 'shutdown' in line: break\n".write(to: worker, atomically: true, encoding: .utf8)
        await startup.start()
        try await awaitConnection { startup.connected }
        precondition(startup.connectionError.isEmpty, "successful retry must clear the connection failure")
        startup.shutdown()
        let stalled = ChatModel(bridge: bridge, startupTimeoutSeconds: 0.5)
        try "import time\ntime.sleep(10)\n".write(to: worker, atomically: true, encoding: .utf8)
        await stalled.start()
        try await awaitConnection { !stalled.connectionError.isEmpty }
        precondition(!stalled.connected && stalled.connectionError.contains("did not become ready"), "a stalled worker must stop Connecting at the deadline")
        try "import json, sys\nprint(json.dumps({'event':'ready'}), flush=True)\nfor line in sys.stdin:\n if 'shutdown' in line: break\n".write(to: worker, atomically: true, encoding: .utf8)
        await stalled.start()
        try await awaitConnection { stalled.connected }
        precondition(stalled.connectionError.isEmpty && stalled.notice.isEmpty, "retry after timeout must clear the stale error")
        stalled.shutdown()
        try "import json, time\nprint(json.dumps({'event':'error','message':'Startup failed before exit'}), flush=True)\ntime.sleep(10)\n".write(to: worker, atomically: true, encoding: .utf8)
        await startup.start()
        try await awaitConnection { startup.connectionError.contains("Startup failed before exit") }
        try "import json, sys\nprint(json.dumps({'event':'ready'}), flush=True)\nfor line in sys.stdin:\n if 'shutdown' in line: break\n".write(to: worker, atomically: true, encoding: .utf8)
        await startup.start()
        try await awaitConnection { startup.connected }
        precondition(startup.connectionError.isEmpty, "retry must replace a failed worker that has not exited yet")
        startup.shutdown()
        // A slow pipe must not prevent this main-actor task from releasing
        // the reader. The worker opens its own gate only to fail the old,
        // blocking implementation without hanging the test indefinitely.
        let gate = workerFolder.appendingPathComponent("read-now")
        let outputLog = workerFolder.appendingPathComponent("received.json")
        try #"""
        import json, os, pathlib, sys, time
        root = pathlib.Path(__file__).parent
        print(json.dumps({"event":"ready"}), flush=True)
        deadline = time.monotonic() + 5
        while not (root/"read-now").exists() and time.monotonic() < deadline: time.sleep(.01)
        starved = not (root/"read-now").exists()
        commands = []
        for line in sys.stdin:
            cmd = json.loads(line)
            kind = cmd["command"]
            if kind == "send":
                assert cmd["text"] == "payload ↗\n" * 180000
                commands.append("send")
            elif commands: commands.append(kind)
            if kind == "shutdown": break
        (root/"received.tmp").write_text(json.dumps({"starved":starved, "commands":commands}))
        os.replace(root/"received.tmp", root/"received.json")
        """#.write(to: worker, atomically: true, encoding: .utf8)
        let slow = ChatModel(bridge: bridge)
        func prepareDraft(_ target: ChatModel) throws {
            let route: [String: Any] = ["id": "test/a|account", "route": "test/a", "provider": "test", "label": "Test",
                                        "account": "account", "accountLabel": "Test", "scope": "fixture", "efforts": [], "supportsTools": true]
            target.models = [try decoder.decode(ChatRoute.self, from: JSONSerialization.data(withJSONObject: route))]
            target.chats = [ChatSummary(id: "outbound", title: "Outbound", updated: "", route: "test/a", account: "account",
                                        workspace: workerFolder.path, effort: "")]
            target.selectedID = "outbound"
            target.draft = String(repeating: "payload ↗\n", count: 180_000)
        }
        await slow.start(); try await awaitConnection { slow.connected }
        try prepareDraft(slow)
        slow.send(); slow.refresh(); slow.shutdown()
        try Data().write(to: gate)
        try await awaitConnection { FileManager.default.fileExists(atPath: outputLog.path) }
        let received = try JSONSerialization.jsonObject(with: Data(contentsOf: outputLog)) as! [String: Any]
        precondition(received["starved"] as? Bool == false, "the UI actor was blocked by a full worker pipe")
        precondition(received["commands"] as? [String] == ["send", "refresh", "shutdown"], "JSON frames must drain in submission order before EOF")

        // Closing the worker's read end while the process still lives must
        // restore the unacknowledged draft once and allow a fresh connection.
        try #"""
        import json, os, pathlib, time
        root = pathlib.Path(__file__).parent
        print(json.dumps({"event":"ready"}), flush=True)
        while not (root/"close-reader").exists(): time.sleep(.01)
        os.close(0)
        (root/"closed-reader").touch()
        time.sleep(15)
        """#.write(to: worker, atomically: true, encoding: .utf8)
        let broken = ChatModel(bridge: bridge)
        await broken.start(); try await awaitConnection { broken.connected }
        try prepareDraft(broken)
        let original = broken.draft
        try Data().write(to: workerFolder.appendingPathComponent("close-reader"))
        try await awaitConnection { FileManager.default.fileExists(atPath: workerFolder.appendingPathComponent("closed-reader").path) }
        broken.send()
        try await awaitConnection { !broken.connected && !broken.connectionError.isEmpty }
        precondition(broken.draft == original, "a failed write must restore the complete prompt exactly once")
        try "import json, sys\nprint(json.dumps({'event':'ready'}), flush=True)\nfor line in sys.stdin:\n if 'shutdown' in line: break\n".write(to: worker, atomically: true, encoding: .utf8)
        await broken.start(); try await awaitConnection { broken.connected }
        precondition(broken.draft == original && broken.connectionError.isEmpty, "reattaching must preserve the unsent draft")
        broken.shutdown()

        // A replacement attachment gets a new pipe. Even if the old writer
        // was still draining, its queued send cannot turn up in the new one.
        let replaced = ChatModel(bridge: bridge)
        try "import json, time\nprint(json.dumps({'event':'ready'}), flush=True)\ntime.sleep(30)\n".write(to: worker, atomically: true, encoding: .utf8)
        await replaced.start(); try await awaitConnection { replaced.connected }
        try prepareDraft(replaced)
        let replacingDraft = replaced.draft
        replaced.send(); replaced.shutdown()
        try #"""
        import json, pathlib, sys
        root = pathlib.Path(__file__).parent
        print(json.dumps({"event":"ready"}), flush=True)
        seen = []
        for line in sys.stdin:
            kind = json.loads(line)["command"]; seen.append(kind)
            if kind == "shutdown": break
        (root/"replacement.json").write_text(json.dumps(seen))
        """#.write(to: worker, atomically: true, encoding: .utf8)
        await replaced.start(); try await awaitConnection { replaced.connected }
        precondition(replaced.draft == replacingDraft && !replaced.busy, "abandoning a blocked attachment must recover pending input")
        replaced.shutdown()
        let replacementLog = workerFolder.appendingPathComponent("replacement.json")
        try await awaitConnection { FileManager.default.fileExists(atPath: replacementLog.path) }
        let newCommands = try JSONSerialization.jsonObject(with: Data(contentsOf: replacementLog)) as! [String]
        precondition(!newCommands.contains("send") && newCommands.last == "shutdown", "old commands crossed a connection boundary")

        func send(_ original: [String: Any]) throws {
            var event = original
            if ["state", "error", "rejected", "approval"].contains(event["event"] as? String ?? ""), event["chat"] == nil {
                event["chat"] = model.selectedID
            }
            if var row = event["entry"] as? [String: Any], row["kind"] as? String == "user", row["clientRequest"] == nil,
               let command = commands.last(where: { $0["chat"] as? String == event["chat"] as? String && $0["text"] as? String == row["text"] as? String }) {
                row["clientRequest"] = command["request"]; event["entry"] = row
            }
            model.consume(try JSONSerialization.data(withJSONObject: event) + Data([10]))
        }
        func check(_ yes: Bool, _ text: String) { if !yes { fatalError(text) } }
        var railCommands: [[String: Any]] = []
        let railModel = ChatModel(sendCommand: { railCommands.append($0); return true }, preferences: preferences)
        railModel.select("qa")
        check(railCommands.last?["id"] as? String == "qa" && railCommands.last?["chat"] as? String == "qa",
              "rail selection must retain the chat identity independently of section-specific view IDs")
        check(!model.hasActiveWork && !model.hasUnsentDrafts, "Idle Chat blocked an update")
        model.sideChat = ChatSide(id: "side", route: "test", account: "", label: "Side", effort: "", status: "working", busy: true, entries: [])
        check(model.hasActiveWork, "Update ignored active Side Chat")
        model.sideChat?.busy = false
        check(!model.hasActiveWork, "Completed Side Chat still blocked restart")
        model.agents = [ChatAgent(id: "agent", route: "test", account: "", label: "Agent", task: "Task", status: "approval", entries: [], changedFiles: [])]
        check(model.hasActiveWork, "Update ignored delegated task awaiting approval")
        model.agents[0].status = "done"
        check(!model.hasActiveWork, "Completed delegated task blocked restart")
        model.branchBusy = true; check(model.hasActiveWork, "Update ignored branch operation"); model.branchBusy = false
        model.teamRequest = "team"; check(model.hasActiveWork, "Update ignored Team setup"); model.teamRequest = nil
        model.sideOpening = true; check(model.hasActiveWork, "Update ignored Side Chat startup"); model.sideOpening = false
        model.sideDraft = "Unsent side message"; check(model.hasUnsentDrafts, "Update lost Side Chat draft"); model.sideDraft = ""
        model.selectedID = "other"; model.sideDraft = "Saved side draft"; model.selectedID = nil
        check(model.hasUnsentDrafts, "Update lost another chat's Side Chat draft")
        model.selectedID = "other"; model.sideDraft = ""; model.selectedID = nil; model.agents = []; model.sideChat = nil
        check(!model.hasActiveWork && !model.hasUnsentDrafts, "Cleared work still blocked restart")
        let route: [String: Any] = ["id":"ollama/test|", "route":"ollama/test", "label":"Test", "provider":"Ollama",
            "account":"", "accountLabel":"Default", "scope":"scope", "efforts":["low","high"], "context":100000, "supportsTools":true]
        func summary(_ id: String) -> [String: Any] {
            ["id":id, "title":id, "updated":"today", "route":"ollama/test", "account":"", "workspace":"/tmp", "effort":""]
        }
        try send(["event":"catalogue", "models":[route], "folders":["/tmp"]])
        try send(["event":"chats", "chats":[summary("A"),summary("B")]])
        try send(["event":"ready"])
        check(model.workspaceProjects.isEmpty, "catalogue without projects must leave projects empty")
        try send(["event":"catalogue", "models":[route], "folders":["/tmp", "/var/tmp/proj"], "projects":["/var/tmp/proj": ["/tmp/shared"]]])
        check(model.workspaceProjects["/var/tmp/proj"] == ["/tmp/shared"], "catalogue projects payload not decoded")
        let projID = ChatWorkspaceGroup.identity("/var/tmp/proj")
        let sharedID = ChatWorkspaceGroup.identity("/tmp/shared")
        let plainID = ChatWorkspaceGroup.identity("/tmp")
        func railChat(_ id: String, _ updated: String, workspace: String) -> ChatSummary {
            ChatSummary(id: id, title: id, updated: updated, route: "ollama/test", account: "", workspace: workspace, effort: "", approvalMode: nil, scope: nil)
        }
        let railChats = [
            railChat("r1", "2026-10-09T12:00:00Z", workspace: "/var/tmp/proj"),
            railChat("r2", "2026-10-10T09:00:00Z", workspace: "/tmp"),
            railChat("r3", "2026-10-10T10:00:00Z", workspace: "/var/tmp/proj"),
            railChat("r4", "2026-10-08T08:00:00Z", workspace: "/tmp/other"),
        ]
        let sections = ChatWorkspaceGroup.rail(chats: railChats, folders: ["/tmp", "/var/tmp/proj"], projects: model.workspaceProjects)
        check(sections.projects.map(\.id) == [projID] && sections.projects[0].secondaries == [sharedID],
              "project promotion or its secondaries lost")
        check(sections.groups.map(\.id) == [projID, plainID, ChatWorkspaceGroup.identity("/tmp/other")], "unified groups lost a workspace")
        check(sections.recents.map(\.id) == ["r3", "r2", "r1", "r4"], "recents not newest-first across workspaces")
        // The rail follows the user's last message. A reply saving later moves
        // `updated` but not the row; chats without the field use `updated`.
        var replied = railChats
        replied[1].updated = "2026-10-12T09:00:00Z"
        replied[1].lastUserMessage = "2026-10-10T09:00:00Z"
        replied[2].lastUserMessage = "2026-10-10T10:00:00Z"
        let repliedRail = ChatWorkspaceGroup.rail(chats: replied, folders: ["/tmp", "/var/tmp/proj"], projects: model.workspaceProjects)
        check(repliedRail.recents.map(\.id) == ["r3", "r2", "r1", "r4"], "a later reply moved its chat up the rail")
        // A row's age counts from the same time, so ages read in rail order.
        let railClock = ISO8601DateFormatter().date(from: "2026-10-12T10:00:00Z")!
        check(repliedRail.recents.map { ChatRailTime.short($0.listOrder, now: railClock) ?? "" } == ["2d", "2d", "2d", "4d"]
              && replied[1].listOrder == "2026-10-10T09:00:00Z", "a row's age did not count from the user's last message")
        replied[0].lastUserMessage = "2026-10-12T10:00:00Z"
        let messagedRail = ChatWorkspaceGroup.rail(chats: replied, folders: ["/tmp", "/var/tmp/proj"], projects: model.workspaceProjects)
        check(messagedRail.recents.map(\.id) == ["r1", "r3", "r2", "r4"] && messagedRail.projects[0].chats.map(\.id) == ["r1", "r3"],
              "a new message did not move its chat to the top")
        let demoted = ChatWorkspaceGroup.rail(chats: railChats, folders: ["/tmp", "/var/tmp/proj"], projects: [:])
        check(demoted.projects.isEmpty && demoted.workspaces.map(\.id).contains(projID),
              "disconnecting every folder must demote the project")
        let projectID = "providerhub:project:0123456789abcdef0123456789abcdef"
        try send(["event":"catalogue", "models":[route], "folders":["/tmp", "/var/tmp/proj"],
                  "namedProjects":[["id":projectID, "name":"Docs and app", "folders":["/var/tmp/proj", "/tmp/shared"]]]])
        check(model.project(projectID)?.primary == "/var/tmp/proj", "named project catalogue lost its primary folder")
        var namedChat = railChat("named", "2026-10-11T12:00:00Z", workspace: "/var/tmp/proj")
        namedChat.projectID = projectID
        let namedRail = ChatWorkspaceGroup.rail(chats: railChats + [namedChat], folders: ["/var/tmp/proj"], namedProjects: model.namedProjects)
        check(namedRail.projects.first?.name == "Docs and app" && namedRail.projects.first?.chats.map(\.id) == ["named"],
              "named project must have its own rail group and chat")
        check(namedRail.workspaces.first?.chats.map(\.id) == ["r3", "r1"], "plain primary chats must remain grouped by folder")
        let singleProject = ChatProject(id: projectID, name: "Docs", folders: ["/var/tmp/proj"])
        let singleRail = ChatWorkspaceGroup.rail(chats: [namedChat], folders: [], namedProjects: [singleProject])
        check(singleRail.projects.isEmpty && singleRail.workspaces.first?.id == projectID, "single-folder project lost its identity")
        railModel.selectedID = "other"
        var projectNotice: String?
        railModel.updateProject(namedRail.groups[0], name: "Docs", folders: singleProject.folders) { projectNotice = $0 }
        let edit = railCommands.last!
        check(edit["command"] as? String == "update_project" && edit["project"] as? String == projectID && edit["chat"] == nil,
              "project edit followed the selected chat")
        railModel.consume(try JSONSerialization.data(withJSONObject: ["event":"project_changed", "request":edit["request"]!, "notice":"Busy"]) + Data([10]))
        check(projectNotice == "Busy" && railModel.selectedID == "other", "project refusal or selection lost")
        let many = (0..<14).map { n in
            railChat("c\(n)", String(format: "2026-10-%02dT%02d:00:00Z", n + 1, n), workspace: "/tmp")
        }
        let capped = ChatWorkspaceGroup.rail(chats: many, folders: [])
        check(capped.recents.count == 10 && capped.recents.first?.id == "c13" && capped.recents.last?.id == "c4",
              "recents not capped at the ten newest chats")
        var scheduledChats = many
        scheduledChats[0].scheduledCount = 1; scheduledChats[0].scheduledNext = 100
        scheduledChats[8].scheduledCount = 2; scheduledChats[8].scheduledNext = 200
        scheduledChats[13].scheduledCount = 1
        scheduledChats[5].scheduledCount = 1; scheduledChats[5].scheduledAfter = 1
        let scheduledRail = ChatWorkspaceGroup.rail(chats: scheduledChats, folders: [])
        check(scheduledRail.scheduled.map(\.id) == ["c0", "c8", "c5", "c13"],
              "Scheduled should include older chats, list chats waiting on work after timed ones, and put failed-only chats last")
        check(scheduledRail.recents.map(\.id) == capped.recents.map(\.id) && scheduledRail.workspaces[0].chats.count == many.count,
              "Scheduled membership must leave both other placements intact")

        var scheduleCommands: [[String: Any]] = []
        let scheduleModel = ChatModel(sendCommand: { scheduleCommands.append($0); return true }, preferences: preferences)
        scheduleModel.connected = true
        scheduleModel.selectedID = "A"
        scheduleModel.draft = "Foreground draft"
        func scheduleEvent(_ event: [String: Any]) throws {
            scheduleModel.consume(try JSONSerialization.data(withJSONObject: event) + Data([10]))
        }
        scheduleModel.refreshSchedule(in: "B")
        let loadRequest = scheduleCommands.last?["request"] as? String
        check(loadRequest != nil && scheduleCommands.last?["command"] as? String == "schedule_list" &&
              scheduleCommands.last?["chat"] as? String == "B" && scheduleModel.selectedID == "A",
              "The rail clock must ask for the row's schedule without selecting it")
        let message: [String: Any] = ["id": "later", "text": "Background message", "due": 200.0, "state": "scheduled",
                                      "reason": "", "attachments": [[String: Any]]()]
        try scheduleEvent(["event": "scheduled", "chat": "B", "request": loadRequest!, "scheduled": [message]])
        let backgroundSchedule = scheduleModel.scheduleState(in: "B")
        check(backgroundSchedule.request == nil && backgroundSchedule.messages.map(\.id) == ["later"] && scheduleModel.scheduled.isEmpty,
              "A sidebar response must settle its own request and leave the foreground schedule alone")
        scheduleModel.reschedule(backgroundSchedule.messages[0], at: Date(timeIntervalSince1970: 300), in: "B")
        check(scheduleCommands.last?["command"] as? String == "schedule_edit" && scheduleCommands.last?["chat"] as? String == "B",
              "Changing time must target the row's chat")
        let changeRequest = scheduleCommands.last?["request"] as! String
        try scheduleEvent(["event": "scheduled", "chat": "B", "request": changeRequest, "notice": "Choose a later time.", "scheduled": [message]])
        check(scheduleModel.scheduleState(in: "B").notice == "Choose a later time." && scheduleModel.notice.isEmpty,
              "An off-screen schedule refusal belongs to the sidebar popover")
        check(scheduleModel.editScheduled(backgroundSchedule.messages[0], in: "B") && scheduleModel.draft == "Foreground draft" &&
              scheduleModel.paneModel(for: "B").draft == "Background message" && scheduleCommands.last?["chat"] as? String == "B",
              "Edit must restore only the target chat's draft and cancel its scheduled copy")
        // A row's age: short, and never a ticking count while a chat works.
        let railNow = Date(timeIntervalSince1970: 1_800_000_000)
        func age(_ seconds: Double) -> String { ChatRailTime.short(railNow.addingTimeInterval(-seconds), now: railNow) }
        check([age(-20), age(59), age(60), age(3599), age(3600), age(86_399), age(86_400), age(6 * 86_400), age(7 * 86_400), age(29 * 86_400)]
              == ["now", "now", "1m", "59m", "1h", "23h", "1d", "6d", "1w", "4w"], "rail ages are not now, m, h, d, w")
        check(ChatRailTime.short("2026-10-09T12:00:00.250Z", now: railNow) != nil && ChatRailTime.short("yesterday") == nil,
              "rail timestamps must parse with fractional seconds and refuse anything else")
        try send(["event":"catalogue", "models":[route], "folders":["/tmp"]])
        check(model.webSearchEnabled && commands.last?["webSearch"] as? Bool == true, "search must default on and sync at connection")
        model.setWebSearchEnabled(false)
        check(!model.webSearchEnabled && commands.last?["webSearch"] as? Bool == false, "search toggle was not sent")
        let reopened = ChatModel(sendCommand: { commands.append($0); return true }, preferences: preferences)
        check(!reopened.webSearchEnabled, "disabled search did not survive reopening")
        reopened.consume(try JSONSerialization.data(withJSONObject: ["event":"ready"]) + Data([10]))
        check(commands.last?["webSearch"] as? Bool == false, "reconnection did not restore saved search setting")
        let remotePrefsID = "ProviderHub.ChatRemoteTests." + UUID().uuidString
        let remotePrefs = UserDefaults(suiteName: remotePrefsID)!
        defer { remotePrefs.removePersistentDomain(forName: remotePrefsID) }
        var remoteCmds: [[String: Any]] = []
        remotePrefs.set("100.80.90.100", forKey: "chatRemoteHost")
        let remoteModel = ChatModel(sendCommand: { remoteCmds.append($0); return true }, preferences: remotePrefs)
        remoteModel.consume(try JSONSerialization.data(withJSONObject: ["event":"ready"]) + Data([10]))
        check(remoteCmds.contains { $0["command"] as? String == "remote_start" && $0["hosts"] as? [String] == ["100.80.90.100"] },
              "remote access not auto-enabled on gateway ready with configured host")
        remoteModel.stopRemote()
        check(remotePrefs.bool(forKey: "chatRemoteDisabled") == true, "stopRemote did not mark remote disabled")
        var disabledCmds: [[String: Any]] = []
        let disabledModel = ChatModel(sendCommand: { disabledCmds.append($0); return true }, preferences: remotePrefs)
        disabledModel.consume(try JSONSerialization.data(withJSONObject: ["event":"ready"]) + Data([10]))
        check(!disabledCmds.contains { $0["command"] as? String == "remote_start" },
              "disabled remote must not auto-start on ready")
        disabledModel.startRemote(hosts: ["100.80.90.100", "192.168.0.147"])
        check(remotePrefs.bool(forKey: "chatRemoteDisabled") == false, "startRemote did not clear remote disabled")
        check(disabledCmds.last?["hosts"] as? [String] == ["100.80.90.100", "192.168.0.147"], "remote_start did not carry every chosen address")
        check(remotePrefs.stringArray(forKey: "chatRemoteHosts") == ["100.80.90.100", "192.168.0.147"] && remotePrefs.string(forKey: "chatRemoteHost") == nil,
              "the chosen addresses did not replace the single saved address")
        // The listener lives in the worker. A start before ready is left to the
        // ready event, a listening worker is not asked again, and once that
        // worker is gone its replacement reopens remote access even though the
        // last status this window saw said it was listening.
        var restartCmds: [[String: Any]] = []
        let restartModel = ChatModel(sendCommand: { restartCmds.append($0); return true }, preferences: remotePrefs)
        func remoteStarts() -> Int { restartCmds.filter { $0["command"] as? String == "remote_start" }.count }
        restartModel.autoStartRemoteIfConfigured()
        check(remoteStarts() == 0, "remote access started before the worker was ready")
        restartModel.consume(try JSONSerialization.data(withJSONObject: ["event":"ready"]) + Data([10]))
        check(remoteStarts() == 1, "remote access did not start once on ready")
        restartModel.consume(try JSONSerialization.data(withJSONObject: ["event":"remote", "status": ["listening": true]]) + Data([10]))
        restartModel.autoStartRemoteIfConfigured()
        check(remoteStarts() == 1, "a listening worker was asked to listen again")
        restartModel.disconnected("Chat disconnected.")
        check(restartModel.remoteStatus.isEmpty, "a gone worker's listener status survived")
        restartModel.consume(try JSONSerialization.data(withJSONObject: ["event":"ready"]) + Data([10]))
        check(remoteStarts() == 2, "the replacement worker did not reopen remote access")
        model.setWebSearchEnabled(true)
        try send(["event":"selected", "id":"A", "entries":[]])
        check(model.approvalMode == "manual", "old summaries must default to Manual")
        model.setApprovalMode("accept_edits")
        check(commands.last?["approvalMode"] as? String == "accept_edits", "permission selection not sent to worker")
        model.draft = "A's unsent draft"
        model.select("B")
        check(model.selectedID == "A" && model.draft == "A's unsent draft", "selection must wait for worker acknowledgement")
        try send(["event":"selected", "id":"B", "entries":[]])
        model.draft = "B's unsent draft"
        model.select("A")
        try send(["event":"selected", "id":"A", "entries":[]])
        check(model.draft == "A's unsent draft", "A draft lost across selection")
        model.select("B"); try send(["event":"selected", "id":"B", "entries":[]])
        check(model.draft == "B's unsent draft", "B draft lost across selection")
        model.send()
        check(model.busy && model.draft.isEmpty && model.hasActiveWork, "send did not begin or update ignored the turn")
        try send(["event":"error", "message":"rejected before acceptance"])
        check(model.draft == "B's unsent draft" && !model.busy, "rejected send lost submitted text")
        model.send()
        let accepted: [String: Any] = ["id":"user-1", "kind":"user", "text":"B's unsent draft", "route":"ollama/test", "isError":false, "changedFiles":[]]
        try send(["event":"entry", "chat":"B", "entry":accepted])
        try send(["event":"error", "message":"provider failed after acceptance"])
        check(model.draft.isEmpty && model.entries.count == 1, "accepted send should not reappear as duplicate draft")
        model.draft = String(repeating:"x", count:100001); model.send()
        try send(["event":"error", "message":"message too long"])
        check(model.draft.count == 100001, "large rejected paste lost")
        model.draft = ""
        try send(["event":"approval", "approval":["id":"approve-1", "summary":"Run echo ok", "workspace":"/tmp"]])
        model.decideApproval(allow:false)
        check(commands.last?["allow"] as? Bool == false && model.approval == nil, "approval response did not target pending request")
        let assistant: [String: Any] = ["id":"reply-1", "kind":"assistant", "text":"", "route":"ollama/test", "isError":false, "changedFiles":[]]
        try send(["event":"entry", "chat":"B", "entry":assistant])
        let data = try JSONSerialization.data(withJSONObject:["event":"delta", "chat":"B", "id":"reply-1", "text":"hello ☀︎"]) + Data([10])
        model.consume(data.prefix(17)); model.consume(data.dropFirst(17))
        check(model.entries.last?.text == "hello ☀︎", "fragmented worker output lost text")
        try send(["event":"delta", "chat":"A", "id":"reply-1", "text":"wrong chat"])
        check(model.entries.last?.text == "hello ☀︎", "cross-chat delta contaminated visible transcript")
        let priorVersion = model.transcriptVersion
        try send(["event":"entry", "chat":"B", "entry":["id":"peer-tail", "kind":"assistant", "text":"Peer", "route":"ollama/test", "isError":false, "changedFiles":[]]])
        check(model.transcriptVersion == priorVersion + 1, "Append did not invalidate transcript")
        let beforeEarlierDelta = model.transcriptVersion
        try send(["event":"delta", "chat":"B", "id":"reply-1", "text":" earlier"])
        check(model.transcriptVersion == beforeEarlierDelta + 1 && model.entries.first(where: { $0.id == "reply-1" })?.text.hasSuffix(" earlier") == true,
              "Earlier streaming member did not invalidate transcript")
        try send(["event":"delta", "chat":"A", "id":"reply-1", "text":"ignored"])
        check(model.transcriptVersion == beforeEarlierDelta + 1, "Other chat invalidated selected transcript")

        // Measure the scalar observation on a long Unicode transcript. This
        // deliberately measures observation, not existing entry mutation costs.
        let measured = ChatModel(sendCommand: { _ in true }, preferences: preferences)
        let largeText = String(repeating: "👩🏽‍💻é東京", count: 4096)
        measured.entries = (0..<2000).map { index in
            var row = timed; row.id = "history-\(index)"; row.text = largeText; return row
        }
        let measurementStart = ProcessInfo.processInfo.systemUptime
        var observed: UInt64 = 0
        for _ in 0..<100000 { observed &+= measured.transcriptVersion }
        let observationTime = ProcessInfo.processInfo.systemUptime - measurementStart
        check(observed == 100000, "Long transcript version reads changed state")
        print("Long fixture: 2000 Unicode rows, 100000 version reads in \(observationTime)s")
        let attachmentURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("attachment text".utf8).write(to: attachmentURL)
        defer { try? FileManager.default.removeItem(at: attachmentURL) }
        model.addAttachments([attachmentURL])
        check(model.attachments.count == 1 && model.canSend, "attachment-only message not sendable")
        model.send()
        check(model.attachments.isEmpty && (commands.last?["attachments"] as? [[String:Any]])?.count == 1, "attachments not sent")
        check((commands.last?["mentions"] as? [[String: Any]])?.isEmpty == true, "a solo send drew Team chips")
        let commandCount = commands.count
        model.draft = "do not queue this"; model.send()
        check(commands.count == commandCount, "busy chat queued a message")
        try send(["event":"error", "message":"rejected attachment"])
        check(model.attachments.count == 1, "rejected attachment lost")
        model.select("A"); try send(["event":"selected", "id":"A", "entries":[]])
        check(model.attachments.isEmpty, "attachment leaked into other chat")
        model.select("B"); try send(["event":"selected", "id":"B", "entries":[]])
        check(model.attachments.count == 1, "attachment draft lost across chat selection")
        model.removeAttachment(model.attachments[0].id)
        check(model.attachments.isEmpty, "attachment removal failed")
        try send(["event":"state", "busy":true, "interrupting":false, "status":"Thinking…"])
        try send(["event":"approval", "approval":["id":"old-approval", "summary":"Pending patch", "workspace":"/tmp"]])
        model.draft = "Direct update"
        check(model.canSteer, "running turn should accept an update")
        model.send()
        check(commands.last?["command"] as? String == "steer" && !model.interrupting, "an update must not lock the pane as an interruption")
        check(model.busy && model.approval != nil, "the approval stays until the worker answers it")
        try send(["event":"state", "busy":true, "interrupting":false, "status":"Update queued · current work continues"])
        check(model.busy && model.approval != nil, "a queued update leaves the turn and its approval in place")
        try send(["event":"approval", "approval":NSNull()])
        check(model.approval == nil, "the worker's answer did not clear the approval")
        model.draft = "Next draft"; let beforeSecond = commands.count; model.send()
        check(commands.count == beforeSecond && model.draft == "Next draft", "second update went before the first was acknowledged")
        try send(["event":"rejected", "message":"not accepted", "busy":true, "interrupting":false])
        check(model.draft.contains("Direct update") && model.draft.contains("Next draft"), "rejected update lost input")
        check(model.busy && !model.interrupting, "rejection erased active run state")
        try send(["event":"git_status", "chat":"B", "status":["files":3,"added":12,"deleted":4,"ahead":2,"behind":1,"branch":"main","upstream":"origin/main"]])
        check(model.gitStatus?.files == 3, "git status not decoded")
        try send(["event":"git_status", "chat":"A", "status":NSNull()])
        check(model.gitStatus?.files == 3, "stale git status contaminated selected chat")
        try send(["event":"git_status", "chat":"B", "status":NSNull()])
        check(model.gitStatus == nil, "non-repository result should clear the indicator")
        try send(["event":"state", "busy":false, "status":"Ready"])
        check(model.turnStartedAt == nil && model.turnTimecode == "00:00", "idle clock was not reset")
        clock = 600; model.draft = "Clock run"; model.send()
        check(model.turnStartedAt == 600 && model.turnTimecode == "00:00", "send did not start the monotonic clock")
        try send(["event":"entry", "chat":"B", "entry":["id":"clock-user", "kind":"user", "text":"Clock run", "route":"ollama/test", "isError":false, "changedFiles":[]]])
        clock = 670
        try send(["event":"state", "busy":true, "status":"Working"])
        check(model.turnTimecode == "01:10", "stream state reset turn time")
        try send(["event":"approval", "approval":["id":"clock-approval", "summary":"Run echo ok", "workspace":"/tmp"]])
        clock = 675; model.draft = "Clock steer"; model.send()
        check(model.turnStartedAt == 600 && model.turnTimecode == "01:15", "steer reset turn time")
        try send(["event":"state", "busy":true, "interrupting":true, "status":"Interrupting"])
        try send(["event":"entry", "chat":"B", "entry":["id":"clock-steer", "kind":"user", "text":"Clock steer", "route":"ollama/test", "isError":false, "changedFiles":[]]])
        clock = 688
        try send(["event":"state", "busy":true, "interrupting":false, "status":"Working"])
        check(model.turnTimecode == "01:28", "provider restart reset turn time")
        clock = 715
        try send(["event":"rejected", "busy":true, "interrupting":false, "message":"Update rejected"])
        check(model.turnTimecode == "01:55", "rejected update reset active clock")
        clock = 4265
        check(model.turnTimecode == "01:01:05", "hour-long turn did not format correctly")
        model.stop()
        check(model.turnStartedAt == 600, "stop reset before worker acknowledged completion")
        try send(["event":"state", "busy":false, "status":"Stopped"])
        check(model.turnStartedAt == nil && model.turnTimecode == "00:00", "completed stop left a ticking clock")
        clock = 5000; model.retry()
        check(model.turnStartedAt == 5000, "retry did not begin a new clock")
        clock = 5010
        try send(["event":"error", "message":"Provider failed"])
        check(model.turnStartedAt == nil && model.turnTimecode == "00:00", "failed turn left a ticking clock")
        clock = 7000; model.draft = "Completion"; model.send()
        try send(["event":"state", "busy":false, "status":"Ready"])
        check(model.turnTimecode == "00:00", "successful completion did not reset clock")
        writable = false; model.retry()
        check(!model.busy && model.turnStartedAt == nil, "failed retry write left a ticking clock")
        model.draft = "Failed write"; model.send()
        check(!model.busy && model.turnStartedAt == nil, "failed send write left a ticking clock")
        writable = true
        model.newChat(in: "/tmp/another-project")
        check(commands.last?["workspace"] as? String == "/tmp/another-project", "workspace header created in the wrong folder")
        try send(["event":"state", "busy":true, "status":"Working"])
        let beforeBusyNew = commands.count; model.newChat(in: "/tmp/another-project")
        check(commands.count == beforeBusyNew + 1 && commands.last?["command"] as? String == "create", "running chat blocked another workspace's new chat")
        try send(["event":"state", "busy":false, "status":"Ready"])
        try send(["event":"chats", "chats":[]])
        try send(["event":"selected", "id":NSNull(), "entries":[]])
        check(model.selectedID == nil && model.entries.isEmpty, "last-chat deletion left a stale selection")
        model.newChat()
        check(commands.last?["workspace"] as? String == "/tmp", "empty sidebar lost recent workspace")
        let groupedJSON: [[String: Any]] = [
            ["id":"older", "title":"Older", "updated":"2026-10-08T10:00:00Z", "route":"ollama/test", "account":"", "workspace":"/tmp/one/project", "effort":""],
            ["id":"newer", "title":"Newer", "updated":"2026-10-08T12:00:00Z", "route":"ollama/test", "account":"", "workspace":"/tmp/one/./project", "effort":""],
            ["id":"other", "title":"Other", "updated":"2026-10-08T11:00:00Z", "route":"ollama/test", "account":"", "workspace":"/tmp/two/project", "effort":""]]
        try send(["event":"chats", "chats":groupedJSON])
        let groups = ChatWorkspaceGroup.groups(chats: model.chats, folders: ["/tmp/one/project", "/tmp/empty", "/tmp/one/./project"])
        check(groups.count == 3, "aliased workspace duplicated or legacy chat folder lost")
        check(groups[0].chats.map(\.id) == ["newer", "older"], "workspace chats not ordered by recency")
        check(groups[1].chats.isEmpty, "workspace without chats disappeared")
        check(groups[2].chats.map(\.id) == ["other"], "same-name workspace identities merged")
        try send(["event":"chats", "chats":[summary("A"), summary("B")]])
        try send(["event":"selected", "id":"A", "entries":[]])
        model.openSideChat(choice: "ollama/test|", effort: "high")
        let requestA = commands.last?["request"] as! String
        func side(_ id: String, _ text: String = "") -> [String: Any] {
            ["id":id, "route":"ollama/test", "account":"", "label":"Test", "effort":"high", "status":"ready", "busy":false,
             "entries": text.isEmpty ? [] : [["id":"side-user-1", "kind":"user", "text":text, "route":"ollama/test", "isError":false, "changedFiles":[]]]]
        }
        try send(["event":"side", "chat":"A", "request":requestA, "side":side("side-A")])
        check(model.sideChat?.id == "side-A", "side did not open")
        model.sideDraft = "A side draft"
        try send(["event":"selected", "id":"B", "entries":[]])
        check(model.sideChat == nil && model.sideDraft.isEmpty, "side leaked across parents")
        try send(["event":"side", "chat":"A", "request":requestA, "side":side("side-A")])
        check(model.sideChat == nil, "hidden side snapshot reached the wrong parent")
        try send(["event":"selected", "id":"A", "entries":[]])
        try send(["event":"side", "chat":"A", "request":requestA, "side":side("side-A")])
        check(model.sideDraft == "A side draft", "temporary side draft lost across selection")
        model.sendSide()
        check(model.pendingSideText == "A side draft" && !model.canSendSide, "side accepted queued input")
        try send(["event":"side", "chat":"A", "request":requestA, "side":side("side-A", "A side draft")])
        check(model.pendingSideText == nil && model.sideDraft.isEmpty, "side acknowledgement lost the input")
        model.closeSideChat()
        try send(["event":"side", "chat":"A", "request":requestA, "side":side("side-A")])
        check(model.sideChat == nil, "closed side revived from late snapshot")
        model.openSideChat(choice: "ollama/test|", effort: "")
        let requestB = commands.last?["request"] as! String
        try send(["event":"side", "chat":"A", "request":requestA, "sideID":"side-A", "side":NSNull()])
        check(model.sideOpening, "old close event cleared a newer fork")
        try send(["event":"side", "chat":"A", "request":requestB, "side":side("side-B")])
        check(model.sideChat?.id == "side-B", "replacement side snapshot was dropped")
        model.sideDraft = String(repeating: "Large question ", count: 1000)
        model.sendSide()
        try send(["event":"side_accepted", "chat":"A", "request":requestB, "side":"side-B", "id":"long-question"])
        check(model.sideDraft.isEmpty && model.pendingSideText == nil, "large accepted side input depended on truncated snapshot text")
        try send(["event":"side", "chat":"A", "request":requestB, "side":NSNull(), "notice":"Side closed"])
        check(model.sideNotice == "Side closed", "scoped close notice hidden")
        try send(["event":"git_changes", "chat":"B", "changes":["files":[], "truncated":false]])
        check(model.gitChanges == nil, "Git inspection leaked across chats")
        try send(["event":"git_changes", "chat":"A", "workspace":"/wrong", "changes":["files":[], "truncated":false]])
        check(model.gitChanges == nil, "stale workspace inspection displayed")
        model.refreshChanges()
        let oldInspection = commands.last?["request"] as! String
        let beforeRefresh = commands.count; model.refreshChanges()
        check(commands.count == beforeRefresh && model.changesRefreshPending, "refresh during inspection was lost")
        try send(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":oldInspection, "changes":["files":[], "truncated":false]])
        let newInspection = commands.last?["request"] as! String
        check(newInspection != oldInspection && model.gitChangesLoading && model.gitChanges == nil, "stale inspection was accepted without follow-up")
        try send(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":oldInspection, "notice":"Stale failure"])
        check(model.gitChangesLoading && model.inspectorNotice.isEmpty, "late result cleared a newer inspection")
        try send(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":newInspection, "changes":["files":[], "truncated":false]])
        check(!model.gitChangesLoading && model.gitChanges != nil, "fresh inspection not accepted")
        model.refreshBranches()
        let oldBranches = commands.last?["request"] as! String
        model.branchAction("switch", branch: "main", branchBytes: "6d61696e")
        let branchOperation = commands.last?["request"] as! String
        check(commands.last?["branchBytes"] as? String == "6d61696e", "exact branch identity omitted")
        let branchRows: [String: Any] = ["root":"/tmp", "current":"main", "branches":[], "worktrees":[]]
        try send(["event":"branches", "chat":"A", "workspace":"/tmp", "request":oldBranches, "branches":branchRows])
        check(model.branches == nil, "pre-checkout branch list overwrote active operation")
        try send(["event":"branches", "chat":"A", "workspace":"/tmp", "request":branchOperation, "branches":branchRows])
        try send(["event":"branch_state", "chat":"A", "request":branchOperation, "busy":false])
        check(model.branches?.current == "main" && !model.branchBusy, "checkout result lost its generation")
        try send(["event":"branch_state", "chat":"A", "busy":true])
        model.draft = "Wait for checkout"
        check(!model.canSend, "main send raced branch mutation")
        try send(["event":"branch_state", "chat":"A", "busy":false, "notice":"Workspace has uncommitted changes"])
        check(model.branchNotice.contains("uncommitted") && model.canSend, "branch failure lost or left chat disabled")
        let agentEntry: [String: Any] = ["id":"lane-reply", "kind":"assistant", "text":"", "route":"ollama/test", "isError":false, "changedFiles":[]]
        let agentRows = ["lane-a", "lane-b"].map { id -> [String: Any] in
            ["id":id, "route":"ollama/test", "account":"", "label":"Test", "task":id, "status":"working", "readOnly":true, "changedFiles":[], "entries":[agentEntry]]
        }
        try send(["event":"agents", "chat":"A", "agents":agentRows])
        try send(["event":"agent_delta", "chat":"A", "agent":"lane-b", "id":"lane-reply", "text":"Only B"])
        check(model.agents[0].entries[0].text.isEmpty && model.agents[1].entries[0].text == "Only B", "parallel lane text crossed identities")
        try send(["event":"agent_delta", "chat":"B", "agent":"lane-b", "id":"lane-reply", "text":"Wrong chat"])
        check(model.agents[1].entries[0].text == "Only B" && model.agents[1].readOnly == true, "parallel state escaped parent")
        try send(["event":"entry", "chat":"A", "entry":["id":"fanout-row", "kind":"tool", "text":"", "route":"ollama/test", "isError":false, "changedFiles":[], "tool":"delegate", "agentIDs":["lane-a","lane-b"]]])
        check(model.entries.last?.agentIDs == ["lane-a", "lane-b"], "lane chips lost their tool-call identity")
        // Team configuration uses correlated replies and the owning chat.
        model.draft = "Team task"
        let memberSpec: [String: Any] = ["name":"Builder", "choice":"ollama/test|", "effort":"high", "responsibility":"Build"]
        check(ChatTeamExecution().processes == 16, "default Team process allowance changed")
        check(ChatTeamExecution(processes: 16).isValid && !ChatTeamExecution(processes: 17).isValid,
              "native Team process range differs from the worker")
        let execution = ChatTeamExecution(mode: "task", contextTokens: 64000, processes: 16, minutes: 45, tokens: nil)
        model.configureTeam(enabled: true, members: [memberSpec], execution: execution)
        let executionWire = commands.last?["execution"] as! [String: Any]
        check(executionWire["mode"] as? String == "task" && executionWire["contextTokens"] as? Int == 64000 &&
              executionWire["processes"] as? Int == 16 &&
              executionWire["minutes"] as? Int == 45 && executionWire["tokens"] is NSNull,
              "run settings lost explicit limits or clearing a limit")
        let teamRequest = commands.last?["request"] as! String
        check(!model.canSend && !model.canConfigureTeam, "Team configuration must settle before another send")
        let beforePendingSwitch = commands.count; model.setEffort("low")
        check(commands.count == beforePendingSwitch, "pending roster allowed solo model changes")
        func roster(_ status: String, _ memberStatus: String = "done", _ contribution: String = "c1") -> [String: Any] {
            ["enabled":true, "status":status, "activeMemberID":"builder", "members":[[
                "id":"builder", "name":"Builder", "label":"Test", "choice":"ollama/test|", "route":"ollama/test",
                "account":"", "effort":"high", "responsibility":"Build", "status":memberStatus,
                "nextStep":"", "contributions":1, "contributionID":contribution, "usage":800, "context":100000]]]
        }
        try send(["event":"team", "chat":"B", "request":teamRequest, "team":roster("ready")])
        try send(["event":"team", "chat":"A", "request":"stale", "team":roster("ready")])
        check(model.team == nil && model.teamRequest == teamRequest, "cross-chat or stale Team ack accepted")
        try send(["event":"team", "chat":"A", "request":teamRequest, "team":roster("ready")])
        check(model.team?.members.count == 1 && model.teamRequest == nil && model.canSend, "Team ack not applied")
        check(model.draft == "Team task", "Turning Team on cleared the solo draft")
        // The send carries the chip it drew; a refusal keeps the draft.
        model.draft = "Ship it, @builder."
        model.send()
        let chips = commands.last?["mentions"] as? [[String: Any]] ?? []
        check(commands.last?["command"] as? String == "send" && chips.count == 1 && chips[0]["id"] as? String == "builder" &&
              chips[0]["name"] as? String == "Builder" && chips[0]["route"] as? String == "ollama/test" &&
              chips[0]["start"] as? Int == 9 && chips[0]["length"] as? Int == 8, "a tagged send did not carry the chip it drew")
        try send(["event":"rejected", "chat":"A", "message":"The tagged members no longer match this Team.", "busy":false, "interrupting":false])
        check(model.draft == "Ship it, @builder." && !model.busy && model.canSend, "a refused tagged send lost its draft")
        model.draft = ""; model.notice = ""
        try send(["event":"entry", "chat":"A", "entry":["id":"tagged-row", "kind":"user", "text":"Ship it, @builder.", "route":"ollama/test",
            "isError":false, "changedFiles":[], "mentions":[["id":"builder", "name":"Builder", "route":"ollama/test", "start":9, "length":8], 7]]])
        check(model.entries.last?.mentions?.first == ChatMention(id: "builder", name: "Builder", route: "ollama/test", start: 9, length: 8) &&
              model.entries.last?.mentions?.count == 2, "recorded tags did not survive decoding beside a malformed one")
        // Names and recorded tags arrive exactly as the worker sent them.
        // JSONSerialization alone drops a string's leading U+FEFF, which
        // renamed a member (refusing its chips) and moved a recorded tag.
        func scalars(_ text: String?) -> [UInt32] { (text ?? "").unicodeScalars.map(\.value) }
        var bomTeam = roster("ready")
        var bomMember = (bomTeam["members"] as! [[String: Any]])[0]
        bomMember["name"] = "\u{FEFF}Builder"; bomTeam["members"] = [bomMember]
        try send(["event":"team", "chat":"A", "team":bomTeam])
        check(scalars(model.team?.members.first?.name) == scalars("\u{FEFF}Builder") &&
              scalars(model.mentionTargets.first?.name) == scalars("\u{FEFF}Builder"), "a member's name lost its leading U+FEFF")
        try send(["event":"team", "chat":"A", "team":roster("ready")])
        let bomRow: [String: Any] = ["id":"bom-row", "kind":"user", "text":"\u{FEFF} @Builder", "route":"ollama/test", "isError":false,
                                     "changedFiles":[], "mentions":[["id":"builder", "name":"Builder", "route":"ollama/test", "start":2, "length":8]]]
        func drawsTag(_ row: ChatEntry?) -> Bool {
            guard let row else { return false }
            return ChatMentions.marked(row.text, mentions: row.mentions ?? [], accent: { _ in .red }).runs.contains { $0[ChatMentionAttribute.self] != nil }
        }
        try send(["event":"entry", "chat":"A", "entry":bomRow])
        check(scalars(model.entries.last?.text) == scalars("\u{FEFF} @Builder") && drawsTag(model.entries.last),
              "a message's leading U+FEFF moved its recorded tag")
        let reselected = ChatModel(sendCommand: { _ in true }, uptime: { clock }, preferences: preferences)
        reselected.consume(try JSONSerialization.data(withJSONObject: ["event":"selected", "id":"A", "entries":[bomRow], "busy":false,
                                                                         "interrupting":false, "status":"Ready", "usage":0]) + Data([10]))
        check(scalars(reselected.entries.first?.text) == scalars("\u{FEFF} @Builder") && drawsTag(reselected.entries.first),
              "a reopened transcript lost a leading U+FEFF")
        check(model.team?.taskMode == false, "legacy roster unexpectedly enabled Task mode")
        let fullRoster = ChatTeamSnapshot.maxMembers
        var fullTeam = roster("ready")
        let rosterTemplate = (fullTeam["members"] as! [[String: Any]])[0]
        fullTeam["members"] = (1...fullRoster).map { number -> [String: Any] in
            var member = rosterTemplate
            member["id"] = "member-\(number)"; member["name"] = "Member \(number)"
            return member
        }
        fullTeam["activeMemberID"] = NSNull()
        let fullSpecs = (1...fullRoster).map { number -> [String: Any] in
            var spec = memberSpec; spec["name"] = "Member \(number)"; return spec
        }
        model.configureTeam(enabled: true, members: fullSpecs)
        let fullRequest = commands.last?["request"] as! String
        check((commands.last?["members"] as? [[String: Any]])?.count == fullRoster && model.teamRequest == fullRequest,
              "full-roster configure was not sent")
        try send(["event":"team", "chat":"A", "request":fullRequest, "team":fullTeam])
        check(model.team?.members.count == fullRoster && model.team?.enabled == true && model.teamRequest == nil && model.teamNotice.isEmpty,
              "full-roster configure acknowledgement was rejected")
        var fullMembers = fullTeam["members"] as! [[String: Any]]
        fullMembers[fullRoster - 1]["status"] = "working"; fullMembers[fullRoster - 1]["contributionID"] = "last-run"
        fullTeam["members"] = fullMembers; fullTeam["status"] = "working"
        fullTeam["activeMemberID"] = "member-\(fullRoster)"; fullTeam["activeMemberIDs"] = ["member-\(fullRoster)"]
        try send(["event":"team", "chat":"A", "team":fullTeam])
        check(model.team?.members.count == fullRoster && model.team?.members[fullRoster - 1].status == "working" && model.team?.status == "working" &&
              model.team?.activeMemberID == "member-\(fullRoster)" && model.team?.activeMemberIDs == ["member-\(fullRoster)"], "last member status stayed stale")
        var optionalFields = fullMembers
        for key in ["contributionID", "usage", "context", "failureReason", "waitReason", "modelContext", "checkpoints"] {
            optionalFields[fullRoster - 1][key] = ["unexpected":true]
        }
        var optionalTeam = fullTeam; optionalTeam["members"] = optionalFields
        try send(["event":"team", "chat":"A", "team":optionalTeam])
        let tolerantMember = model.team!.members[fullRoster - 1]
        check(model.team?.members.count == fullRoster && tolerantMember.status == "working" && model.teamNotice.isEmpty,
              "malformed optional member data hid the roster")
        check(tolerantMember.contributionID == nil && tolerantMember.usage == nil && tolerantMember.context == nil &&
              tolerantMember.failureReason == nil && tolerantMember.waitReason == nil && tolerantMember.modelContext == nil &&
              tolerantMember.checkpoints == nil, "malformed optional fields were retained")
        var extraMember = rosterTemplate; extraMember["id"] = "member-\(fullRoster + 1)"
        var overLimit = fullTeam; overLimit["members"] = fullMembers + [extraMember]
        var emptyTeam = fullTeam; emptyTeam["members"] = [[String: Any]]()
        var duplicateMembers = fullMembers; duplicateMembers[3]["id"] = duplicateMembers[0]["id"]
        var duplicateTeam = fullTeam; duplicateTeam["members"] = duplicateMembers
        var missingIdentity = fullMembers; missingIdentity[3]["id"] = "  "
        var missingIDTeam = fullTeam; missingIDTeam["members"] = missingIdentity
        var requiredFields = fullMembers; requiredFields[fullRoster - 1].removeValue(forKey: "name")
        var malformedTeam = fullTeam; malformedTeam["members"] = requiredFields
        for invalidTeam in [overLimit, emptyTeam, duplicateTeam, missingIDTeam, malformedTeam] {
            model.configureTeam(enabled: true, members: fullSpecs)
            let pendingRequest = model.teamRequest!
            try send(["event":"team", "chat":"A", "request":"stale", "team":invalidTeam])
            try send(["event":"team", "chat":"B", "request":pendingRequest, "team":invalidTeam])
            check(model.teamRequest == pendingRequest && model.teamNotice.isEmpty, "invalid unrelated reply settled Team setup")
            let rejected: [String: Any] = ["event":"team", "chat":"A", "request":pendingRequest, "team":invalidTeam,
                                          "notice":"Worker notice"]
            try send(rejected)
            check(model.teamRequest == nil && model.canConfigureTeam && model.team?.members.count == fullRoster &&
                  model.teamNotice.contains("could not refresh") && model.teamNotice.contains("Worker notice"),
                  "invalid Team silently kept stale state or stranded its request")
            var repeated = rejected; repeated.removeValue(forKey: "request"); try send(repeated)
            try send(["event":"team", "chat":"A", "team":fullTeam])
            check(model.team?.members[fullRoster - 1].contributionID == "last-run" && model.teamNotice.isEmpty, "valid Team update did not recover")
        }
        model.configureTeam(enabled: true, members: fullSpecs)
        let missingTeamRequest = model.teamRequest!
        try send(["event":"team", "chat":"A", "request":missingTeamRequest])
        check(model.teamRequest == nil && model.team?.members.count == fullRoster && model.teamNotice.contains("could not refresh"),
              "missing snapshot silently cleared Team")
        try send(["event":"team", "chat":"A", "team":false])
        check(model.team?.members.count == fullRoster && model.teamNotice.contains("could not refresh"), "invalid JSON snapshot cleared Team")
        try send(["event":"team", "chat":"A", "team":NSNull()])
        check(model.team == nil && model.teamNotice.isEmpty, "explicit null snapshot did not clear Team")
        try send(["event":"team", "chat":"A", "team":fullTeam])
        model.configureTeam(enabled: true, members: fullSpecs)
        let correlatedRequest = model.teamRequest!
        try send(["event":"team", "chat":"A", "team":overLimit])
        check(model.teamRequest == correlatedRequest && model.teamNotice.contains("could not refresh"),
              "unsolicited invalid update settled a pending configure")
        try send(["event":"team", "chat":"A", "request":correlatedRequest, "team":fullTeam])
        check(model.teamRequest == nil && model.teamNotice.isEmpty, "matching reply did not settle after an invalid poll")
        var configuredTeam = roster("waiting", "waiting")
        configuredTeam["execution"] = execution.wire
        configuredTeam["runUsage"] = ["started": 100.0, "tokens": 1800, "requests": 4, "usageComplete": false]
        var waitingMember = (configuredTeam["members"] as! [[String: Any]])[0]
        waitingMember["context"] = 64000; waitingMember["modelContext"] = 100000
        waitingMember["waitReason"] = "Waiting for process p1"
        configuredTeam["members"] = [waitingMember]
        try send(["event":"team", "chat":"A", "team":configuredTeam])
        check(model.team?.taskMode == true && model.team?.members[0].context == 64000 && model.team?.runUsage?.usageComplete == false,
              "effective context or partial run usage lost")
        check(model.team?.members[0].waitReason == "Waiting for process p1" && model.team?.canResume == false,
              "active wait showed a resume action")
        configuredTeam["status"] = "limit_reached"; waitingMember["status"] = "limit_reached"
        configuredTeam["members"] = [waitingMember]; configuredTeam["limitReason"] = "Token limit reached"
        try send(["event":"team", "chat":"A", "team":configuredTeam])
        check(model.team?.canResume == true && model.team?.members[0].statusLabel == "Limit reached", "run limit could not resume")
        check(model.team?.limitReason == "Token limit reached", "specific limit reason lost")
        check(model.team?.limitAdvice?.contains("Resume starts") == true, "exhausted allowance omitted resume advice")
        configuredTeam["limitReason"] = "Token usage unavailable; the token limit cannot be enforced"
        try send(["event":"team", "chat":"A", "team":configuredTeam])
        check(model.team?.limitAdvice?.contains("Clear the token limit") == true && model.team?.limitAdvice?.contains("Resume starts") == false,
              "unavailable usage incorrectly promised that Resume fixes it")
        try send(["event":"team", "chat":"A", "team":roster("ready")])
        let beforeTeamSwitch = commands.count
        model.setRoute("ollama/test|"); model.setEffort("low")
        check(commands.count == beforeTeamSwitch, "solo controls changed an enabled Team")
        try send(["event":"state", "busy":true, "status":"Builder"])
        try send(["event":"team", "chat":"A", "team":roster("working", "working")])
        try send(["event":"entry", "chat":"A", "entry":["id":"team-reply", "kind":"assistant", "text":"Building",
            "route":"ollama/test", "isError":false, "changedFiles":[], "memberID":"builder", "memberName":"Builder", "contributionID":"c1"]])
        let teamEntry = model.entries.last!
        check(teamEntry.memberName == "Builder" && model.isStreaming(teamEntry, fallback:false), "active member attribution lost")
        try send(["event":"team", "chat":"A", "team":roster("working", "working", "c2")])
        check(!model.isStreaming(teamEntry, fallback:true), "old contribution resumed its streaming layout")
        do {
            var parallelTeam = roster("working", "working", "c2")
            let builder = (parallelTeam["members"] as! [[String: Any]])[0]
            var reviewer = builder
            reviewer["id"] = "reviewer"; reviewer["name"] = "Reviewer"; reviewer["contributionID"] = "review-1"
            reviewer["usage"] = 1200; reviewer["context"] = 128000
            parallelTeam["members"] = [builder, reviewer]
            parallelTeam["activeMemberID"] = "reviewer"; parallelTeam["activeMemberIDs"] = ["builder", "reviewer"]
            try send(["event":"team", "chat":"A", "team":parallelTeam])
            check(model.team?.activeMemberIDs == ["builder", "reviewer"], "parallel active IDs not decoded")
            try send(["event":"entry", "chat":"A", "entry":["id":"build-2", "kind":"assistant", "text":"Building together",
                "route":"ollama/test", "isError":false, "changedFiles":[], "memberID":"builder", "contributionID":"c2"]])
            let buildReply = model.entries.last!
            try send(["event":"entry", "chat":"A", "entry":["id":"review-1", "kind":"assistant", "text":"Reviewing together",
                "route":"ollama/test", "isError":false, "changedFiles":[], "memberID":"reviewer", "contributionID":"review-1"]])
            let reviewReply = model.entries.last!
            check(model.isStreaming(buildReply, fallback:false) && model.isStreaming(reviewReply, fallback:false),
                  "one member's new row stopped another member's streaming layout")
            check(model.streamingEntryIDs() == Set(["build-2", "review-1"]), "Active-ID set lost interleaved member")
            let originalEntries = model.entries
            model.entries = measured.entries + originalEntries
            let activeStart = ProcessInfo.processInfo.systemUptime
            for _ in 0..<10000 {
                check(model.streamingEntryIDs() == Set(["build-2", "review-1"]), "Long fixture active IDs changed")
            }
            print("Long fixture: 2000 Unicode history rows, 10000 active-ID passes in \(ProcessInfo.processInfo.systemUptime - activeStart)s")
            model.entries = originalEntries
            check(model.team?.members.map { $0.usage! } == [800, 1200] && model.team?.members.map { $0.context! } == [100000, 128000],
                  "parallel member usage/context lost their identities")
            reviewer["status"] = "done"; parallelTeam["members"] = [builder, reviewer]
            try send(["event":"team", "chat":"A", "team":parallelTeam])
            check(model.isStreaming(buildReply, fallback:false) && !model.isStreaming(reviewReply, fallback:true),
                  "completed member remained live or hid a working peer")
            check(model.streamingEntryIDs() == Set(["build-2"]), "Completed member remained in active-ID set")
        }
        // A working Team stays editable; a change shows as pending until it lands.
        do {
            check(model.busy && !model.canConfigureTeam && model.canEditTeam, "a working Team could not be edited")
            var editing = roster("working", "working", "c2")
            var builder = (editing["members"] as! [[String: Any]])[0]
            builder["pendingChange"] = ["name":"Builder", "label":"Other", "choice":"ollama/other|work", "route":"ollama/other",
                                        "account":"work", "effort":"", "responsibility":"Build"]
            editing["members"] = [builder]
            try send(["event":"team", "chat":"A", "team":editing])
            check(model.team?.members[0].statusLabel == "Applying…" && model.team?.members[0].route == "ollama/test" &&
                  model.team?.members[0].pendingChange?.label == "Other", "pending change was not shown as applying")
            check(model.mentionTargets.first?.route == "ollama/test", "chips drew from a change that has not landed")
            let beforeOff = commands.count
            model.configureTeam(enabled: false, members: [memberSpec])
            check(commands.count == beforeOff && model.teamNotice.contains("Stop the Team"), "a working Team was turned off")
            model.configureTeam(enabled: true, members: [memberSpec.merging(["id":"builder"]) { $1 }])
            let liveRequest = commands.last?["request"] as? String ?? ""
            check(commands.last?["command"] as? String == "configure_team" && model.teamRequest == liveRequest &&
                  !model.canEditTeam && model.teamNotice.isEmpty, "live Team edit was not sent once")
            try send(["event":"team", "chat":"A", "request":liveRequest, "team":editing])
            check(model.teamRequest == nil && model.canEditTeam && model.busy, "live Team edit acknowledgement did not settle")
            builder["pendingChange"] = ["remove": true]; editing["members"] = [builder]
            try send(["event":"team", "chat":"A", "team":editing])
            check(model.team?.members[0].statusLabel == "Removing…", "pending removal was not shown")
            builder.removeValue(forKey: "pendingChange")
            builder["route"] = "ollama/other"; builder["label"] = "Other"; builder["choice"] = "ollama/other|work"
            editing["members"] = [builder]
            try send(["event":"team", "chat":"A", "team":editing])
            check(model.team?.members[0].pendingChange == nil && model.team?.members[0].statusLabel == "Working" &&
                  model.mentionTargets.first?.route == "ollama/other", "a landed change did not re-resolve the chips")
            try send(["event":"team", "chat":"A", "team":roster("working", "working", "c2")])
        }
        try send(["event":"state", "busy":false, "status":"Paused"])
        try send(["event":"team", "chat":"A", "team":roster("needs_input", "needs_input")])
        let beforeInputResume = commands.count; model.resumeTeam()
        check(commands.count == beforeInputResume, "needs-input work resumed without an answer")
        try send(["event":"team", "chat":"A", "team":roster("stopped", "stopped")])
        model.resumeTeam()
        check(commands.last?["command"] as? String == "team_resume" && model.teamRequest != nil, "paused Team could not resume")
        try send(["event":"selected", "id":"B", "entries":[]])
        check(model.team == nil && model.teamRequest == nil, "Team state leaked into another chat")
        try send(["event":"team", "chat":"A", "team":roster("working", "working")])
        check(model.team == nil, "late Team event escaped its chat")

        // A single transport can own independent runs. Background text is
        // rehydrated by selection snapshots rather than published per delta.
        var parallelCommands: [[String: Any]] = []
        var activity: [Bool] = []
        let parallel = ChatModel(sendCommand: { parallelCommands.append($0); return true }, uptime: { clock }, preferences: preferences)
        parallel.onActivity = { activity.append($0) }
        func event(_ payload: [String: Any]) throws {
            parallel.consume(try JSONSerialization.data(withJSONObject: payload) + Data([10]))
        }
        func focus(_ id: String, busy: Bool = false, rows: [[String: Any]] = [], approval: Any = NSNull()) throws {
            parallel.select(id)
            check(parallelCommands.last?["chat"] as? String == id, "selection command lacks owner")
            try event(["event":"selected", "id":id, "chat":id, "entries":rows, "busy":busy, "interrupting":false,
                       "status":busy ? "Working" : "Ready", "approval":approval, "usage":20])
        }
        try event(["event":"catalogue", "models":[route], "folders":["/tmp"]])
        try event(["event":"chats", "chats":[summary("A"), summary("B")]])
        try event(["event":"ready"])
        try focus("A")
        clock = 8000; parallel.draft = "A request"; parallel.addAttachments([attachmentURL]); parallel.send()
        check(parallelCommands.last?["chat"] as? String == "A", "A send lacks owner")
        let userA: [String: Any] = ["id":"shared-user", "kind":"user", "text":"A request", "route":"ollama/test", "isError":false, "changedFiles":[], "clientRequest":parallelCommands.last?["request"] as! String]
        try focus("B")
        check(parallel.canSend == false && parallel.attachments.isEmpty && !parallel.busy, "A leaked into idle B")
        clock = 8010; parallel.draft = "B request"; parallel.send()
        let userB: [String: Any] = ["id":"shared-user", "kind":"user", "text":"B request", "route":"ollama/test", "isError":false, "changedFiles":[], "clientRequest":parallelCommands.last?["request"] as! String]
        check(parallel.isBusy("A") && parallel.isBusy("B") && parallel.turnStartedAt == 8010, "simultaneous chats share busy/clock")
        check(activity == [true] && parallel.hasActiveWork, "second chat changed aggregate activity")
        parallel.newChat(in: "/tmp/other")
        check(parallelCommands.last?["command"] as? String == "create", "concurrent new-chat blocked")
        try event(["event":"entry", "chat":"A", "entry":userA])
        check(parallel.entries.isEmpty, "background acceptance contaminated visible transcript")
        let replyA: [String: Any] = ["id":"shared-reply", "kind":"assistant", "text":"A answer", "route":"ollama/test", "isError":false, "changedFiles":[]]
        let replyB: [String: Any] = ["id":"shared-reply", "kind":"assistant", "text":"B", "route":"ollama/test", "isError":false, "changedFiles":[]]
        try event(["event":"entry", "chat":"B", "entry":userB])
        try event(["event":"entry", "chat":"B", "entry":replyB])
        var publishes = 0
        let observation = parallel.objectWillChange.sink { publishes += 1 }
        let beforeBackground = publishes
        try event(["event":"entry", "chat":"A", "entry":replyA])
        try event(["event":"delta", "chat":"A", "id":"shared-reply", "text":" discarded offscreen"])
        try event(["event":"state", "chat":"A", "busy":true, "status":"Thinking", "usage":30])
        check(publishes == beforeBackground, "offscreen streaming published the visible transcript")
        try event(["event":"delta", "chat":"B", "id":"shared-reply", "text":" answer"])
        check(parallel.entries.last?.text == "B answer", "overlapping entry IDs crossed chats")
        try event(["event":"delta", "chat":"B", "id":"shared-reply", "text":" answer", "offset":1])
        check(parallel.entries.last?.text == "B answer", "snapshot-overlapping delta duplicated text")
        try event(["event":"delta", "chat":"B", "id":"shared-reply", "text":"wer ☀︎", "offset":5])
        check(parallel.entries.last?.text == "B answer ☀︎", "partially overlapping delta lost new text")
        try event(["event":"delta", "chat":"B", "id":"shared-reply", "text":"!", "offset":11])
        check(parallel.entries.last?.text == "B answer ☀︎!", "delta offset used graphemes instead of Python code points")
        let approvalA: [String: Any] = ["id":"approval-A", "summary":"A command", "workspace":"/tmp"]
        try event(["event":"approval", "chat":"A", "approval":approvalA])
        check(parallel.needsApproval("A") && parallel.approval == nil && parallel.isActive("A"), "background approval leaked or lost indicator")
        try focus("A", busy:true, rows:[userA, replyA], approval:approvalA)
        check(parallel.turnStartedAt == 8000 && parallel.entries.last?.text == "A answer", "selection lost A clock or snapshot")
        let capturedApproval = parallel.approval!
        try focus("B", busy:true, rows:[userB, replyB])
        try event(["event":"approval", "chat":"B", "approval":["id":"approval-B", "summary":"B command", "workspace":"/tmp"]])
        parallel.decideApproval(allow:true, target:capturedApproval)
        check(parallelCommands.last?["chat"] as? String == "A" && parallelCommands.last?["id"] as? String == "approval-A", "approval token/owner crossed")
        check(parallel.approval?.id == "approval-B", "delayed A approval settled B's request")
        let beforeStaleApproval = parallelCommands.count
        parallel.decideApproval(allow:false, target:capturedApproval)
        check(parallelCommands.count == beforeStaleApproval && parallel.approval?.id == "approval-B", "stale approval action targeted another chat")
        try focus("B", busy:true, rows:[userB, replyB])
        try event(["event":"state", "chat":"A", "busy":false, "status":"Done", "usage":42])
        check(!parallel.isBusy("A") && parallel.busy && parallel.tokenUsage == 20 && activity == [true], "A completion stopped B or cleared aggregate activity")
        try event(["event":"error", "chat":"A", "message":"A failed after acceptance"])
        try focus("A", rows:[userA, replyA])
        check(parallel.draft.isEmpty && parallel.attachments.isEmpty, "background acknowledgement duplicated accepted input")
        parallel.setApprovalMode("yolo", chat:"B")
        check(parallelCommands.last?["command"] as? String == "configure" &&
              parallelCommands.last?["chat"] as? String == "B" &&
              parallelCommands.last?["approvalMode"] as? String == "yolo",
              "mid-turn approval change did not target busy B")
        try event(["event":"state", "chat":"B", "busy":true, "interrupting":true, "status":"Stopping…"])
        let beforeInterruptingMode = parallelCommands.count
        parallel.setApprovalMode("manual", chat:"B")
        check(parallelCommands.count == beforeInterruptingMode, "interrupting B allowed approval mode change")
        try event(["event":"state", "chat":"B", "busy":true, "interrupting":false, "status":"Working"])
        parallel.setApprovalMode("accept_edits", chat:"A")
        check(parallelCommands.last?["chat"] as? String == "A", "approval configuration lacks owner")
        parallel.draft = "A rejected input"; parallel.addAttachments([attachmentURL]); parallel.send()
        try focus("B", busy:true, rows:[userB, replyB])
        parallel.draft = "B unsent draft"
        try event(["event":"rejected", "chat":"A", "busy":false, "interrupting":false, "message":"A rejected"])
        check(parallel.draft == "B unsent draft" && parallel.busy, "background rejection restored into wrong composer")
        try focus("A", rows:[userA, replyA])
        check(parallel.draft == "A rejected input" && parallel.attachments.count == 1, "background rejection lost input/attachment")
        try focus("B", busy:true, rows:[userB, replyB])
        // Solo mid-turn model, effort, speed, and approval controls stay unlocked while busy (and lock while interrupting).
        do {
            var otherRoute = route
            otherRoute["id"] = "ollama/other|"; otherRoute["route"] = "ollama/other"; otherRoute["label"] = "Other"; otherRoute["context"] = 256000
            try event(["event":"catalogue", "models":[route, otherRoute], "folders":["/tmp"]])
            check(parallel.busy && parallel.canEditApprovalMode && parallel.canEditRoster,
                  "working solo chat locked permissions or roster picker")
            parallel.setSelection("ollama/other|", effort: "high", speed: "fast")
            check(parallelCommands.last?["command"] as? String == "configure" &&
                  parallelCommands.last?["chat"] as? String == "B" &&
                  parallelCommands.last?["choice"] as? String == "ollama/other|" &&
                  parallelCommands.last?["effort"] as? String == "high" &&
                  parallelCommands.last?["speed"] as? String == "fast",
                  "working solo chat could not change model/effort/speed mid-turn")
            var stagedB = summary("B")
            stagedB["pendingChange"] = ["choice":"ollama/other|", "route":"ollama/other", "account":"",
                                        "label":"Other", "effort":"high", "speed":"fast"]
            try event(["event":"chats", "chats":[summary("A"), stagedB]])
            check(parallel.selected?.pendingChange?.choice == "ollama/other|" &&
                  parallel.selected?.pendingChange?.label == "Other",
                  "pending mid-turn solo model switch did not decode")
            var switchedB = summary("B")
            switchedB["route"] = "ollama/other"; switchedB["effort"] = "high"
            try event(["event":"chats", "chats":[summary("A"), switchedB]])
            check(parallel.selected?.pendingChange == nil && parallel.contextLimit == 256000,
                  "landed mid-turn switch did not clear pendingChange or update contextLimit")
            try event(["event":"state", "chat":"B", "busy":true, "status":"Thinking…", "usage":NSNull()])
            check(parallel.tokenUsage == nil, "explicit null usage on model switch kept stale tokenUsage")
            try event(["event":"approval", "chat":"B", "approval":NSNull()])
            check(parallel.approval == nil && parallel.status == "Thinking…",
                  "clearing an auto-approved prompt overwrote status with Needs approval")
            try event(["event":"state", "chat":"B", "busy":true, "interrupting":true, "status":"Stopping…"])
            let beforeInterruptingRoute = parallelCommands.count
            parallel.setRoute("ollama/test|"); parallel.setEffort("low")
            check(!parallel.canEditApprovalMode && !parallel.canEditRoster && parallelCommands.count == beforeInterruptingRoute,
                  "interrupting solo chat allowed mid-turn configuration")
            try event(["event":"state", "chat":"B", "busy":true, "interrupting":false, "status":"Working"])
            try event(["event":"chats", "chats":[summary("A"), summary("B")]])
            try event(["event":"catalogue", "models":[route], "folders":["/tmp"]])
        }
        parallel.stop()
        check(parallelCommands.last?["chat"] as? String == "B" && parallelCommands.last?["command"] as? String == "stop", "stop lacks selected owner")
        try event(["event":"error", "message":"Unscoped catalogue error"])
        check(parallel.busy && parallel.isBusy("B"), "global error stopped an unrelated execution")
        try event(["event":"state", "chat":"B", "busy":false, "status":"Stopped"])
        check(activity == [true, false] && !parallel.hasActiveWork, "aggregate activity failed to settle")
        // A delayed UI confirmation must still configure its captured owner.
        parallel.setApprovalMode("yolo", chat:"A")
        check(parallelCommands.last?["chat"] as? String == "A" && parallelCommands.last?["approvalMode"] as? String == "yolo", "captured confirmation configured selected B")
        let beforeWorkspaceMismatch = parallelCommands.count
        parallel.setApprovalMode("yolo", chat:"A", workspace:"/tmp/old-workspace")
        check(parallelCommands.count == beforeWorkspaceMismatch, "stale workspace confirmation changed approval mode")
        parallel.setApprovalMode("yolo", chat:"A", workspace:"/tmp")
        check(parallelCommands.last?["chat"] as? String == "A" && parallelCommands.last?["expectedWorkspace"] as? String == "/tmp", "captured workspace precondition omitted")

        // Identical text is not an acknowledgement. Old snapshots and delayed
        // entries must never settle a new submission with the same wording.
        try focus("A")
        parallel.draft = "Continue"; parallel.send()
        let firstContinueRequest = parallelCommands.last?["request"] as! String
        let oldContinue: [String: Any] = ["id":"old-continue", "kind":"user", "text":"Continue", "route":"ollama/test", "isError":false, "changedFiles":[], "clientRequest":firstContinueRequest]
        try event(["event":"entry", "chat":"A", "entry":oldContinue])
        try event(["event":"state", "chat":"A", "busy":false, "status":"Ready"])
        parallel.draft = "Continue"; parallel.send()
        let secondContinueRequest = parallelCommands.last?["request"] as! String
        check(firstContinueRequest != secondContinueRequest, "submissions reused request identity")
        try focus("B")
        try focus("A", busy:true, rows:[oldContinue])
        try event(["event":"entry", "chat":"A", "entry":oldContinue])
        parallel.draft = "New draft"
        check(!parallel.canSteer, "historical identical text acknowledged a pending submission")
        try event(["event":"rejected", "chat":"A", "busy":false, "interrupting":false, "message":"Continue rejected"])
        check(parallel.draft == "Continue\n\nNew draft", "old snapshot swallowed rejected identical submission")
        parallel.draft = ""
        // Snapshot acknowledgement also uses the durable request token.
        parallel.draft = "Continue"; parallel.send()
        var acceptedContinue = oldContinue
        acceptedContinue["id"] = "new-continue"; acceptedContinue["clientRequest"] = parallelCommands.last?["request"]
        try focus("B")
        try focus("A", busy:true, rows:[oldContinue, acceptedContinue])
        try event(["event":"error", "chat":"A", "message":"Failed after accepting new Continue"])
        check(parallel.draft.isEmpty, "matching snapshot request failed to settle accepted input")

        // Inspector requests survive navigation and settle in their parent.
        try focus("A", rows:[userA, replyA])
        parallel.configureTeam(enabled:true, members:[memberSpec])
        let parallelTeam = parallelCommands.last?["request"] as! String
        parallel.openSideChat(choice:"ollama/test|", effort:"")
        let parallelSide = parallelCommands.last?["request"] as! String
        parallel.refreshChanges()
        let parallelChanges = parallelCommands.last?["request"] as! String
        parallel.refreshChanges()
        try focus("B", rows:[userB, replyB])
        try event(["event":"team", "chat":"A", "request":parallelTeam, "team":roster("ready")])
        try event(["event":"side", "chat":"A", "request":parallelSide, "side":side("parallel-side")])
        try event(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":parallelChanges, "changes":["files":[], "truncated":false]])
        let followupChanges = parallelCommands.last?["request"] as! String
        check(parallelCommands.last?["chat"] as? String == "A" && followupChanges != parallelChanges, "background inspection refresh targeted selected chat")
        try event(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":followupChanges, "changes":["files":[], "truncated":false]])
        check(parallel.team == nil && parallel.sideChat == nil && parallel.gitChanges == nil, "background inspector contaminated B")
        try focus("A", rows:[userA, replyA])
        check(parallel.team != nil && parallel.teamRequest == nil && parallel.sideChat?.id == "parallel-side" && !parallel.sideOpening && parallel.gitChanges != nil, "selection lost settled background inspector state")
        let boundedReply: [String: Any] = ["id":"bounded-reply", "kind":"assistant", "text":String(repeating:"x", count:8000), "textOffset":9000, "route":"ollama/test", "isError":false, "changedFiles":[]]
        var boundedSide = side("parallel-side")
        boundedSide["entries"] = [boundedReply]
        try event(["event":"side", "chat":"A", "request":parallelSide, "side":boundedSide])
        let beforeBoundedDelta = parallelCommands.count
        try event(["event":"side_delta", "chat":"A", "request":parallelSide, "side":"parallel-side", "id":"bounded-reply", "offset":16995, "text":"xxxxx more"])
        check(parallel.sideChat?.entries.last?.text == String(repeating:"x", count:8000) + " more", "bounded snapshot delta lost base offset")
        try event(["event":"side_delta", "chat":"A", "request":parallelSide, "side":"parallel-side", "id":"bounded-reply", "offset":17000, "text":" more"])
        check(parallelCommands.count == beforeBoundedDelta && parallel.sideChat?.entries.last?.text.count == 8005, "bounded-tail delta duplicated text or repeatedly reselected")
        parallel.sideDraft = "A side send"; parallel.sendSide()
        try focus("B", rows:[userB, replyB])
        try event(["event":"side_accepted", "chat":"A", "request":parallelSide, "side":"parallel-side", "id":"accepted-side"])
        try event(["event":"agents", "chat":"A", "agents":agentRows])
        check(parallel.isActive("A") && parallel.hasActiveWork && parallel.agents.isEmpty, "hidden agent work lost restart protection")
        try focus("A", rows:[userA, replyA])
        check(parallel.pendingSideText == nil && parallel.sideDraft.isEmpty, "background side acknowledgement left duplicate draft")
        parallel.sideDraft = "A unaccepted side"; parallel.sendSide()
        parallel.draft = "A disconnect input"; parallel.send()
        try focus("B", rows:[userB, replyB])
        parallel.draft = "B disconnect input"; parallel.addAttachments([attachmentURL]); parallel.send()
        parallel.disconnected("Transport gone")
        check(!parallel.hasActiveWork && !parallel.connected && parallel.draft.contains("B disconnect input") && parallel.attachments.count == 1, "disconnect failed to settle visible owner")
        try focus("A", rows:[userA, replyA])
        check(!parallel.busy && parallel.approval == nil && parallel.draft.contains("A disconnect input") && parallel.sideDraft == "A unaccepted side", "disconnect lost hidden input or left hidden work active")
        check(parallel.hasUnsentDrafts && parallel.turnStartedAt == nil, "disconnect lost aggregate draft protection or clock cleanup")
        observation.cancel()

        // Background processes are per-chat inspector state that never blocks quit or updates.
        var processCommands: [[String: Any]] = []
        let procs = ChatModel(sendCommand: { processCommands.append($0); return true }, uptime: { clock }, preferences: preferences)
        func processEvent(_ payload: [String: Any]) throws {
            procs.consume(try JSONSerialization.data(withJSONObject: payload) + Data([10]))
        }
        try processEvent(["event":"catalogue", "models":[route], "folders":["/tmp"]])
        try processEvent(["event":"chats", "chats":[summary("A"), summary("B")]])
        try processEvent(["event":"ready"])
        procs.select("A")
        try processEvent(["event":"selected", "id":"A", "chat":"A", "entries":[], "busy":false, "interrupting":false, "status":"Ready", "usage":0])
        let runningRow: [String: Any] = ["id":"p1", "pid":4242, "command":"npm run dev", "workspace":"/tmp", "owner":"Sol", "route":"ollama/test",
            "account":"", "memberID":"m1", "status":"running", "started":1000.0, "output":"ready on :3000\n", "truncated":true]
        let sparseRow: [String: Any] = ["id":"p2", "pid":4243, "command":"make test", "workspace":"/tmp", "owner":"Test", "route":"ollama/test",
            "status":"exited", "code":2, "started":900, "output":"", "truncated":false]
        let brokenRow: [String: Any] = ["id":"p3", "pid":"not a pid", "status":7]
        try processEvent(["event":"processes", "chat":"A", "processes":[runningRow, brokenRow, sparseRow], "notice":"One process could not be read."])
        check(procs.processes.map(\.id) == ["p1", "p2"] && procs.processesNotice == "One process could not be read.", "processes snapshot dropped rows or notice")
        check(procs.processes[0].running && procs.processes[0].truncated && procs.processes[0].memberID == "m1" && procs.processes[0].ended == nil, "running process decoded wrongly")
        check(procs.processes[1].failed && procs.processes[1].account == nil && procs.processes[1].stoppedBy == nil && procs.processes[1].ended == nil, "sparse process lost optional fields")
        check(procs.processes[1].statusText() == "Failed (exit 2) · 0s" && procs.runningProcessCount == 1, "process status or running count wrong")
        check(!procs.hasActiveWork && !procs.isActive("A"), "running background process blocked quit or update")
        try processEvent(["event":"processes", "chat":"B", "processes":[["id":"p1", "pid":7, "command":"tail -f log", "workspace":"/tmp", "owner":"Test",
            "route":"ollama/test", "status":"stopped", "code":-15, "started":10, "ended":145, "output":"", "truncated":false, "stoppedBy":"user"]]])
        check(procs.processes.map(\.command) == ["npm run dev", "make test"] && procs.processesNotice == "One process could not be read.", "background chat processes replaced selected chat")
        procs.select("B")
        try processEvent(["event":"selected", "id":"B", "chat":"B", "entries":[], "busy":false, "interrupting":false, "status":"Ready", "usage":0])
        check(procs.processes.count == 1 && procs.processes[0].stoppedBy == "user" && procs.processes[0].statusText() == "Stopped · 2m 15s" && procs.processesNotice.isEmpty, "background chat processes not kept per chat")
        let beforeFinishedStop = processCommands.count
        procs.stopProcess("p1")
        check(processCommands.count == beforeFinishedStop, "stop sent for a finished process")
        procs.select("A")
        try processEvent(["event":"selected", "id":"A", "chat":"A", "entries":[], "busy":false, "interrupting":false, "status":"Ready", "usage":0])
        procs.refreshProcesses()
        check(processCommands.last?["command"] as? String == "processes" && processCommands.last?["chat"] as? String == "A" && processCommands.last?["id"] as? String == "A", "refresh lacks processes command or owner")
        check(procs.processesNotice == "One process could not be read.", "a poll cleared the notice")
        let unchanged = procs.processes
        var republished = 0
        let watcher = procs.objectWillChange.sink { republished += 1 }
        try processEvent(["event":"processes", "chat":"A", "processes":[runningRow, sparseRow]])
        check(procs.processes == unchanged && procs.processesNotice == "One process could not be read." && republished == 0,
              "an unchanged snapshot without a notice republished Chat or cleared the notice")
        watcher.cancel()
        procs.refreshProcesses(userInitiated: true)
        check(procs.processesNotice.isEmpty && processCommands.last?["command"] as? String == "processes", "refresh button kept a stale notice")
        try processEvent(["event":"processes", "chat":"A", "processes":[runningRow, sparseRow], "notice":"That process has already finished."])
        procs.stopProcess("p1")
        let stopCommand = processCommands.last
        check(stopCommand?["command"] as? String == "stop_process" && stopCommand?["process"] as? String == "p1" && stopCommand?["chat"] as? String == "A", "stop_process command malformed")
        check(procs.processes[0].status == "stopping" && procs.runningProcessCount == 1 && !procs.hasActiveWork && procs.processesNotice.isEmpty, "stopping process state wrong")
        procs.clearFinishedProcesses()
        check(processCommands.last?["command"] as? String == "clear_processes" && processCommands.last?["chat"] as? String == "A", "clear_processes command malformed")
        try processEvent(["event":"processes", "chat":"A", "processes":[]])
        check(procs.processes.isEmpty && procs.processesNotice.isEmpty && procs.runningProcessCount == 0, "empty processes snapshot did not clear the list")
        let beforeEmptyClear = processCommands.count
        procs.clearFinishedProcesses()
        check(processCommands.count == beforeEmptyClear, "clear sent with nothing finished")
        let signalled = try JSONDecoder().decode(ChatProcess.self, from: JSONSerialization.data(withJSONObject:
            ["id":"p9", "command":"sleep 30", "status":"exited", "code":-9, "started":0, "ended":4]))
        check(signalled.failed && signalled.statusText() == "Failed (signal 9) · 4s", "a signal death read as an exit code")
        try processEvent(["event":"processes", "chat":"A", "processes":[runningRow]])
        procs.primeChangesActivity()
        let beforeLive = processCommands.count
        procs.noteCompletedFileTools(now: 50)
        check(processCommands.count == beforeLive, "unchanged transcript refreshed changes")
        func toolEntry(_ id: String, _ name: String, _ detail: String, _ files: [String], _ member: String? = nil, _ memberName: String? = nil) -> ChatEntry {
            ChatEntry(id: id, kind: "tool", text: "", route: "ollama/test", tool: name, detail: detail, isError: false, changedFiles: files, memberID: member, memberName: memberName)
        }
        procs.entries = [toolEntry("running", "run_shell", "Running\u{2026}", [])]
        procs.noteCompletedFileTools(now: 51)
        check(processCommands.count == beforeLive, "in-flight shell refreshed changes")
        procs.entries = [toolEntry("running", "run_shell", "Finished", [])]
        procs.noteCompletedFileTools(now: 52)
        check(processCommands.count == beforeLive + 1 && processCommands.last?["command"] as? String == "inspect_git" && processCommands.last?["id"] as? String == "A", "completed shell did not refresh changes")
        let firstLive = processCommands.last?["request"] as! String
        try processEvent(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":firstLive, "changes":["files":[], "truncated":false]])
        check(procs.gitChanges?.commits.isEmpty == true && !procs.gitChangesLoading, "legacy changes payload did not decode")
        procs.entries.append(toolEntry("patch", "apply_patch", "Applied", ["A.swift"], "m-old", "Old"))
        procs.noteCompletedFileTools(now: 53)
        procs.flushScheduledChanges(now: 54)
        check(processCommands.count == beforeLive + 1, "throttled refresh flooded inspect_git")
        procs.flushScheduledChanges(now: 55)
        check(processCommands.count == beforeLive + 2 && processCommands.last?["command"] as? String == "inspect_git", "coalesced refresh did not run after the interval")
        let secondLive = processCommands.last?["request"] as! String
        try processEvent(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":secondLive, "changes":["files":[], "truncated":false]])
        procs.entries.append(toolEntry("read", "read_file", "Done", ["B.swift"], "m-old", "Old"))
        procs.noteCompletedFileTools(now: 58)
        check(processCommands.count == beforeLive + 3, "a finished edit outside patch and shell did not refresh")
        let thirdLive = processCommands.last?["request"] as! String
        try processEvent(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":thirdLive, "changes":["files":[], "truncated":false]])
        procs.entries.append(toolEntry("later", "apply_patch", "Applied", ["A.swift"], "m-new", "New"))
        procs.noteCompletedFileTools(now: 59)
        check(processCommands.count == beforeLive + 3 && procs.changesActivityDirty, "an edit inside the interval was sent immediately")
        check(procs.fileAuthors()["A.swift"]?.memberID == "m-new" && procs.fileAuthors()["A.swift"]?.name == "New", "latest member did not win the path")
        check(procs.fileAuthors()["B.swift"]?.name == "Old", "an earlier path lost its author")
        check(procs.fileAuthors()["missing.swift"] == nil, "an untouched path was attributed")
        let beforeIdle = processCommands.count
        procs.flushScheduledChanges(now: 60.5)
        check(processCommands.count == beforeIdle + 1 && processCommands.last?["command"] as? String == "inspect_git", "a throttled edit never refreshed")
        let idleLive = processCommands.last?["request"] as! String
        try processEvent(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":idleLive, "changes":["files":[], "truncated":false]])
        let beforeTrail = processCommands.count
        try processEvent(["event":"state", "chat":"A", "busy":true])
        procs.inspectorVisible = true; procs.inspectorTab = .changes
        check(procs.pollChangesActivity(chat: "A", workspace: "/tmp", now: 61), "idle sample stopped a live pane's task")
        check(processCommands.count == beforeTrail, "idle poll made a Git request")
        // The last completion arrives after the idle sample, with no later event to re-arm a task.
        procs.entries.append(toolEntry("trail", "apply_patch", "Applied", ["C.swift"], "m-trail", "Trail"))
        check(procs.pollChangesActivity(chat: "A", workspace: "/tmp", now: 63), "live polling stopped after trailing completion")
        check(processCommands.count == beforeTrail + 1 && processCommands.last?["command"] as? String == "inspect_git" && processCommands.last?["id"] as? String == "A", "trailing refresh waited for another tool or the end of the turn")
        let trailRequest = processCommands.last?["request"] as! String
        try processEvent(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":trailRequest, "changes":["files":[], "truncated":false]])
        check(procs.fileAuthors()["C.swift"]?.memberID == "m-trail", "the trailing edit lost its author")
        let beforeDue = processCommands.count
        procs.entries.append(toolEntry("due", "run_shell", "Finished", []))
        procs.inspectorVisible = false
        check(!procs.pollChangesActivity(chat: "A", workspace: "/tmp", now: 66) && processCommands.count == beforeDue, "hidden pane kept polling")
        procs.inspectorVisible = true; procs.inspectorTab = .agents
        check(!procs.pollChangesActivity(chat: "A", workspace: "/tmp", now: 66) && processCommands.count == beforeDue, "inactive tab kept polling")
        procs.inspectorTab = .changes
        let clockA = procs.changesActivity
        procs.selectedID = "B"
        check(procs.changesActivity !== clockA, "two chats shared a refresh clock")
        check(!procs.pollChangesActivity(chat: "A", workspace: "/tmp", now: 66) && processCommands.count == beforeDue, "old task polled a different chat in the same workspace")
        procs.selectedID = "A"
        check(procs.changesActivity === clockA, "chat selection lost its refresh clock")
        check(procs.pollChangesActivity(chat: "A", workspace: "/tmp", now: 66) && processCommands.count == beforeDue + 1 && processCommands.last?["id"] as? String == "A", "completed edit failed to refresh after showing the pane")
        let dueRequest = processCommands.last?["request"] as! String
        try processEvent(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":dueRequest, "changes":["files":[], "truncated":false]])
        try processEvent(["event":"state", "chat":"A", "busy":false])
        check(!procs.pollChangesActivity(chat: "A", workspace: "/tmp", now: 70), "idle turn kept polling")
        procs.refreshChanges()
        let commitRequest = processCommands.last?["request"] as! String
        let commitFile: [String: Any] = ["path":"A.swift", "status":"M", "added":3, "deleted":1, "binary":false, "diff":"+now"]
        let commitRow: [String: Any] = ["hash":String(repeating: "ab", count: 20), "subject":"Keep the edit", "author":"Ada", "time":"2026-10-11T00:04:00Z", "files":[commitFile], "truncated":false]
        try processEvent(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":commitRequest, "changes":["files":[commitFile], "truncated":false, "commits":[commitRow]]])
        check(procs.gitChanges?.commits.count == 1 && procs.gitChanges?.commits.first?.subject == "Keep the edit" && procs.gitChanges?.commits.first?.files.first?.added == 3 && procs.gitChanges?.files.first?.added == 3, "commit payload did not decode")
        procs.refreshChanges(now: 100)
        let slowRead = processCommands.last?["request"] as! String
        procs.scheduleChangesRefresh(now: 103)
        procs.scheduleChangesRefresh(now: 104)
        try processEvent(["event":"git_changes", "chat":"A", "workspace":"/tmp", "request":slowRead, "changes":["files":[commitFile], "truncated":true]])
        check(procs.gitChanges?.truncated == true && !procs.gitChangesLoading && procs.changesActivityDirty, "edits starved a slow live snapshot")
        let beforeFlush = processCommands.count
        procs.flushScheduledChanges(now: 105)
        procs.flushScheduledChanges(now: 106)
        check(processCommands.count == beforeFlush + 1, "live edits did not coalesce into one follow-up")
        procs.disconnected("Transport gone")
        check(procs.processes.isEmpty && procs.processesNotice.contains("may still be running"), "disconnect kept rows or hid possible orphans")
        let largeEntries: [[String: Any]] = (0..<5000).map { index in
            ["id":"large-\(index)", "kind":"tool", "text":String(repeating: "tool output 🐈 ", count: 128),
             "route":"test", "isError":false, "changedFiles":[]]
        }
        let largeLine = try JSONSerialization.data(withJSONObject: ["event":"selected", "id":"large", "entries":largeEntries]) + Data([10])
        // The worker's pipe delivers a snapshot line in 16 KB reads. Each byte
        // must be searched once: rescanning the buffer per read took minutes
        // on a 35 MB transcript and would exceed this binary's time limit.
        func pipeReads(_ data: Data) -> [Data] {
            stride(from: 0, to: data.count, by: 16_384).map { data.subdata(in: $0 ..< min($0 + 16_384, data.count)) }
        }
        let began = ProcessInfo.processInfo.systemUptime
        let reader = ChatEventReader()
        var applySeconds: TimeInterval = 0
        var mainQueueRan = false
        DispatchQueue.main.async { mainQueueRan = true }
        let reads = pipeReads(largeLine)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            for read in reads.dropLast() { reader.consume(read) { _ in fatalError("partial line applied") } }
            reader.consume(reads.last!) { parsed in
                let start = ProcessInfo.processInfo.systemUptime
                model.apply(parsed)
                applySeconds = ProcessInfo.processInfo.systemUptime - start
                check(mainQueueRan, "snapshot decoder blocked main queue")
                continuation.resume()
            }
        }
        print("Large snapshot total seconds: \(ProcessInfo.processInfo.systemUptime - began); main actor apply seconds: \(applySeconds)")
        check(model.entries.count == 5000 && model.entries.last?.id == "large-4999", "large transcript lost entries")
        // Lines split anywhere, several share a read, and a partial line waits for its newline.
        var framer = ChatLineFramer()
        let small = Data("{\"a\":1}\n\n{\"b\":2}\n".utf8)
        var framed: [Data] = []
        let framingBegan = ProcessInfo.processInfo.systemUptime
        for read in pipeReads(small + largeLine + Data("{\"c\":3}\n{\"d\"".utf8)) { framed += framer.lines(appending: read) }
        let framingSeconds = ProcessInfo.processInfo.systemUptime - framingBegan
        check(framed == [Data("{\"a\":1}".utf8), Data(), Data("{\"b\":2}".utf8), largeLine.dropLast(), Data("{\"c\":3}".utf8)],
              "framing split, merged or lost lines")
        check(framer.lines(appending: Data()).isEmpty && framer.lines(appending: Data(":4}\n".utf8)) == [Data("{\"d\":4}".utf8)],
              "a partial line was not held for its newline")
        check(framingSeconds < 2, "framing \(largeLine.count) bytes in pipe-sized reads took \(framingSeconds) s")
        var bytewise = ChatLineFramer(), single: [Data] = []
        for byte in small { single += bytewise.lines(appending: Data([byte])) }
        check(single == [Data("{\"a\":1}".utf8), Data(), Data("{\"b\":2}".utf8)], "byte-sized reads lost a line boundary")
        let ordered = try JSONSerialization.data(withJSONObject: ["event":"delta", "chat":"large", "id":"large-4999", "text":"after snapshot", "offset":model.entries.last!.text.unicodeScalars.count]) + Data([10])
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            reader.consume(largeLine + ordered) { parsed in
                model.apply(parsed)
                if parsed.event["event"] as? String == "delta" { continuation.resume() }
            }
        }
        check(model.entries.last!.text.hasSuffix("after snapshot"), "reader reordered snapshot and delta")
        let paneSnapshot = try JSONSerialization.data(withJSONObject: ["event":"snapshot", "chat":"large", "entries":largeEntries])
        let parsedPane = ChatParsedEvent(line: paneSnapshot)!
        check((parsedPane.fields["entries"] as? [ChatEntry])?.count == 5000, "pane snapshot decoding fell back to the main actor")
        let preparedBoard = ChatParsedEvent(line: Data(#"{"event":"blackboard","chat":"large","blackboard":{"posts":[],"attachments":[],"limits":{"posts":96,"bodyBytes":16384,"boardBytes":524288,"usedBytes":0,"attachments":24,"attachmentBytes":20971520}}}"#.utf8))!
        check(preparedBoard.fields["blackboard"] is ChatBlackboardSnapshot, "Blackboard decoding fell back to the main actor")
        let preparedGit = ChatParsedEvent(line: Data(#"{"event":"git_changes","changes":{"files":[],"truncated":true}}"#.utf8))!
        check((preparedGit.fields["changes"] as? ChatChanges)?.truncated == true, "Git changes were not prepared by the event reader")
        let preparedStatus = ChatParsedEvent(line: Data(#"{"event":"git_status","status":{"branch":"main","files":100,"filesPartial":true,"added":8,"deleted":4,"ahead":1}}"#.utf8))!
        check((preparedStatus.fields["status"] as? ChatGitStatus)?.filesPartial == true, "Partial Git counts lost their marker")

        // The Team Blackboard is per-chat inspector state: snapshots, correlated commands, no active work.
        var boardCommands: [[String: Any]] = []
        let boards = ChatModel(sendCommand: { boardCommands.append($0); return true }, uptime: { clock }, preferences: preferences)
        func boardEvent(_ payload: [String: Any]) throws {
            boards.consume(try JSONSerialization.data(withJSONObject: payload) + Data([10]))
        }
        try boardEvent(["event":"catalogue", "models":[route], "folders":["/tmp"]])
        try boardEvent(["event":"chats", "chats":[summary("A"), summary("B")]])
        try boardEvent(["event":"ready"])
        boards.select("A")
        try boardEvent(["event":"selected", "id":"A", "chat":"A", "entries":[], "busy":false, "interrupting":false, "status":"Ready", "usage":0])
        boards.refreshBlackboard()
        check(boardCommands.last?["command"] as? String == "blackboard" && boardCommands.last?["chat"] as? String == "A", "refresh lacks blackboard command or owner")
        func post(_ id: String, _ key: String, author: String = "m1", category: String = "note", updated: String) -> [String: Any] {
            ["id":id, "author":author, "authorName":author == "user" ? "You" : "Sol", "route":"ollama/test", "key":key,
             "body":"Body " + key, "category":category, "created":updated, "updated":updated]
        }
        let limits: [String: Any] = ["posts":48, "bodyBytes":1500, "boardBytes":24000, "usedBytes":300, "attachments":24, "attachmentBytes":67108864]
        var rows = (0..<10).map { post("p\($0)", "k\($0)", updated: "2026-10-10T12:0\($0):00+00:00") }
        rows[3]["category"] = "risk"; rows.append(["id":"broken", "author":7])
        let files: [[String: Any]] = [["id":"f1", "name":"clip.mov", "kind":"video", "path":"/tmp/clip.mov", "size":64, "source":"board",
                                       "author":"m1", "authorName":"Sol", "route":"ollama/test"],
                                      ["id":"f2", "name":"shot.png", "kind":"image", "path":"/tmp/shot.png", "size":3, "source":"message", "entryID":"u1"],
                                      ["id":"bad"], ["id":"f3", "name":"spec", "kind":"url", "url":"https://example.com", "author":"user", "authorName":"You"]]
        let board: [String: Any] = ["posts":rows, "attachments":files, "omittedAttachments":0, "thumbnails":"/tmp/A/blackboard/thumbnails", "limits":limits]
        try boardEvent(["event":"blackboard", "chat":"A", "blackboard":board])
        let snapshotA = boards.blackboard.state("A").snapshot
        check(snapshotA?.posts.count == 10 && snapshotA?.attachments.map(\.id) == ["f1", "f2", "f3"], "one malformed row hid the board")
        check(snapshotA?.attachments.map(\.byUser) == [false, true, true] && snapshotA?.attachments[0].authorName == "Sol"
              && snapshotA?.attachments[0].route == "ollama/test", "attachment attribution lost")
        check(snapshotA?.latest.map(\.key) == ["k9", "k8", "k7", "k6", "k5", "k4", "k3", "k2"], "inspector must show the newest eight posts")
        check(snapshotA?.groups.map(\.category) == ["risk", "note"] && snapshotA?.attachments[0].removable == true
              && snapshotA?.attachments[1].removable == false, "categories or attachment sources wrong")
        check(!boards.hasActiveWork, "the board counted as active work")
        try boardEvent(["event":"blackboard", "chat":"B", "blackboard":["posts":[post("b1", "only-b", updated: "x")], "limits":limits]])
        check(boards.blackboard.state("A").snapshot?.posts.count == 10 && boards.blackboard.state("B").snapshot?.posts.map(\.key) == ["only-b"],
              "a background chat's board replaced the selected one")
        let request = boards.postToBlackboard(key: "", body: "Deploy after review, not before", category: "decision")
        let postCommand = boardCommands.last
        check(postCommand?["command"] as? String == "blackboard_post" && postCommand?["key"] as? String == "deploy-after-review-not"
              && postCommand?["category"] as? String == "decision" && postCommand?["request"] as? String == request && postCommand?["chat"] as? String == "A",
              "user post command malformed")
        check(boards.blackboard.state("A").request == request && !boards.hasActiveWork, "pending post not tracked or blocked quit")
        check(ChatBlackboardSnapshot.key("Release / Notes!", body: "") == "release-notes" && ChatBlackboardSnapshot.key("", body: "") == "note"
              && ChatBlackboardSnapshot.key("-- API", body: "") == "api", "key derivation wrong")
        try boardEvent(["event":"blackboard", "chat":"A", "request":"stale", "notice":"Old failure"])
        check(boards.blackboard.state("A").request == request && boards.blackboard.state("A").notice.isEmpty, "a stale reply settled the pending post")
        var acceptedBoard = board; acceptedBoard["posts"] = Array(rows.dropLast()) + [post("p10", "deploy-after-review-not", author: "user", updated: "2026-10-10T13:00:00+00:00")]
        try boardEvent(["event":"blackboard", "chat":"A", "request":request ?? "", "blackboard":acceptedBoard])
        let settled = boards.blackboard.state("A")
        check(settled.request == nil && settled.settled == request && settled.settledOK && settled.snapshot?.latest.first?.byUser == true, "accepted post not settled")
        let full = boards.postToBlackboard(key: "more", body: "Another", category: "note")
        try boardEvent(["event":"blackboard", "chat":"A", "request":full ?? "", "blackboard":acceptedBoard, "notice":"The Blackboard is full."])
        check(!boards.blackboard.state("A").settledOK && boards.blackboard.state("A").notice == "The Blackboard is full."
              && boards.blackboard.state("A").snapshot?.posts.count == 11, "a refused post lost its notice or the board")
        boards.removeBlackboardPost(post: "p3")
        check(boardCommands.last?["command"] as? String == "blackboard_remove" && boardCommands.last?["post"] as? String == "p3", "remove command malformed")
        boards.detachFromBlackboard(attachment: "f1")
        check(boardCommands.last?["command"] as? String == "blackboard_detach" && boardCommands.last?["attachment"] as? String == "f1", "detach command malformed")
        boards.linkToBlackboard(url: " https://example.com/spec ")
        check(boardCommands.last?["command"] as? String == "blackboard_attach" && boardCommands.last?["url"] as? String == "https://example.com/spec", "link command malformed")
        try boardEvent(["event":"blackboard", "chat":"A", "blackboard":NSNull(), "notice":"Invalid saved Blackboard."])
        check(boards.blackboard.state("A").snapshot == nil && boards.blackboard.state("A").notice == "Invalid saved Blackboard.", "invalid board kept a stale snapshot")
        let sentBefore = boardCommands.count
        boards.disconnected("Transport gone")
        check(boards.blackboard.state("A") == ChatBlackboardState(), "disconnect kept board state")
        check(boards.postToBlackboard(key: "x", body: "offline", category: "note") == nil && boardCommands.count == sentBefore
              && boards.blackboard.state("A").notice == "Chat is disconnected.", "offline post was sent or silent")
        model.detachFolder(from: "/tmp", "/var/tmp/shared")
        check(commands.last?["command"] as? String == "detach_workspace" && commands.last?["workspace"] as? String == "/tmp" &&
              commands.last?["folder"] as? String == "/var/tmp/shared", "disconnect command malformed")
        // Git metadata pages must be isolated by chat, workspace and request.
        var gitCommands: [[String: Any]] = []
        let gitModel = ChatModel(sendCommand: { gitCommands.append($0); return true }, preferences: preferences)
        gitModel.connected = true
        gitModel.chats = [railChat("A", "today", workspace: "/tmp"), railChat("B", "today", workspace: "/other")]
        gitModel.selectedID = "A"
        func gitEvent(_ value: [String: Any]) throws { gitModel.consume(try JSONSerialization.data(withJSONObject: value) + Data([10])) }
        let repo: [String: Any] = ["host":"github.com", "owner":"test", "name":"repo", "url":"https://github.com/test/repo"]
        let commitA: [String: Any] = ["hash":"a", "subject":"First", "author":"Test", "time":"today"]
        let commitB: [String: Any] = ["hash":"b", "subject":"Second", "author":"Test", "time":"today"]
        var gitPage: [String: Any] = ["root":"/tmp", "head":"head", "branch":"main", "upstream":"origin/main", "repository":repo,
                                    "commits":[commitA], "nextCursor":["head":"head", "upstream":"upstream", "root":"/tmp", "repository":"https://github.com/test/repo", "offset":20], "truncated":false]
        gitModel.refreshGitOverview()
        let initialGitRequest = gitModel.gitOverview.request!
        gitModel.refreshGitOverview()
        check(gitCommands.count == 1, "Concurrent Git refresh was not coalesced")
        try gitEvent(["event":"git_overview", "chat":"A", "workspace":"/wrong", "request":initialGitRequest, "overview":gitPage])
        check(gitModel.gitOverview.request == initialGitRequest && gitModel.gitOverview.snapshot == nil, "Wrong workspace Git result was accepted")
        try gitEvent(["event":"git_overview", "chat":"A", "workspace":"/tmp", "request":"stale", "overview":gitPage])
        check(gitModel.gitOverview.snapshot == nil, "Stale Git request was accepted")
        try gitEvent(["event":"git_overview", "chat":"A", "workspace":"/tmp", "request":initialGitRequest, "overview":gitPage])
        check(gitModel.gitOverview.snapshot?.commits.count == 1 && gitModel.gitOverview.request == nil, "Git snapshot failed to settle")
        gitModel.refreshGitOverview(more: true)
        let nextGitRequest = gitModel.gitOverview.request!
        check((gitCommands.last?["cursor"] as? [String: Any])?["offset"] as? Int == 20, "Git page cursor was lost")
        gitPage["commits"] = [commitA, commitB]; gitPage["nextCursor"] = NSNull()
        try gitEvent(["event":"git_overview", "chat":"A", "workspace":"/tmp", "request":nextGitRequest, "overview":gitPage])
        check(gitModel.gitOverview.snapshot?.commits.map(\.hash) == ["a", "b"], "Git page append duplicated or lost commits")
        gitModel.gitOverview.snapshot?.nextCursor = ChatGitCommitCursor(head: "head", upstream: "upstream", root: "/tmp", repository: "https://github.com/test/repo", offset: 40)
        gitModel.refreshGitOverview(more: true)
        let remoteChangeRequest = gitModel.gitOverview.request!
        var changedPage = gitPage
        changedPage["repository"] = ["host":"github.com", "owner":"test", "name":"changed", "url":"https://github.com/test/changed"]
        try gitEvent(["event":"git_overview", "chat":"A", "workspace":"/tmp", "request":remoteChangeRequest, "overview":changedPage])
        check(gitModel.gitOverview.snapshot?.repository?.url == "https://github.com/test/repo" && !gitModel.gitOverview.notice.isEmpty,
              "Changing remote appended old commits under another repository")
        gitModel.refreshPullRequests()
        let pullsRequest = gitModel.gitOverview.pullRequest!
        let pull: [String: Any] = ["number":1,"title":"PR","url":"https://github.com/test/repo/pull/1","branch":"topic","author":"Test","draft":false]
        try gitEvent(["event":"git_pull_requests", "chat":"A", "workspace":"/tmp", "request":pullsRequest,
                      "pullRequests":["items":[pull],"repository":repo,"nextCursor":NSNull(),"notice":""]])
        check(gitModel.gitOverview.pullRequests?.items.count == 1, "PR page was not decoded")
        gitModel.selectedID = "B"
        check(gitModel.gitOverview.snapshot == nil && gitModel.gitOverview.pullRequests == nil, "Git metadata leaked into another chat")
        gitModel.selectedID = "A"
        check(gitModel.gitOverview.snapshot?.commits.count == 2, "Returning to a chat lost its Git metadata")
        gitModel.resetInspector()
        check(gitModel.gitOverview.snapshot == nil && gitModel.gitOverview.request == nil, "Disconnect retained Git metadata requests")

        let stoppingMember: [String: Any] = ["id":"member", "name":"Member", "label":"Test", "choice":"test|", "route":"test", "account":"", "effort":"", "responsibility":"", "status":"working", "nextStep":"", "contributions":1, "memberStoppedByUser":true]
        let controlsSnapshot: [String: Any] = ["enabled":true, "status":"working", "members":[stoppingMember]]
        gitModel.team = try decoder.decode(ChatTeamSnapshot.self, from: JSONSerialization.data(withJSONObject: controlsSnapshot))
        check(gitModel.team?.members.first?.statusLabel == "Stopping…", "Stopped member flag did not decode or show Stopping")
        gitModel.controlTeamMember("member", start: false)
        check(gitCommands.last?["command"] as? String == "team_member_stop" && gitCommands.last?["id"] as? String == "A", "Member stop did not carry its owning chat")
        let stopRequest = gitModel.teamRequest!
        try gitEvent(["event":"team", "chat":"A", "request":stopRequest, "team":controlsSnapshot])
        check(gitModel.teamRequest == nil, "Member stop acknowledgment did not settle")
        gitModel.controlTeamMember("member", start: true)
        check(gitCommands.last?["command"] as? String == "team_member_start", "Member play did not issue a start")

        // Two panes share the worker/session store, never the selected view.
        var paneCommands: [[String: Any]] = []
        let shared = ChatModel(sendCommand: { paneCommands.append($0); return true }, preferences: preferences)
        func paneEvent(_ raw: [String: Any]) throws {
            shared.consume(try JSONSerialization.data(withJSONObject: raw) + Data([10]))
        }
        try paneEvent(["event":"catalogue", "models":[route], "folders":["/tmp"]])
        try paneEvent(["event":"chats", "chats":[summary("A"), summary("B")]])
        try paneEvent(["event":"ready"])
        try paneEvent(["event":"selected", "id":"B", "entries":[], "busy":false])
        shared.observe(chats: ["A", "B"])
        let paneA = shared.paneModel(for: "A"), paneB = shared.paneModel(for: "B")
        check(paneA.rootModel === shared && paneB.rootModel === shared, "Sidebar search must use the shared model")
        paneA.rootModel.searchTranscripts("needle")
        let searchID = paneCommands.last?["request"] as! String
        check(paneCommands.last?["command"] as? String == "search_transcripts", "Sidebar search did not reach the worker")
        try paneEvent(["event":"transcript_search", "request":"stale", "results":[["chat":"A", "entry":"old", "title":"Old", "excerpt":"old"]]])
        check(shared.searchResults.isEmpty && shared.searchPending, "Stale search result displaced the latest request")
        try paneEvent(["event":"transcript_search", "request":searchID, "results":[["chat":"A", "entry":"hit", "title":"A", "excerpt":"needle"]]])
        check(shared.searchResults.first?.entry == "hit" && !shared.searchPending, "Search response did not settle")
        shared.openSearchResult(shared.searchResults[0])
        try paneEvent(["event":"selected", "id":"A", "entries":[], "busy":false])
        check(paneA.jumpRequest?.id == "hit", "Search result did not request the matched pane row")
        shared.select("B")
        try paneEvent(["event":"selected", "id":"B", "entries":[], "busy":false])
        try paneEvent(["event":"snapshot", "chat":"A", "entries":[], "busy":false])
        try paneEvent(["event":"team_tasks", "chat":"A", "tasks":[["id":"t1", "title":"Inspect", "owner":"member", "status":"blocked"]]])
        check(paneA.teamTasks.first?.status == "blocked" && paneB.teamTasks.isEmpty, "Team task snapshot crossed pane ownership")
        try paneEvent(["event":"team_tasks", "chat":"A", "tasks":[["id":"t1", "title":"Inspect", "owner":"member", "status":"blocked",
            "setBy":["id":"member", "name":"Sol"], "updated":"2026-10-27T20:00:00+00:00",
            "pins":[["id":"p1", "kind":"entry", "ref":"e1", "label":"Sol: found it", "by":["id":"user", "name":"You"], "at":"2026-10-27T20:00:00+00:00"]],
            "history":[["owner":"old", "name":"Kimi", "at":"2026-10-27T19:00:00+00:00", "by":["id":"user", "name":"You"], "entry":"e0"]]]]])
        check(paneA.teamTasks.first?.setBy?.name == "Sol" && paneA.teamTasks.first?.pinList.first?.ref == "e1"
              && paneA.teamTasks.first?.handovers.first?.entry == "e0", "Team task pins and hand-overs did not decode")
        paneA.draft = "From A"; paneB.draft = "From B"
        paneA.attachments = [ChatAttachment(id: "note", name: "Note", path: "/tmp/note.txt", kind: "text", size: 10)]
        var alternateRoute = route
        alternateRoute["id"] = "ollama/other|"; alternateRoute["route"] = "ollama/other"
        try paneEvent(["event":"catalogue", "models":[route, alternateRoute], "folders":["/tmp"]])
        paneA.setSelection("ollama/other|", effort: "high")
        check(paneCommands.last?["choice"] as? String == "ollama/other|" && paneCommands.last?["chat"] as? String == "A",
              "Initial model switch did not target the draft owner")
        var reconfiguredA = summary("A")
        reconfiguredA["route"] = "ollama/other"
        try paneEvent(["event":"snapshot", "chat":"A", "entries":[], "busy":false])
        try paneEvent(["event":"chats", "chats":[reconfiguredA, summary("B")]])
        check(paneA.selectedRoute?.id == "ollama/other|" && paneA.draft == "From A", "Solo model switch cleared the draft")
        paneA.setFolder("/tmp/project")
        check(paneCommands.last?["workspace"] as? String == "/tmp/project" && paneCommands.last?["chat"] as? String == "A",
              "Initial workspace switch did not target the draft owner")
        reconfiguredA["workspace"] = "/tmp/project"
        try paneEvent(["event":"snapshot", "chat":"A", "entries":[], "busy":false])
        try paneEvent(["event":"chats", "chats":[reconfiguredA, summary("B")]])
        check(paneA.selected?.workspace == "/tmp/project" && paneA.draft == "From A" && paneA.attachments.first?.id == "note",
              "Workspace switch did not retain the draft and attachment")
        paneA.send()
        check(paneCommands.last?["chat"] as? String == "A" && paneA.busy && !paneB.busy, "Pane send crossed ownership")
        check(paneB.draft == "From B" && shared.selectedID == "B", "Pane A send stole focus or B draft")
        let paneRequest = paneCommands.last?["request"] as! String
        try paneEvent(["event":"entry", "chat":"A", "entry":["id":"pane-user", "kind":"user", "text":"From A", "route":"ollama/test", "isError":false, "changedFiles":[], "clientRequest":paneRequest]])
        check(paneA.draft.isEmpty && paneA.attachments.isEmpty && paneB.draft == "From B",
              "Accepted send did not clear only the sending pane's draft")
        try paneEvent(["event":"entry", "chat":"A", "entry":["id":"pane-reply", "kind":"assistant", "text":"One", "route":"ollama/test", "isError":false, "changedFiles":[]]])
        do {
            var textUpdates = 0, paneUpdates = 0, unrelatedUpdates = 0
            let observers = [
                paneA.transcriptTextUpdates.objectWillChange.sink { textUpdates += 1 },
                paneA.objectWillChange.sink { paneUpdates += 1 },
                shared.objectWillChange.sink { unrelatedUpdates += 1 },
                paneB.objectWillChange.sink { unrelatedUpdates += 1 },
                paneB.transcriptTextUpdates.objectWillChange.sink { unrelatedUpdates += 1 },
            ]
            defer { observers.forEach { $0.cancel() } }
            let delta: [String: Any] = ["event":"delta", "chat":"A", "id":"pane-reply", "text":" two", "offset":3]
            try paneEvent(delta)
            try paneEvent(delta)
            check(paneA.entries.last?.text == "One two" && paneB.entries.isEmpty, "Subscribed stream escaped pane")
            check(textUpdates == 1 && paneUpdates == 0 && unrelatedUpdates == 0, "Text invalidated more than its readers or published a replay")

            let menu = NSMenu()
            let gate = ChatInvalidationGate.shared
            let next: [String: Any] = ["event":"delta", "chat":"A", "id":"pane-reply", "text":"!"]
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
            try paneEvent(next)
            try paneEvent(next)
            check(textUpdates == 1 && paneA.entries.last?.text == "One two!!", "Menu must delay publication, not the text itself")
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
            gate.flush()
            check(textUpdates == 2 && paneUpdates == 0, "Held text should flush once to its readers")

            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
            paneA.status = "Working"
            try paneEvent(next)
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
            try paneEvent(next)
            gate.flush()
            check(textUpdates == 2 && paneUpdates == 1 && unrelatedUpdates == 0, "A new delta must not swallow a held pane update")

            let center = NotificationCenter.default
            let divider = NSView(), window = NSObject()
            let beginDrag = Notification.Name("ProviderHub.chatDividerDidBeginTracking")
            let endDrag = Notification.Name("ProviderHub.chatDividerDidEndTracking")
            let initialVersion = paneA.transcriptVersion
            center.post(name: beginDrag, object: divider)
            for _ in 0..<120 { try paneEvent(next) }
            check(paneA.transcriptVersion == initialVersion + 120 && gate.waiting == 1 && textUpdates == 2,
                  "Dragging must apply every delta but retain just one redraw")
            center.post(name: NSWindow.willStartLiveResizeNotification, object: window)
            center.post(name: endDrag, object: divider)
            gate.flush()
            check(textUpdates == 2, "A still-resizing window released the divider's redraw early")
            center.post(name: NSWindow.didEndLiveResizeNotification, object: window)
            try await Task.sleep(nanoseconds: 20_000_000)
            check(textUpdates == 3 && gate.waiting == 0, "Releasing resize did not flush text promptly")

            center.post(name: beginDrag, object: divider)
            reconfiguredA["title"] = "Renamed while dragging"
            let refreshedChats: [String: Any] = ["event":"chats", "chats":[reconfiguredA, summary("B")]]
            try paneEvent(refreshedChats)
            try paneEvent(next)
            check(paneA.selected?.title == "Renamed while dragging" && paneUpdates == 1 && unrelatedUpdates == 0,
                  "Thread metadata must stay current without refreshing every pane while dragging")
            center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
            center.post(name: endDrag, object: divider)
            gate.flush()
            check(paneUpdates == 1 && unrelatedUpdates == 0, "Resize end bypassed menu tracking")
            center.post(name: NSMenu.didEndTrackingNotification, object: menu)
            gate.flush()
            check(textUpdates == 3 && paneUpdates == 2 && unrelatedUpdates == 2, "Merged summary and text should redraw each model once")
            try paneEvent(refreshedChats)
            check(paneUpdates == 2 && unrelatedUpdates == 2, "An identical thread list republished pane metadata")
            center.post(name: beginDrag, object: divider)
            try paneEvent(next)
            center.post(name: NSApplication.didResignActiveNotification, object: nil)
            gate.flush()
            check(textUpdates == 4 && gate.waiting == 0, "Lost mouse-up left the stream suspended")
        }
        try paneEvent(["event":"approval", "chat":"A", "approval":["id":"pane-approval", "summary":"click", "workspace":"/tmp"]])
        check(paneA.approval?.id == "pane-approval" && paneB.approval == nil, "Pane approval crossed ownership")
        paneA.decideApproval(allow: true)
        check(paneCommands.last?["chat"] as? String == "A" && paneCommands.last?["id"] as? String == "pane-approval", "Approval response not bound to pane")
        paneA.stop()
        check(paneCommands.last?["command"] as? String == "stop" && paneCommands.last?["chat"] as? String == "A", "Stop targeted another pane")
        shared.observe(chats: ["B"])
        check(paneA.entries.isEmpty && paneB.draft == "From B", "Closing view destroyed another draft")
        shared.select("deleted-chat")
        let failedSelection = paneCommands.last?["request"] as! String
        try paneEvent(["event":"selection_rejected", "id":"deleted-chat", "request":failedSelection, "message":"Chat was deleted."])
        try paneEvent(["event":"selected", "id":"A", "entries":[], "busy":false])
        check(shared.selectedID == "A", "Failed selection kept filtering later snapshots")
        shared.select("deleted-chat")
        let olderSelection = paneCommands.last?["request"] as! String
        shared.select("B")
        try paneEvent(["event":"selection_rejected", "id":"deleted-chat", "request":olderSelection, "message":"Old rejection"])
        try paneEvent(["event":"selected", "id":"A", "entries":[], "busy":false])
        check(shared.selectedID == "A", "Old rejection cleared a newer pending selection")
        try paneEvent(["event":"selected", "id":"B", "entries":[], "busy":false])
        check(shared.selectedID == "B", "New selection was lost after an older rejection")

        // Attention: a turn that ends, fails or stops to ask while its user
        // is elsewhere leaves the chat unread, and one in no pane is worth a
        // notification too. Looking at the chat clears it.
        func reach(front: Bool, focused: String?, onScreen: Bool) -> [Bool] {
            let reach = ChatAttention.reach(chat: "A", front: front, focused: focused, onScreen: onScreen)
            return [reach.unread, reach.notify]
        }
        check(reach(front: true, focused: "A", onScreen: true) == [false, false], "The chat being read asked for attention")
        check(reach(front: true, focused: "B", onScreen: true) == [true, false], "A chat in another pane must be unread without a notification")
        check(reach(front: true, focused: "B", onScreen: false) == [true, true], "A chat in no pane must be unread and notify")
        check(reach(front: false, focused: "A", onScreen: true) == [true, true], "With Chat behind, the focused chat must be unread and notify")
        check(ChatAttention.line("## Result\n\n**Both** fixes are `in`.\nMore.") == "Both fixes are in.", "The line kept a heading or its Markdown marks")
        check(ChatAttention.line("Run in /tmp:\nswift build") == "Run in /tmp: swift build" && ChatAttention.line("#12 is fixed") == "#12 is fixed",
              "A line that introduces the next lost it, or an issue number read as a heading")
        check(ChatAttention.line(String(repeating: "word ", count: 40)).count == 120 && ChatAttention.line("```swift\n```").isEmpty,
              "The line is not capped at 120 characters, or a code fence read as text")
        var moments: [ChatAttention] = []
        var front = true
        let attentive = ChatModel(sendCommand: { _ in true }, preferences: preferences)
        attentive.isFrontmost = { front }
        attentive.onAttention = { moments.append($0) }
        func attend(_ raw: [String: Any]) throws {
            attentive.consume(try JSONSerialization.data(withJSONObject: raw) + Data([10]))
        }
        func row(_ kind: String, _ text: String) -> [String: Any] {
            ["id":UUID().uuidString, "kind":kind, "text":text, "route":"ollama/test", "isError":kind == "error", "changedFiles":[]]
        }
        func turn(_ chat: String, _ text: String, kind: String = "assistant", ending status: String = "Ready") throws {
            try attend(["event":"state", "chat":chat, "busy":true, "status":"Thinking"])
            if !text.isEmpty { try attend(["event":"entry", "chat":chat, "entry":row(kind, text)]) }
            try attend(["event":"state", "chat":chat, "busy":false, "status":status])
        }
        func moment(_ kind: ChatAttention.Kind, _ chat: String, _ detail: String, notify: Bool) -> ChatAttention {
            ChatAttention(kind: kind, chat: chat, title: chat, detail: detail, notify: notify)
        }
        try attend(["event":"catalogue", "models":[route], "folders":["/tmp"]])
        try attend(["event":"chats", "chats":[summary("A"), summary("B"), summary("C")]])
        try attend(["event":"ready"])
        try attend(["event":"selected", "id":"A", "entries":[], "busy":false])
        attentive.observe(chats: ["A", "B"])
        try turn("A", "Done with A.")
        check(attentive.unreadChats.isEmpty && moments == [moment(.finished, "A", "Done with A.", notify: false)],
              "A turn ending under the user's eyes left its chat unread, or went unreported")
        try turn("B", "Done with B.")
        check(attentive.unreadChats == ["B"] && moments.last == moment(.finished, "B", "Done with B.", notify: false),
              "A turn ending in another pane must leave its chat unread and not notify")
        try turn("C", "The provider refused the request.", kind: "error", ending: "Request failed")
        check(attentive.unreadChats == ["B", "C"] && moments.last == moment(.failed, "C", "The provider refused the request.", notify: true),
              "A turn failing in no pane must leave its chat unread and notify")
        try turn("C", "Half an answer", ending: "Stopped")
        try turn("A", "")
        check(moments.count == 4 && moments.last == moment(.finished, "A", "", notify: false),
              "A stopped turn asked for attention, or a turn with no reply repeated the last one's line")
        let ask: [String: Any] = ["id":"ask-1", "summary":"Run in /tmp:\nswift build", "workspace":"/tmp"]
        try attend(["event":"state", "chat":"B", "busy":true, "status":"Thinking"])
        try attend(["event":"approval", "chat":"B", "approval":ask])
        try attend(["event":"approval", "chat":"B", "approval":ask])
        try attend(["event":"state", "chat":"B", "busy":true, "status":"Needs approval", "approval":ask])
        check(moments.count == 5 && moments.last == moment(.approval, "B", "Run in /tmp: swift build", notify: false),
              "An approval was not reported once, with its action")
        func question(_ status: String) -> [String: Any] {
            ["event":"entry", "chat":"C", "entry":["id":"ask-row", "kind":"question", "text":"", "route":"ollama/test", "isError":false, "changedFiles":[],
                "question":["id":"q1", "status":status, "mode":"wait", "asker":"Sol", "answers":[String: [String]](),
                            "questions":[["id":"i1", "header":"", "question":"Which folder?", "options":[], "multiSelect":false]]]]]
        }
        try attend(question("pending"))
        try attend(question("answered"))
        check(moments.count == 6 && moments.last == moment(.question, "C", "Which folder?", notify: true),
              "A pending question was not reported once, with its text")
        attentive.setPaneFocus("B")
        check(attentive.unreadChats == ["C"], "Focusing a pane did not mark its chat read")
        attentive.select("C")
        try attend(["event":"selected", "id":"C", "entries":[], "busy":false])
        check(attentive.unreadChats.isEmpty, "Opening a chat did not mark it read")
        front = false
        try attend(["event":"entry", "chat":"B", "entry":row("assistant", "Built.")])
        try attend(["event":"state", "chat":"B", "busy":false, "status":"Ready"])
        check(attentive.unreadChats == ["B"] && moments.last == moment(.finished, "B", "Built.", notify: true),
              "With Chat behind, the focused chat's turn must leave it unread and notify")
        attentive.markFrontChatRead()
        check(attentive.unreadChats == ["B"], "A chat was marked read while Chat was behind")
        front = true
        attentive.markFrontChatRead()
        check(attentive.unreadChats.isEmpty, "Coming back to Chat did not mark the focused chat read")
        try attend(["event":"state", "chat":"C", "busy":true, "status":"Thinking"])
        try attend(["event":"error", "chat":"C", "message":"Connection lost."])
        check(attentive.unreadChats == ["C"] && moments.last == moment(.failed, "C", "Connection lost.", notify: false),
              "A turn the worker gave up on must be reported as failed")
        try attend(["event":"chats", "chats":[summary("A"), summary("B")]])
        check(attentive.unreadChats.isEmpty, "A deleted chat stayed unread")
        for (kind, detail, text) in [(ChatAttention.Kind.finished, "Built.", "Finished: Built."), (.finished, "", "Finished"),
                                     (.failed, "Connection lost.", "Failed: Connection lost."), (.approval, "Run swift build", "Needs approval: Run swift build"),
                                     (.question, "Which folder?", "Which folder?")] {
            check(ChatNotifications.body(moment(kind, "A", detail, notify: true)) == text, "A notification does not say what happened: " + text)
        }

        // Sidebar pagination: 8 per project/workspace with 'Show more…', resetting to 8 on collapse.
        let twelve = (0..<12).map { n in
            railChat(String(format: "w%02d", n), String(format: "2026-11-%02dT12:00:00Z", n + 1), workspace: "/var/tmp/proj")
        }
        let eightOnly = Array(twelve.prefix(8))
        let pagedRail = ChatWorkspaceGroup.rail(chats: twelve, folders: ["/var/tmp/proj", "/tmp"], projects: ["/var/tmp/proj": ["/tmp/shared"]])
        let pagedProj = pagedRail.projects[0]
        railModel.deleteProject(pagedProj) { _ in }
        check(railCommands.last?["command"] as? String == "delete_project" && railCommands.last?["project"] as? String == projID &&
              railCommands.last?["expectedChats"] as? [String] == pagedProj.chats.map(\.id), "delete confirmation omitted hidden chats")
        var railState = ChatRailExpansion()
        check(ChatWorkspaceGroup.threadPageSize == 8, "workspace thread page size must be 8")
        check(pagedProj.visibleChats(showingAll: railState.showsAll(pagedProj.id)).count == 8 &&
              pagedProj.visibleChats(showingAll: false).first?.id == "w11" &&
              pagedProj.visibleChats(showingAll: false).last?.id == "w04" &&
              pagedProj.hasMoreChats(showingAll: railState.showsAll(pagedProj.id)),
              "project with >8 chats must default to the 8 newest and offer Show more")
        let exactGroup = ChatWorkspaceGroup(id: plainID, chats: eightOnly)
        check(exactGroup.visibleChats(showingAll: false).count == 8 && !exactGroup.hasMoreChats(showingAll: false),
              "workspace with <=8 chats must not offer Show more")
        railState.showMore(pagedProj.id)
        check(pagedProj.visibleChats(showingAll: railState.showsAll(pagedProj.id)).count == 12 &&
              !pagedProj.hasMoreChats(showingAll: railState.showsAll(pagedProj.id)),
              "Show more must reveal all chats in that project/workspace")
        railState.toggle(pagedProj.id)
        check(!railState.isOpen(pagedProj.id), "first toggle must collapse the workspace")
        railState.toggle(pagedProj.id)
        check(railState.isOpen(pagedProj.id) && !railState.showsAll(pagedProj.id) &&
              pagedProj.visibleChats(showingAll: railState.showsAll(pagedProj.id)).count == 8 &&
              pagedProj.hasMoreChats(showingAll: railState.showsAll(pagedProj.id)),
              "re-expanding a collapsed project/workspace must default back to 8 with Show more")
        railState.showMore(pagedProj.id)
        railState.toggle(pagedProj.id)
        railState.openWorkspace(pagedProj.id)
        check(railState.isOpen(pagedProj.id) && !railState.showsAll(pagedProj.id),
              "auto-opening a collapsed workspace on selection must also default back to 8")

        // Thread switching speed: immediate pendingSelection, no duplicate single-pane subscribe,
        // single-pass snapshot decoding, knownTranscript cache reuse, and bounded LRU eviction.
        var switchCmds: [[String: Any]] = []
        let switchModel = ChatModel(sendCommand: { switchCmds.append($0); return true }, preferences: preferences)
        func feedSwitch(_ event: [String: Any]) throws {
            switchModel.consume(try JSONSerialization.data(withJSONObject: event) + Data([10]))
        }
        var switchSummaries: [[String: Any]] = []
        for n in 0..<11 { switchSummaries.append(summary("T\(n)")) }
        try feedSwitch(["event": "chats", "chats": switchSummaries])
        try feedSwitch(["event": "selected", "id": "T0", "transcriptToken": "tok-0",
                        "entries": [["id": "e0", "kind": "assistant", "text": "Zero", "route": "ollama/test", "isError": false, "changedFiles": [String]()]]])
        switchModel.observe(chats: ["T0"])
        try feedSwitch(["event": "ready"])
        check(!switchCmds.contains { $0["command"] as? String == "subscribe" },
              "single-pane startup and observe must not re-subscribe the already-selected view_id")
        switchCmds.removeAll()
        switchModel.select("T1")
        check(switchModel.pendingSelection == "T1" && switchModel.selectedID == "T0",
              "pendingSelection must update immediately while selectedID awaits acknowledgement")
        check(switchCmds.last?["knownTranscript"] == nil, "uncached thread must not send knownTranscript")
        try feedSwitch(["event": "selected", "id": "T1", "transcriptToken": "tok-1",
                        "entries": [["id": "e1", "kind": "assistant", "text": "One", "route": "ollama/test", "isError": false, "changedFiles": [String]()]]])
        switchModel.observe(chats: ["T1"])
        check(switchModel.pendingSelection == nil && switchModel.selectedID == "T1", "acknowledged selection clears pendingSelection")
        check(!switchCmds.contains { $0["command"] as? String == "subscribe" },
              "switching single-pane threads must not send a duplicate subscribe round-trip")
        switchCmds.removeAll()
        // Home stands in front of the open chat until a chat is opened.
        let homePane = switchModel.paneModel(for: "T1")
        switchModel.setPaneFocus("T1")
        check(homePane.hasPaneFocus && !switchModel.atHome, "a focused chat has the keys before Home")
        homePane.goHome()
        check(switchModel.atHome && !homePane.hasPaneFocus && switchModel.selectedID == "T1",
              "Home keeps the chat selected and takes its keys")
        try feedSwitch(["event": "selected", "id": "T1", "transcriptToken": "tok-1", "entries": [[String: Any]]()])
        check(switchModel.atHome, "the Host republishing the open chat must not leave Home")
        switchModel.select("T1")
        check(switchModel.atHome, "Home stays until the chat is there to show")
        try feedSwitch(["event": "selected", "id": "T1", "transcriptToken": "tok-1",
                        "entries": [["id": "e1", "kind": "assistant", "text": "One", "route": "ollama/test", "isError": false, "changedFiles": [String]()]]])
        check(!switchModel.atHome && homePane.hasPaneFocus, "opening the chat behind Home leaves it")
        // A new chat waits in its own state, which only its own arrival ends.
        switchModel.models = []
        switchModel.newChat(in: "/tmp")
        check(!switchModel.startingChat, "without a model nothing is starting")
        switchModel.models = [try JSONDecoder().decode(ChatRoute.self, from: JSONSerialization.data(withJSONObject: [
            "id": "ollama/test", "route": "ollama/test", "label": "Test", "provider": "Ollama", "account": "default", "accountLabel": "Default",
            "scope": "s", "efforts": [String](), "context": 1000, "supportsTools": true]))]
        switchModel.goHome(); switchModel.newChat(in: "/tmp")
        check(switchModel.startingChat && switchModel.atHome && switchCmds.last?["command"] as? String == "create",
              "a new chat asked for at Home is starting there")
        try feedSwitch(["event": "selected", "id": "T1", "entriesUnchanged": true, "transcriptToken": "tok-1"])
        check(switchModel.startingChat && switchModel.atHome, "the open chat republished is not the new one")
        try feedSwitch(["event": "error", "message": "That folder is gone."])
        check(!switchModel.startingChat && switchModel.atHome, "a refused chat stops starting")
        switchModel.newChat(in: "/tmp")
        try feedSwitch(["event": "selected", "id": "T2", "transcriptToken": "tok-2", "entries": [[String: Any]]()])
        check(!switchModel.startingChat && !switchModel.atHome && switchModel.selectedID == "T2", "the new chat arrives and Home gives way")
        switchModel.newChat(in: "/tmp"); switchModel.select("T1")
        check(!switchModel.startingChat, "choosing another chat instead ends the wait")
        try feedSwitch(["event": "selected", "id": "T1", "entriesUnchanged": true, "transcriptToken": "tok-1"])
        switchModel.observe(chats: ["T1"])
        switchCmds.removeAll()
        switchModel.observe(chats: ["T0", "T1"])
        check(switchCmds.last?["command"] as? String == "subscribe" &&
              (switchCmds.last?["known"] as? [String]) == ["T1"],
              "split-pane subscribe must mark the already-selected pane as known")
        switchModel.observe(chats: ["T1"])
        switchCmds.removeAll()
        switchModel.select("T0")
        check(switchCmds.last?["knownTranscript"] as? String == "tok-0", "cached thread switch must send knownTranscript")
        try feedSwitch(["event": "selected", "id": "T0", "entriesUnchanged": true, "transcriptToken": "tok-0", "busy": false, "status": "Ready"])
        check(switchModel.entries.count == 1 && switchModel.entries.first?.text == "Zero",
              "entriesUnchanged must retain the cached transcript without resending entries")
        try feedSwitch(["event": "delta", "chat": "T0", "id": "e0", "text": "!", "offset": 4])
        switchModel.select("T1")
        try feedSwitch(["event": "selected", "id": "T1", "entriesUnchanged": true, "transcriptToken": "tok-1"])
        switchCmds.removeAll()
        switchModel.select("T0")
        check(switchCmds.last?["knownTranscript"] == nil, "mutated transcript must clear knownTranscript until refreshed")
        for n in 1...10 {
            switchModel.select("T\(n)")
            try feedSwitch(["event": "selected", "id": "T\(n)", "transcriptToken": "tok-\(n)",
                            "entries": [["id": "en-\(n)", "kind": "assistant", "text": "Body \(n)", "route": "ollama/test", "isError": false, "changedFiles": [String]()]]])
            switchModel.observe(chats: ["T\(n)"])
        }
        switchCmds.removeAll()
        switchModel.select("T1")
        check(switchCmds.last?["knownTranscript"] == nil, "LRU transcript cache must evict unpinned chats past the 8-chat cap")
        switchCmds.removeAll()
        switchModel.select("T9")
        check(switchCmds.last?["knownTranscript"] as? String == "tok-9", "recent unpinned chats within the 8-chat cap remain cached")

        // Typing isolation: setTypedDraft only publishes on empty <-> non-empty boundaries,
        // and early-launch draft typed before initial selected arrives is preserved.
        let earlyModel = ChatModel(sendCommand: { _ in true }, preferences: preferences)
        earlyModel.setTypedDraft("typed before connect")
        try earlyModel.consume(try JSONSerialization.data(withJSONObject: [
            "event": "selected", "id": "EARLY1", "transcriptToken": "tok-early", "entries": [[String: Any]]()
        ]) + Data([10]))
        check(earlyModel.selectedID == "EARLY1" && earlyModel.draft == "typed before connect",
              "early-launch draft must survive initial chat selection")
        let earlyPane = earlyModel.paneModel(for: "EARLY1")
        var earlyRootFires = 0, earlyPaneFires = 0
        let earlyC1 = earlyModel.objectWillChange.sink { _ in earlyRootFires += 1 }
        let earlyC2 = earlyPane.objectWillChange.sink { _ in earlyPaneFires += 1 }
        defer { _ = (earlyC1, earlyC2) }
        earlyPane.setTypedDraft("typed before connect!")
        earlyPane.setTypedDraft("typed before connect!!")
        check(earlyRootFires == 0 && earlyPaneFires == 0,
              "middle keystrokes in non-empty draft must not invalidate root or pane views")
        earlyPane.setTypedDraft("")
        check(earlyRootFires == 1 && earlyPaneFires == 1,
              "clearing draft to empty must notify both pane and root unsent-draft state")

        // Pure text deltas stamp lastDeltaEntryID / lastDeltaVersion for O(1) outline cache updates.
        try switchModel.consume(try JSONSerialization.data(withJSONObject: [
            "event": "delta", "chat": "T10", "id": "en-10", "text": " tail", "offset": 7
        ]) + Data([10]))
        check(switchModel.lastDeltaEntryID == "en-10" && switchModel.lastDeltaVersion == switchModel.transcriptVersion,
              "delta must stamp lastDeltaEntryID and matching lastDeltaVersion")

        // Tail-first history paging: select includes pageLimit, snapshot records hasEarlier,
        // and history_page prepends older entries without duplicates while firing jumpRequest on target.
        var pageCmds: [[String: Any]] = []
        let pageModel = ChatModel(sendCommand: { pageCmds.append($0); return true }, preferences: preferences)
        try pageModel.consume(try JSONSerialization.data(withJSONObject: ["event": "chats", "chats": [summary("PG1")]]) + Data([10]))
        try pageModel.consume(try JSONSerialization.data(withJSONObject: ["event": "ready"]) + Data([10]))
        pageModel.select("PG1")
        check((pageCmds.last?["pageLimit"] as? Int) == ChatModel.initialPageLimit,
              "select must send initialPageLimit")
        try pageModel.consume(try JSONSerialization.data(withJSONObject: [
            "event": "selected", "id": "PG1", "transcriptToken": "tok-pg",
            "hasEarlier": true, "totalEntries": 4,
            "entries": [
                ["id": "p2", "kind": "user", "text": "Two", "route": "ollama/test", "isError": false, "changedFiles": [String]()],
                ["id": "p3", "kind": "assistant", "text": "Three", "route": "ollama/test", "isError": false, "changedFiles": [String]()]
            ]
        ]) + Data([10]))
        check(pageModel.hasEarlierEntries && pageModel.totalEntriesCount == 4 && pageModel.entries.map(\.id) == ["p2", "p3"],
              "selected snapshot must preserve paging state")
        pageCmds.removeAll()
        pageModel.loadEarlierEntries(target: "p0")
        check(pageCmds.last?["command"] as? String == "history_page" &&
              pageCmds.last?["before"] as? String == "p2" &&
              pageCmds.last?["target"] as? String == "p0",
              "loadEarlierEntries(target:) must emit history_page with cursor and target")
        try pageModel.consume(try JSONSerialization.data(withJSONObject: [
            "event": "history_page", "chat": "PG1", "before": "p2", "target": "p0",
            "hasEarlier": false, "totalEntries": 4,
            "entries": [
                ["id": "p0", "kind": "user", "text": "Zero", "route": "ollama/test", "isError": false, "changedFiles": [String]()],
                ["id": "p1", "kind": "assistant", "text": "One", "route": "ollama/test", "isError": false, "changedFiles": [String]()],
                ["id": "p2", "kind": "user", "text": "Two", "route": "ollama/test", "isError": false, "changedFiles": [String]()]
            ]
        ]) + Data([10]))
        check(!pageModel.hasEarlierEntries && pageModel.entries.map(\.id) == ["p0", "p1", "p2", "p3"],
              "history_page must prepend older entries and deduplicate overlapping IDs")
        check(pageModel.paneModel(for: "PG1").jumpRequest?.id == "p0",
              "history_page with target must raise jumpRequest on the pane")

        // PR 2 Swift client qualification: commandId stamping and command_receipt conflict/uncertain notices.
        pageCmds.removeAll()
        try pageModel.consume(try JSONSerialization.data(withJSONObject: [
            "event": "catalogue",
            "models": [route]
        ]) + Data([10]))
        try pageModel.consume(try JSONSerialization.data(withJSONObject: [
            "event": "selected", "id": "PG1", "route": "ollama/test", "entries": [[String: Any]]()
        ]) + Data([10]))
        try pageModel.consume(try JSONSerialization.data(withJSONObject: ["event": "ready"]) + Data([10]))
        pageModel.draft = "Verify durable commandId"
        pageModel.send()
        check(pageCmds.last?["command"] as? String == "send" &&
              (pageCmds.last?["commandId"] as? String)?.isEmpty == false &&
              pageCmds.last?["commandId"] as? String == pageCmds.last?["request"] as? String,
              "send must stamp a stable commandId matching request")
        try pageModel.consume(try JSONSerialization.data(withJSONObject: [
            "event": "command_receipt", "commandId": "c-conflict", "command": "send",
            "status": "conflict", "duplicate": true, "message": "Duplicate commandId with different arguments."
        ]) + Data([10]))
        check(pageModel.notice.contains("Duplicate commandId"), "conflict receipt must surface notice")
        try pageModel.consume(try JSONSerialization.data(withJSONObject: [
            "event": "command_receipt", "commandId": "c-uncertain", "command": "send",
            "status": "uncertain", "duplicate": true, "error": "Host restarted before confirming completion."
        ]) + Data([10]))
        check(pageModel.notice.contains("Host restarted"), "uncertain receipt must surface notice")

        // Real persistent chat_host.py Unix-socket cold launch, detach, instant warm reattach, overflow cursor resume, and shutdown.
        if CommandLine.arguments.count >= 3 {
            let pyPath = CommandLine.arguments[1]
            let srcDir = URL(fileURLWithPath: CommandLine.arguments[2])
            let shortRoot = URL(fileURLWithPath: "/tmp/ph-host-" + String(UUID().uuidString.prefix(8)))
            try FileManager.default.createDirectory(at: shortRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: shortRoot) }

            let hostBridge = BridgeModel()
            hostBridge.python = pyPath
            hostBridge.helper = srcDir.appendingPathComponent("gateway.py")
            hostBridge.workerEnvironment = [
                "MISTRAL_BRIDGE_STATE_DIR": shortRoot.path,
                "PROVIDER_HUB_WAIT_GATEWAY": "0",
                "PYTHONUNBUFFERED": "1",
                "PYTHONPYCACHEPREFIX": shortRoot.appendingPathComponent("pycache").path,
            ]

            let firstClient = ChatModel(bridge: hostBridge, startupTimeoutSeconds: 15)
            await firstClient.start()
            var waitTicks = 0
            while !firstClient.connected && waitTicks < 100 {
                try await Task.sleep(nanoseconds: 50_000_000)
                waitTicks += 1
            }
            check(firstClient.connected && firstClient.attachedToPersistentHost,
                  "first client must attach to persistent chat_host.py")
            let firstGen = firstClient.hostGeneration
            let firstPID = firstClient.hostPID
            check(firstGen != nil && firstPID != nil && firstClient.lastHostSeq != nil,
                  "host handshake must populate generation, pid, and cursor seq")

            // Detach must leave the persistent Host running.
            firstClient.detach()
            try await Task.sleep(nanoseconds: 100_000_000)
            check(!firstClient.connected, "detach must disconnect the UI client")

            // Second UI client reattaches to the SAME running Host generation & PID without spawning Python.
            let secondClient = ChatModel(bridge: hostBridge, startupTimeoutSeconds: 15)
            let reattachBegin = ProcessInfo.processInfo.systemUptime
            await secondClient.start()
            waitTicks = 0
            while !secondClient.connected && waitTicks < 100 {
                try await Task.sleep(nanoseconds: 20_000_000)
                waitTicks += 1
            }
            let reattachMs = (ProcessInfo.processInfo.systemUptime - reattachBegin) * 1000
            check(secondClient.connected && secondClient.attachedToPersistentHost,
                  "second client must reattach to running persistent host")
            check(secondClient.hostGeneration == firstGen && secondClient.hostPID == firstPID,
                  "reattach must connect to the exact same persistent Host instance")
            check(!secondClient.lastHostResumed, "fresh client attach must perform full welcome, not cursor resume")
            print(String(format: "Persistent ChatHost warm reattach passed in %.1f ms (pid=%d)", reattachMs, firstPID ?? -1))

            // Simulate an overflow detach on secondClient -> must auto-reconnect with hello.resume and set lastHostResumed = true.
            secondClient.consume(Data(#"{"event":"host_detached","reason":"overflow"}"#.utf8) + Data([10]))
            waitTicks = 0
            while (!secondClient.connected || !secondClient.lastHostResumed) && waitTicks < 150 {
                try await Task.sleep(nanoseconds: 20_000_000)
                waitTicks += 1
            }
            check(secondClient.connected && secondClient.lastHostResumed && secondClient.hostGeneration == firstGen,
                  "overflow detach must auto-reconnect via hello.resume on the same Host generation")
            print("Persistent ChatHost Swift overflow cursor resume passed")

            // Build-skew check on Swift ChatModel: mismatched release build warns on ready;
            // matching build clears mismatch; hasBackgroundDaemonWork tracks running processes & pending questions.
            let skewModel = ChatModel(sendCommand: { _ in true }, preferences: preferences)
            skewModel.expectedAppBuildOverride = ("0.5.7", "69")
            skewModel.consume(Data(#"{"event":"host","protocol":1,"generation":"g-old","pid":42,"build":{"version":"0.5.6","build":"68"},"cursor":1,"resumed":false}"#.utf8) + Data([10]))
            skewModel.consume(Data(#"{"event":"ready"}"#.utf8) + Data([10]))
            check(skewModel.hostBuildMismatch && skewModel.notice.contains("older Chat Host build"),
                  "mismatched release build must flag hostBuildMismatch and surface warning notice")
            skewModel.consume(Data(#"{"event":"host","protocol":1,"generation":"g-new","pid":43,"build":{"version":"0.5.7","build":"69"},"cursor":1,"resumed":false}"#.utf8) + Data([10]))
            check(!skewModel.hostBuildMismatch, "matching release build must clear hostBuildMismatch")
            check(!skewModel.hasActiveWork && !skewModel.hasBackgroundDaemonWork, "idle model must not report daemon work")
            skewModel.processes = [ChatProcess(id: "p1", command: "sleep 10", status: "running")]
            check(!skewModel.hasActiveWork && skewModel.hasBackgroundDaemonWork,
                  "running background process must report hasBackgroundDaemonWork without changing hasActiveWork")
            skewModel.processes = []
            check(!skewModel.hasBackgroundDaemonWork, "cleared processes must clear hasBackgroundDaemonWork")

            // Real idle Host build-skew auto-retirement: attaching with a mismatched release build
            // retires the idle Host via `chat_host.py stop --if-idle` and starts a new Host PID.
            secondClient.detach()
            try await Task.sleep(nanoseconds: 100_000_000)
            let upgradeClient = ChatModel(bridge: hostBridge, startupTimeoutSeconds: 15)
            upgradeClient.expectedAppBuildOverride = ("9.9.9", "999")
            await upgradeClient.start()
            waitTicks = 0
            while (!upgradeClient.connected || upgradeClient.hostPID == firstPID) && waitTicks < 150 {
                try await Task.sleep(nanoseconds: 50_000_000)
                waitTicks += 1
            }
            check(upgradeClient.connected && upgradeClient.hostPID != firstPID && upgradeClient.hostGeneration != firstGen,
                  "mismatched release build must retire idle stale Host and launch a fresh Host")
            print("Persistent ChatHost Swift idle build-skew retirement passed")

            // Explicit shutdown stops the persistent Host cleanly so no background daemon leaks.
            upgradeClient.shutdown()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        print("ChatModel state transitions passed")
    }
}
'''
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Stubs.swift").write_text(stubs)
            (root / "Cases.swift").write_text(cases)
            binary = root / "chat-model-tests"
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-module-cache-path", str(root / "cache"), str(root / "Stubs.swift"),
                str(Path(__file__).with_name("ChatModel.swift")), str(Path(__file__).with_name("ChatOutboundWriter.swift")), str(Path(__file__).with_name("ChatMentions.swift")), str(Path(__file__).with_name("ChatInspectorModel.swift")), str(Path(__file__).with_name("ChatWorkspaces.swift")), str(Path(__file__).with_name("ChatFolderPicker.swift")), str(Path(__file__).with_name("ChatSharedTime.swift")), str(Path(__file__).with_name("ChatBlackboardModel.swift")), str(Path(__file__).with_name("ChatGitOverview.swift")), str(Path(__file__).with_name("ChatTeamControls.swift")), str(Path(__file__).with_name("ChatNotifications.swift")), str(root / "Cases.swift"),
                "-framework", "AppKit", "-framework", "SwiftUI", "-framework", "PDFKit", "-o", str(binary)], capture_output=True, text=True, timeout=240)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary), sys.executable, str(Path(__file__).resolve().parent)], capture_output=True, text=True, timeout=30)
            self.assertEqual(ran.returncode, 0, ran.stderr)
            # Five invalid rosters, a missing snapshot and an unsolicited invalid
            # update; repeats within each failure period must not flood the log.
            self.assertEqual(ran.stderr.count("Team update rejected for"), 7, ran.stderr)
            self.assertIn("state transitions passed", ran.stdout)
            print(ran.stdout.strip())


if __name__ == "__main__": unittest.main()
