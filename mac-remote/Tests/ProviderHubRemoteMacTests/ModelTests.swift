import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// What the remote asks the Mac to do, command by command, and when it
/// believes the Mac has done it.
final class ModelTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        suites.removeAll()
        super.tearDown()
    }

    private func make(_ scenario: String) -> (RemoteModel, NullTransport) {
        let suite = "ProviderHubRemoteMacTests.model." + UUID().uuidString
        suites.append(suite)
        let transport = NullTransport()
        let model = RemoteModel(transport: transport, preferences: UserDefaults(suiteName: suite)!)
        model.load(Fixtures.session(scenario))
        return (model, transport)
    }

    private func deliver(_ model: RemoteModel, _ event: [String: Any], skipping: Int = 0) {
        model.receive(["method": "session.delta", "params": ["cursor": model.store.cursor + 1 + skipping, "event": event]])
    }

    private func ack(_ model: RemoteModel, _ command: RemoteCommand?, ok: Bool = true, error: String? = nil) {
        var params: [String: Any] = ["requestId": command?.requestId ?? "", "ok": ok]
        if let error { params["error"] = error }
        model.receive(["method": "session.ack", "params": params])
    }

    /// Opens the idle chat the way the Mac binds it, between turns.
    private func openIdle(_ model: RemoteModel) {
        model.select(Fixtures.idle)
        deliver(model, ["event": "selected", "id": Fixtures.idle, "chat": Fixtures.idle, "entries": Fixtures.entries(Fixtures.idle),
                        "hasMore": false, "busy": false, "interrupting": false, "status": "Ready"])
        deliver(model, ["event": "control", "chat": Fixtures.idle, "panel": "configuration",
                        "value": Fixtures.panels(Fixtures.idle, busy: false)["configuration"]!, "notice": ""])
    }

    func testASnapshotBindsTheChatTheMacSelected() {
        let (model, transport) = make("chat")
        XCTAssertEqual(transport.sent.first { $0.method == "chat.select" }?.chat, Fixtures.solo)
        XCTAssertTrue(model.selectionBound)
        XCTAssertTrue(model.runIsOpen)
        // The Mac's workspaces and model catalogue are asked for once per connection.
        XCTAssertEqual(transport.sent.filter { $0.action == "remote_options" }.count, 1)
    }

    func testTurnClockUsesTheHostStartAcrossSelectionAndLiveUpdates() {
        let (model, _) = make("chat")
        let started = Date(timeIntervalSince1970: 1000.25)
        model.select(Fixtures.idle)
        XCTAssertNil(model.turnStartedAt)
        deliver(model, ["event": "snapshot", "id": Fixtures.idle, "busy": true, "entries": [],
                        "turnStartedAt": started.timeIntervalSince1970])
        XCTAssertEqual(model.turnStartedAt, started)

        deliver(model, ["event": "state", "chat": Fixtures.idle, "busy": true, "interrupting": true,
                        "turnStartedAt": started.timeIntervalSince1970])
        XCTAssertEqual(model.turnStartedAt, started)
        deliver(model, ["event": "state", "chat": Fixtures.idle, "busy": false])
        XCTAssertNil(model.turnStartedAt)

        let retry = started.addingTimeInterval(120)
        deliver(model, ["event": "state", "chat": Fixtures.idle, "busy": true,
                        "turnStartedAt": retry.timeIntervalSince1970])
        XCTAssertEqual(model.turnStartedAt, retry)

        let resumed = retry.addingTimeInterval(120)
        model.receive(["method": "session.snapshot", "params": ["cursor": model.store.cursor + 1, "chats": [],
            "selected": ["id": Fixtures.idle, "busy": true, "entries": [],
                         "turnStartedAt": resumed.timeIntervalSince1970]]])
        XCTAssertEqual(model.turnStartedAt, resumed)
    }

    func testADraftClearsOnlyWhenTheMacAcceptsIt() {
        let (model, transport) = make("chat")
        openIdle(model)
        XCTAssertFalse(model.runIsOpen)
        model.setDraft("Hello from the old Mac")
        XCTAssertTrue(model.canSend)
        model.sendDraft()
        let send = transport.sent.last
        XCTAssertEqual(send?.method, "chat.send")
        XCTAssertEqual(send?.chat, Fixtures.idle)
        XCTAssertEqual(send?.text, "Hello from the old Mac")
        XCTAssertNil(send?.mentions)
        // On its way: still in the composer, and not sent twice.
        XCTAssertEqual(model.draft, "Hello from the old Mac")
        XCTAssertFalse(model.canSend)
        ack(model, send)
        XCTAssertEqual(model.draft, "")
    }

    func testARefusedSendKeepsTheDraft() {
        let (model, transport) = make("chat")
        openIdle(model)
        model.setDraft("Keep me")
        model.sendDraft()
        ack(model, transport.sent.last, ok: false, error: "message required")
        XCTAssertEqual(model.draft, "Keep me")
        XCTAssertTrue(model.canSend)
    }

    func testTypingDuringARunSteersIt() {
        let (model, transport) = make("chat")
        model.setDraft("Also check the sky file")
        XCTAssertFalse(model.canSend)
        XCTAssertTrue(model.canSteer)
        model.sendDraft()
        XCTAssertEqual(transport.sent.last?.method, "chat.steer")
        XCTAssertEqual(transport.sent.last?.text, "Also check the sky file")
    }

    func testTeamTagsTravelAsChipsAndNoTagAddressesEveryone() {
        let (model, transport) = make("team")
        model.setDraft("@Opus check the sun")
        model.sendDraft()
        XCTAssertEqual(transport.sent.last?.mentions, [CompanionMentionChip(id: "m2", name: "Opus", route: "claude/opus", start: 0, length: 5)])
        ack(model, transport.sent.last)
        model.setDraft("Everyone, stop at the checkpoint")
        model.sendDraft()
        XCTAssertNil(transport.sent.last?.mentions)
    }

    func testApprovalsAndQuestionsNameWhatTheyAnswer() {
        let (model, transport) = make("approval")
        model.decide(true)
        let approve = transport.sent.last
        XCTAssertEqual(approve?.method, "chat.approve")
        XCTAssertEqual(approve?.approvalId, Fixtures.approvalID)
        XCTAssertEqual(approve?.allow, true)
        let question = model.pendingQuestions.first
        XCTAssertNotNil(question)
        model.answer(question!, answers: ["c1": ["Level"]], dismiss: false)
        let answer = transport.sent.last
        XCTAssertEqual(answer?.method, "chat.answer_question")
        XCTAssertEqual(answer?.questionId, Fixtures.questionID)
        XCTAssertEqual(answer?.answers, ["c1": ["Level"]])
        XCTAssertEqual(answer?.dismiss, false)
    }

    func testSettingsChangeBetweenTurnsAndNameTheWorkspace() {
        let (model, transport) = make("chat")
        let before = transport.sent.count
        XCTAssertTrue(model.canChooseSettings)
        model.configure(["approvalMode": .string("accept_edits")])
        model.configure(["choice": .string("claude/opus|"), "effort": .string("max")])
        XCTAssertEqual(transport.sent.count, before)
        XCTAssertEqual(model.notice, "Settings will apply when this chat is idle.")
        deliver(model, ["event": "control", "chat": Fixtures.solo, "panel": "configuration",
                        "value": Fixtures.panels(Fixtures.solo, busy: false)["configuration"]!, "notice": ""])
        let queued = transport.sent.last
        XCTAssertEqual(queued?.action, "configure")
        XCTAssertEqual(queued?.chat, Fixtures.solo)
        XCTAssertEqual(queued?.arguments?["choice"], .string("claude/opus|"))
        XCTAssertEqual(queued?.arguments?["effort"], .string("max"))
        XCTAssertEqual(queued?.arguments?["approvalMode"], .string("accept_edits"))
        openIdle(model)
        XCTAssertTrue(model.configurable)
        model.configure(["approvalMode": .string("accept_edits")])
        let configure = transport.sent.last
        XCTAssertEqual(configure?.action, "configure")
        XCTAssertEqual(configure?.arguments?["approvalMode"], .string("accept_edits"))
        XCTAssertEqual(configure?.arguments?["expectedWorkspace"], .string(Fixtures.workspace))
    }

    func testHistoryAsksForThePageBeforeTheFirstRow() {
        let (model, transport) = make("chat")
        model.loadOlder()
        let history = transport.sent.last
        XCTAssertEqual(history?.action, "remote_history")
        XCTAssertEqual(history?.arguments?["before"], .string(model.store.visibleEntries.first!.id))
        // A second request waits for the first.
        model.loadOlder()
        XCTAssertEqual(transport.sent.last?.requestId, history?.requestId)
    }

    /// The Mac's acknowledgement can come before the page it is for.
    func testLoadingLastsUntilThePageLands() {
        let (model, transport) = make("chat")
        let first = model.store.visibleEntries.first!.id
        func spin(_ time: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(time)) }
        model.loadOlder()
        ack(model, transport.sent.last)
        spin(0.15)
        XCTAssertTrue(model.historyLoading, "acknowledged, and the page is still on its way")
        deliver(model, ["event": "history", "chat": Fixtures.solo, "before": first, "entries": Fixtures.older(Fixtures.solo), "hasMore": true])
        spin(0.15)
        XCTAssertFalse(model.historyLoading)
        XCTAssertNotEqual(model.store.visibleEntries.first?.id, first)
        // Refused, there is nothing to wait for.
        model.loadOlder()
        ack(model, transport.sent.last, ok: false, error: "History changed; reconnect to refresh this chat")
        XCTAssertFalse(model.historyLoading)
    }

    func testAGapInTheEventsAsksForAFreshSnapshot() {
        let (model, transport) = make("chat")
        XCTAssertEqual(transport.snapshots, 0)
        deliver(model, ["event": "notice", "chat": Fixtures.solo, "message": "late"], skipping: 4)
        XCTAssertTrue(model.store.needsSnapshot)
        XCTAssertEqual(transport.snapshots, 1)
        // Whatever arrives before it lands finds the same gap.
        deliver(model, ["event": "notice", "chat": Fixtures.solo, "message": "later"], skipping: 9)
        XCTAssertEqual(transport.snapshots, 1)
    }

    func testPairingTextIsCheckedAndForgettingDropsIt() {
        let suite = "ProviderHubRemoteMacTests.pairing." + UUID().uuidString
        suites.append(suite)
        let preferences = UserDefaults(suiteName: suite)!
        let model = RemoteModel(transport: NullTransport(), preferences: preferences)
        XCTAssertNotNil(model.connect(text: "not a pairing"))
        XCTAssertFalse(model.isPaired)
        let key = Data(count: 32).base64EncodedString()
        XCTAssertNil(model.connect(text: "{\"host\":\"192.168.1.20\",\"port\":51820,\"sessionId\":\"s\",\"macIdentityPubKey\":\"\(key)\"}"))
        XCTAssertTrue(model.isPaired)
        XCTAssertNotNil(preferences.string(forKey: RemoteModel.pairingKey))
        // A public address is refused, as the Mac's own policy refuses it.
        XCTAssertNotNil(model.connect(text: "{\"host\":\"8.8.8.8\",\"port\":51820,\"sessionId\":\"s\",\"macIdentityPubKey\":\"\(key)\"}"))
        model.forget()
        XCTAssertFalse(model.isPaired)
        XCTAssertEqual(model.status, "Not paired")
        XCTAssertNil(preferences.string(forKey: RemoteModel.pairingKey))
    }

    /// `--demo` answers like a Mac: a steer during the run streams a reply
    /// that lands whole and closes the run.
    func testTheDemoHostAnswersLikeAMac() {
        let suite = "ProviderHubRemoteMacTests.demo." + UUID().uuidString
        suites.append(suite)
        let host = DemoHost()
        let model = RemoteModel(transport: host, preferences: UserDefaults(suiteName: suite)!)
        model.load([])
        host.snapshot()
        XCTAssertTrue(wait(until: { model.selectionBound && model.runIsOpen }))
        model.setDraft("Check the sun direction")
        model.sendDraft()
        XCTAssertTrue(wait(until: { !model.runIsOpen }, timeout: 30), "the demo reply never finished")
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(model.store.visibleEntries.last?.text, Fixtures.streamed)
    }

    private func wait(until condition: () -> Bool, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return true
    }

    /// Claude and Codex wear the owner's transparent artwork, never the
    /// app-icon squares, whether the Mac names it or this app does.
    func testMarksUseTheOwnersArtwork() {
        let claude = Branding.presentation(route: "claude/opus").logo
        XCTAssertEqual(claude["light"].text, "provider-logos/provider-logo-claude-spark.png")
        XCTAssertEqual(claude["scale"], .number(1.15))
        let codex = Branding.presentation(route: "codex/gpt-6.1-sol").logo
        XCTAssertEqual(codex["light"].text, "provider-logos/provider-logo-codex-cloud.png")
        XCTAssertEqual(codex["scale"], .number(0.88))
        XCTAssertTrue(codex["template"].flag)
        XCTAssertEqual(codex["tint"].text, "accent")
        XCTAssertFalse(Branding.logoFiles.contains("provider-logos/provider-logo-claude.png"))
        XCTAssertFalse(Branding.logoFiles.contains("provider-logos/provider-logo-codex.png"))
        XCTAssertNotNil(ProviderMark.artwork("provider-logos/provider-logo-claude-spark.png"))
        XCTAssertNotNil(ProviderMark.artwork("provider-logos/provider-logo-codex-cloud.png"))
        XCTAssertNil(ProviderMark.artwork("provider-logos/provider-logo-claude.png"))

        // The Mac's own presentation wins, scale, template and tint included.
        let sent: RemoteValue = .object(["displayProvider": .string("Codex"), "accent": .string("#705AFF"), "modelLabel": .string("GPT 6.1 Sol"),
            "logo": .object(["light": .string("provider-logos/provider-logo-codex-cloud.png"), "scale": .number(0.9),
                             "template": .bool(true), "tint": .string("accent")])])
        let row: RemoteValue = .object(["route": .string("codex/gpt-6.1-sol"), "label": .string("GPT 6.1 Sol"), "presentation": sent])
        let hosted = Branding.presentation(route: "codex/gpt-6.1-sol", models: [row])
        XCTAssertEqual(hosted.logo["scale"], .number(0.9))
        XCTAssertEqual(hosted.accentHex, "#705AFF")
        // A host on an older catalogue that still names the retired square
        // gets this app's spark for Claude instead.
        let retired: RemoteValue = .object(["route": .string("claude/opus"), "label": .string("Claude Opus 5.5"), "presentation": .object([
            "displayProvider": .string("Claude"), "accent": .string("#B16105"),
            "logo": .object(["light": .string("provider-logos/provider-logo-claude.png")])])])
        XCTAssertEqual(Branding.presentation(route: "claude/opus", models: [retired]).logo["light"].text,
                       "provider-logos/provider-logo-claude-spark.png")
    }
}
