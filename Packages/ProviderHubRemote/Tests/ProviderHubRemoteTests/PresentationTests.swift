import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

final class PresentationTests: XCTestCase {
    private func snapshot(_ entries: [[String: Any]] = [], live: String = "", liveID: String? = nil) -> [String: Any] {
        ["method":"session.snapshot", "params":["cursor":0, "chats":[
            ["id":"a", "title":"A", "status":"ready", "busy":false, "pendingApproval":false,
             "modelLabel":"Sol", "providerLabel":"Codex", "accent":"#705AFF", "approvalMode":"manual"]],
            "selected":["id":"a", "entries":entries, "live":live, "liveID":liveID as Any]]]
    }
    private func delta(_ cursor: Int, _ event: [String: Any]) -> [String: Any] {
        ["method":"session.delta", "params":["cursor":cursor, "event":event]]
    }
    func testStructuredRowsAndToolUpdatesKeepIdentity() throws {
        var store = CompanionStore()
        try store.receive(snapshot([["id":"u1", "role":"user", "text":"Keep my words"],
                                    ["id":"t1", "role":"tool", "text":"", "summary":"Run tests", "detail":"Running…", "tool":"run_shell"]]))
        XCTAssertEqual(store.chats.first?.modelLabel, "Sol")
        XCTAssertEqual(store.chats.first?.accent, "#705AFF")
        XCTAssertEqual(store.entries.map(\.role), ["user", "tool"])
        try store.receive(delta(1, ["event":"entry", "chat":"a", "entry":["id":"t1", "role":"tool", "text":"", "summary":"Run tests", "detail":"Tests passed", "tool":"run_shell"]]))
        XCTAssertEqual(store.entries.count, 2)
        XCTAssertEqual(store.entries.last?.detail, "Tests passed")
        XCTAssertEqual(store.entries.last?.id, "t1")
        XCTAssertFalse(store.entries.last?.isLive ?? true)
    }
    func testStreamingOffsetsSettleWithoutDuplicateReplies() throws {
        var store = CompanionStore()
        try store.receive(snapshot([["id":"a1", "role":"assistant", "text":""]]))
        try store.receive(delta(1, ["event":"delta", "chat":"a", "id":"a1", "offset":0, "text":"Hello ☀"] ))
        try store.receive(delta(2, ["event":"delta", "chat":"a", "id":"a1", "offset":0, "text":"Hello ☀"] ))
        XCTAssertEqual(store.entries.first?.text, "Hello ☀")
        XCTAssertTrue(store.entries.first?.isLive ?? false)
        try store.receive(delta(3, ["event":"entry", "chat":"a", "entry":["id":"a1", "role":"assistant", "text":"Hello ☀ final"]]))
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.text, "Hello ☀ final")
        XCTAssertFalse(store.entries.first?.isLive ?? true)
        try store.receive(delta(4, ["event":"entry", "chat":"b", "entry":["id":"b1", "role":"user", "text":"Another chat"]]))
        XCTAssertEqual(store.entries.count, 1)
    }
    func testMidstreamReconnectAndLegacyEntries() throws {
        var store = CompanionStore()
        try store.receive(snapshot([["id":"a1", "role":"assistant", "text":""]], live:"Hello", liveID:"a1"))
        try store.receive(delta(1, ["event":"delta", "chat":"a", "id":"a1", "offset":5, "text":" again"]))
        XCTAssertFalse(store.needsSnapshot)
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.text, "Hello again")
        // The finished row mends a hole in one row's text; a hole in the events needs a copy.
        try store.receive(delta(2, ["event":"delta", "chat":"a", "id":"a1", "offset":100, "text":"gap"]))
        XCTAssertFalse(store.needsSnapshot)
        XCTAssertEqual(store.entries.first?.text, "Hello again")
        try store.receive(delta(4, ["event":"delta", "chat":"a", "id":"a1", "offset":11, "text":"!"]))
        XCTAssertTrue(store.needsSnapshot)
        try store.receive(snapshot([["role":"user", "text":"Legacy one"], ["role":"assistant", "text":"Legacy two"]]))
        XCTAssertEqual(Set(store.entries.map(\.id)).count, 2)
    }
    func testEntryBudgetAndProviderlessHistory() throws {
        var store = CompanionStore()
        try store.receive(snapshot((0..<35).map { ["id":"r\($0)", "role":"user", "text":"Row \($0)"] }))
        XCTAssertEqual(store.entries.count, 30)
        XCTAssertEqual(store.entries.first?.id, "r5")
        let legacy = try JSONDecoder().decode(RemoteChat.self, from: Data(#"{"id":"a","title":"A","status":"ready","busy":false,"pendingApproval":false}"#.utf8))
        XCTAssertEqual(legacy.displayModel, "Assistant")
        XCTAssertEqual(CompanionTheme.approvalLabel(legacy.approvalMode ?? "manual"), "Manual")
        XCTAssertNil(legacy.active)
        let active = try JSONDecoder().decode(RemoteChat.self, from: Data(#"{"id":"a","title":"A","status":"ready","busy":false,"active":true,"pendingApproval":false}"#.utf8))
        XCTAssertEqual(active.active, true)
    }

    func testBoundedUnicodeStreamDoesNotRequestSnapshotsForever() throws {
        var store = CompanionStore()
        let text = String(repeating: "😀", count: 8000)
        try store.receive(snapshot([["id":"a1", "role":"assistant", "text":text, "isLive":true]]))
        try store.receive(delta(1, ["event":"delta", "chat":"a", "id":"a1", "offset":8000, "text":""]))
        XCTAssertFalse(store.needsSnapshot)
        XCTAssertEqual(store.entries.first?.text, text)
        XCTAssertTrue(store.entries.first?.isLive ?? false)
        try store.receive(delta(2, ["event":"entry", "chat":"a", "entry":["id":"a1", "role":"assistant", "text":text]]))
        XCTAssertFalse(store.entries.first?.isLive ?? true)
    }

    /// Claude and Codex draw their alpha artwork, the spark and the cloud,
    /// whether the mark comes from the bundled catalogue or from a
    /// presentation the Mac sent. No provider names the app-icon squares the
    /// artwork replaced.
    func testClaudeAndCodexDrawTheirAlphaArtworkNeverTheAppIconSquares() {
        let cloud = CompanionBranding.presentation(route: "codex/gpt-6.1-sol", label: "Sol").logo
        XCTAssertEqual(cloud["light"].text, "provider-logos/provider-logo-codex-cloud.png")
        XCTAssertEqual(cloud["scale"].number, 0.88)
        XCTAssertEqual(cloud["template"], .bool(true))
        XCTAssertEqual(cloud["tint"].text, "accent")
        let spark = CompanionBranding.presentation(route: "claude/opus", label: "Opus").logo
        XCTAssertEqual(spark["light"].text, "provider-logos/provider-logo-claude-spark.png")
        XCTAssertEqual(spark["scale"].number, 1.15)
        XCTAssertEqual(spark["template"], .null, "the spark keeps its own colour")
        let squares = ["provider-logos/provider-logo-claude.png", "provider-logos/provider-logo-codex.png"]
        for (provider, value) in CompanionBranding.catalogue["providers"].object {
            XCTAssertFalse(squares.contains(value["logo"]["light"].text) || squares.contains(value["logo"]["dark"].text), provider)
        }
        let sent: RemoteValue = .object(["displayProvider": .string("Codex"), "accent": .string("#705AFF"), "modelLabel": .string("GPT 6.1 Sol"),
            "logo": .object(["light": .string("provider-logos/provider-logo-codex-cloud.png"), "scale": .number(0.88), "template": .bool(true), "tint": .string("accent")])])
        let host = CompanionBranding.presentation(route: "codex/gpt-6.1-sol", models: [.object(["route": .string("codex/gpt-6.1-sol"), "label": .string("Sol"), "presentation": sent])])
        XCTAssertEqual(host.label, "GPT 6.1 Sol")
        XCTAssertEqual(host.logo, sent["logo"], "what the Mac sent is drawn as sent: template, tint and scale")
    }

    /// Inspector Blackboard tiles fill two rows column by column; a lone or odd
    /// last file makes a short column, never an empty row.
    func testRosterKeepsRepeatedProvidersAndResolvesEverySeatsState() {
        let chat = RemoteChat(id: "chat", title: "Team", status: "working", busy: true, pendingApproval: false)
        let states = ["working", "ready", "done", "waiting", "queued", "ready", "ready", "ready", "ready", "ready"]
        let members: [RemoteValue] = states.enumerated().map { index, state in
            .object(["id": .string(String(index)), "choice": .string("antigravity/model|seat"),
                     "status": .string(state), "usage": index == 0 ? .number(0) : .null, "context": .number(100)])
        }
        let team = RemoteValue.object(["enabled": .bool(true), "members": .array(members), "activeMemberIDs": .array([.string("1")])])
        let context = CompanionContext(chat: chat, configuration: .null, team: team, models: [], running: true)
        XCTAssertEqual(context.seats.count, 10)
        XCTAssertEqual(context.seats.prefix(5).map(\.status), [.working, .working, .done, .waiting, .waiting])
        XCTAssertEqual(context.total.used, 0)
        XCTAssertEqual(context.total.limit, 1_000)
        let original: RemoteValue = .object(["template": .bool(false)])
        for key in ["antigravity", "gemini", "devin", "devin-cli"] {
            let logo = original.composerLogo(route: key + "/model")
            XCTAssertTrue(logo["template"].flag)
            XCTAssertEqual(logo["tint"].text, "accent")
        }
        XCTAssertEqual(original.composerLogo(route: "claude/opus"), original)
    }

    func testBlackboardTilesFillTwoRowsColumnByColumn() {
        typealias Layout = ChatSharedBlackboardTileLayout
        XCTAssertTrue(Layout.columns([Int]()).isEmpty)
        XCTAssertEqual(Layout.columns([1]).map(Array.init), [[1]])
        XCTAssertEqual(Layout.columns([1, 2]).map(Array.init), [[1, 2]])
        XCTAssertEqual(Layout.columns(Array(1...5)).map(Array.init), [[1, 2], [3, 4], [5]])
        let full = Layout.columns(Array(0..<Layout.limit))
        XCTAssertEqual(full.count, Layout.limit / Layout.rows)
        XCTAssertEqual(full.map(\.startIndex), Array(stride(from: 0, to: Layout.limit, by: Layout.rows)), "column identities must be unique")
    }
}
