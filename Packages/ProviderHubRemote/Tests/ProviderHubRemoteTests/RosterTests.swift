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

    func testContextStopsAndProcessAllowance() throws {
        var run = ChatRosterRun()
        XCTAssertEqual(run.processes, 16)
        XCTAssertEqual(run.contextTokens, 200_000)
        XCTAssertEqual(ChatRosterRun.contextPresets, [16_000, 32_000, 64_000, 120_000, 128_000, 200_000, 325_000, 500_000, 650_000, 1_000_000, 2_000_000])
        for (index, tokens) in ChatRosterRun.contextPresets.enumerated() {
            run.contextTokens = tokens
            XCTAssertEqual(run.contextStopIndex, index)
            XCTAssertEqual(CompanionRoster.execution(run)["contextTokens"], .number(Double(tokens)))
        }
        run = ChatRosterRun(minutes: "45", tokens: "9000", contextTokens: 127_000, processes: 4)
        XCTAssertEqual(ChatRosterRun.contextPresets[run.contextStopIndex], 128_000)
        XCTAssertEqual(run.contextTokens, 127_000)
        run.contextTokens = 325_000
        let preset = try XCTUnwrap(ChatTeamPreset(name: "Review", seats: [seat("Sol")], run: run))
        XCTAssertEqual(preset.run, run)
        XCTAssertEqual(CompanionRoster.execution(preset.run)["processes"], .number(4))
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

    func testPickerGroupingAccountsContextEffortAndSpeedHelpers() {
        func row(_ id: String, route: String, label: String, account: String, source: String = "cli",
                 context: Int? = nil, speeds: [RemoteValue] = []) -> CompanionPickerChoice {
            var obj: [String: RemoteValue] = [
                "id": .string(id),
                "route": .string(route),
                "label": .string(label),
                "accountLabel": .string(account),
                "source": .string(source),
                "supportsTools": .bool(true),
            ]
            if let context { obj["context"] = .number(Double(context)) }
            if !speeds.isEmpty { obj["speeds"] = .array(speeds) }
            return CompanionPickerChoice(row: .object(obj))
        }

        let fastSpeed: RemoteValue = .object(["id": .string("fast"), "label": .string("Fast"), "detail": .string("2x speed · 2x usage")])
        let ultraSpeed: RemoteValue = .object(["id": .string("ultrafast"), "label": .string("Ultrafast"), "detail": .string("6x speed · 6x usage")])
        let r1 = row("claude/opus|a", route: "claude/opus", label: "Opus 5.5", account: "Default · Installed CLI",
                     source: "cli", context: 1_000_000, speeds: [fastSpeed, ultraSpeed])
        let r2 = row("claude/opus|b", route: "claude/opus", label: "Opus 5.5", account: "Work · Installed CLI",
                     source: "cli", context: 200_000, speeds: [fastSpeed])
        let r3 = row("claude/sonnet|a", route: "claude/sonnet", label: "Sonnet 5.5", account: "Default · API key",
                     source: "keychain", context: 1_048_576)
        let all = [r1, r2, r3]

        let groups = ChatPickerList.grouped(all)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].rows.map(\.id), ["claude/opus|a", "claude/opus|b"])
        XCTAssertEqual(groups[0].activeRow(selectedID: "claude/opus|b").id, "claude/opus|b")
        XCTAssertEqual(groups[0].activeRow(selectedID: "other").id, "claude/opus|a")
        XCTAssertTrue(groups[0].contains(choiceID: "claude/opus|b"))
        XCTAssertFalse(groups[0].contains(choiceID: "claude/sonnet|a"))

        // Inline account strip shows for multi-account models and single filtered rows of multi-account models.
        XCTAssertTrue(ChatPickerList.showsAccounts(for: groups[0], in: all))
        XCTAssertFalse(ChatPickerList.showsAccounts(for: groups[1], in: all))
        let filteredOpus = ChatPickerList.grouped([r2])
        XCTAssertTrue(ChatPickerList.showsAccounts(for: filteredOpus[0], in: all))

        // Source labels and concise account names.
        XCTAssertEqual(ChatPickerList.sharedSourceLabel([r1, r2]), "CLI")
        XCTAssertEqual(ChatPickerList.sharedSourceLabel(all), "")
        XCTAssertEqual(ChatPickerList.shortAccountLabel(r1, headerSource: "CLI"), "Default")
        XCTAssertEqual(ChatPickerList.shortAccountLabel(r2, headerSource: "CLI"), "Work")
        XCTAssertEqual(ChatPickerList.shortAccountLabel(r1, headerSource: ""), "Default · CLI")
        XCTAssertEqual(ChatPickerList.shortAccountLabel(r3, headerSource: "API"), "Default")
        XCTAssertEqual(ChatPickerList.shortAccountLabel(r3, headerSource: ""), "Default · API")
        XCTAssertEqual(ChatPickerList.sourceLabel("environment"), "API")
        XCTAssertEqual(ChatPickerList.sourceLabel("vibe"), "Vibe")
        XCTAssertEqual(ChatPickerList.sourceLabel("ollama"), "Local")

        // Context badges.
        XCTAssertEqual(ChatPickerList.contextBadge(1_000_000), "1M")
        XCTAssertEqual(ChatPickerList.contextBadge(1_048_576), "1M")
        XCTAssertEqual(ChatPickerList.contextBadge(2_000_000), "2M")
        XCTAssertEqual(ChatPickerList.contextBadge(200_000), "200K")
        XCTAssertNil(ChatPickerList.contextBadge(nil))

        // Speed cycling and short usage tags.
        XCTAssertEqual(r1.speedOptions.map(\.shortTag), ["2x", "6x"])
        XCTAssertEqual(ChatPickerList.nextSpeed(after: "", on: r1), "fast")
        XCTAssertEqual(ChatPickerList.nextSpeed(after: "fast", on: r1), "ultrafast")
        XCTAssertEqual(ChatPickerList.nextSpeed(after: "ultrafast", on: r1), "")
        XCTAssertEqual(ChatPickerList.nextSpeed(after: "", on: r3), "")

        // Effort short titles, top sparkle, and non-crowding slider ticks.
        XCTAssertEqual(ChatSharedEffort.shortTitle("minimal"), "Min")
        XCTAssertEqual(ChatSharedEffort.shortTitle("medium"), "Med")
        XCTAssertEqual(ChatSharedEffort.shortTitle("xhigh"), "Xhigh")
        XCTAssertTrue(ChatSharedEffort.isTopSpecial("max"))
        XCTAssertTrue(ChatSharedEffort.isTopSpecial("ultra"))
        XCTAssertFalse(ChatSharedEffort.isTopSpecial("high"))
        XCTAssertEqual(ChatSharedEffort.sliderLabelIndices(count: 4, selectedIndex: 1), [0, 1, 2, 3])
        XCTAssertEqual(ChatSharedEffort.sliderLabelIndices(count: 8, selectedIndex: 1), [1, 3, 7])
        XCTAssertEqual(ChatSharedEffort.sliderLabelIndices(count: 8, selectedIndex: 6), [0, 3, 6])

        // Team footer summary.
        XCTAssertEqual(ChatRoster.teamSummary(seats: 3, run: ChatRosterRun(mode: "task")), "3 seats · Task mode")
        XCTAssertEqual(ChatRoster.teamSummary(seats: 1, run: ChatRosterRun(mode: "contribution")), "1 seat · One contribution")
        XCTAssertEqual(ChatRoster.teamSummary(seats: 3, run: ChatRosterRun(mode: "task", structure: "panel")), "Panel · 3 seats · Task mode")
    }

    /// A Panel (docs/chat-panel.md) keeps the Host's rank rules: one Boss, at
    /// most three Captains, the first seat when no Boss is named, and a Boss
    /// that steps down only by naming another.
    func testPanelRanksKeepOneBossAndAtMostThreeCaptains() {
        let panel = ChatRosterRun(structure: "panel")
        var seats = ChatRoster.panelRanks([seat("Sol"), seat("Opus", "opus|"), seat("Kimi"), seat("Grok")], structure: "panel")
        XCTAssertEqual(seats.map(\.rank), ["boss", "member", "member", "member"])
        XCTAssertEqual(ChatRoster.panelRanks([seat("Sol")], structure: "team").map(\.rank), ["member"], "a Team's ranks stay as they are")
        XCTAssertNil(ChatRoster.problem(seats, run: panel, team: true, choices: choices))
        XCTAssertNil(ChatRoster.setRank(seats, seat: seats[0].id, to: .member), "the Boss steps down only by naming another Boss")
        seats = ChatRoster.setRank(seats, seat: seats[1].id, to: .boss)!
        XCTAssertEqual(seats.map(\.rank), ["member", "boss", "member", "member"])
        for index in [0, 2, 3] { seats = ChatRoster.setRank(seats, seat: seats[index].id, to: .captain)! }
        XCTAssertEqual(seats.map(\.rank), ["captain", "boss", "captain", "captain"])
        var five = seats + [seat("Muse")]
        XCTAssertNil(ChatRoster.setRank(five, seat: five[4].id, to: .captain), "a fourth Captain is refused")
        five[4].rank = "captain"
        XCTAssertEqual(ChatRoster.problem(five, run: panel, team: true, choices: choices), "A Panel has at most 3 Captains.")
        five[0].rank = "boss"
        XCTAssertEqual(ChatRoster.problem(five, run: panel, team: true, choices: choices), "A Panel has exactly one Boss.")
        XCTAssertNil(ChatRoster.problem(five, run: ChatRosterRun(), team: true, choices: choices), "a Team ignores ranks")

        // Presets keep ranks and the structure; older presets read as a Team of members.
        let preset = ChatTeamPreset(name: "Review panel", seats: seats, run: panel)!
        let restored = try! JSONDecoder().decode(ChatTeamPreset.self, from: JSONEncoder().encode(preset))
        XCTAssertEqual(restored.run.structure, "panel")
        XCTAssertEqual(restored.seats { _ in "" }.map(\.rank), seats.map(\.rank))
        let old = try! JSONDecoder().decode(ChatTeamPreset.self, from: Data(#"{"id":"p","name":"Old","members":[{"name":"Sol","choice":"sol|","effort":"","responsibility":""}],"execution":{"mode":"task","contextTokens":200000,"processes":16}}"#.utf8))
        XCTAssertEqual(old.run.structure, "team")
        XCTAssertEqual(old.seats { _ in "" }.map(\.rank), ["member"])

        // A preset keeps the choice to resume at a usage-limit reset; one saved before it is on.
        XCTAssertTrue(ChatRosterRun().resumeAtReset)
        XCTAssertTrue(old.run.resumeAtReset)
        XCTAssertTrue(restored.run.resumeAtReset)
        let manual = ChatTeamPreset(name: "Manual", seats: seats, run: ChatRosterRun(resumeAtReset: false))!
        XCTAssertFalse(try! JSONDecoder().decode(ChatTeamPreset.self, from: JSONEncoder().encode(manual)).run.resumeAtReset)
        XCTAssertNotEqual(ChatRosterRun(resumeAtReset: false), ChatRosterRun(), "switching it is a change the picker can apply")
    }

    /// Ranks and the structure reach only a Host that takes them (remote
    /// options version 6); an older Host refuses fields it does not know.
    func testCompanionSendsRanksOnlyToAPanelHost() {
        let team: RemoteValue = .object([
            "enabled": .bool(true), "status": .string("ready"),
            "execution": .object(["mode": .string("task"), "contextTokens": .number(200000), "processes": .number(16), "structure": .string("panel")]),
            "members": .array([
                .object(["id": .string("m1"), "name": .string("Sol"), "label": .string("GPT 6.1 Sol"), "choice": .string("sol|"), "effort": .string(""),
                         "speed": .string(""), "responsibility": .string(""), "rank": .string("boss")]),
                .object(["id": .string("m2"), "name": .string("Opus"), "label": .string("Opus 5.5"), "choice": .string("opus|"), "effort": .string(""),
                         "speed": .string(""), "responsibility": .string(""), "rank": .string("captain")])])])
        let older = CompanionRoster.state(team: team, configuration: .null, models: [], runIsOpen: false)
        XCTAssertFalse(older.panelAvailable)
        XCTAssertEqual(older.run.structure, "team", "without the capability the picker offers no Panel")
        let newer = CompanionRoster.state(team: team, configuration: .null, models: [], runIsOpen: false, panel: true)
        XCTAssertTrue(newer.panelAvailable)
        XCTAssertEqual(newer.run.structure, "panel")
        XCTAssertEqual(newer.seats.map(\.rank), ["boss", "captain"])
        XCTAssertEqual(CompanionRoster.members(newer.seats)[0]["rank"], .null)
        XCTAssertEqual(CompanionRoster.members(newer.seats, panel: true)[1]["rank"].text, "captain")
        XCTAssertEqual(CompanionRoster.execution(newer.run)["structure"], .null)
        XCTAssertEqual(CompanionRoster.execution(newer.run, panel: true)["structure"].text, "panel")
        XCTAssertEqual(CompanionRoster.panelVersion, 6)
    }
}
