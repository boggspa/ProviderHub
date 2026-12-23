import Foundation
import Observation
import SwiftUI
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// What each message and each key makes stale. A view is drawn again when a
/// part of the model it read has changed, so a part that changes without
/// cause, or that carries along another, draws the screen for nothing.
@MainActor
final class RedrawTests: XCTestCase {
    private final class Transport: CompanionTransport {
        func connect(text: String) {}
        func disconnect() {}
        func snapshot() {}
        func send(_ command: RemoteCommand) {}
    }
    private var suites: [String] = []
    override func tearDown() async throws {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        suites = []
    }

    private static let chat: [String: Any] = ["id": "a", "title": "A", "status": "working", "busy": true, "pendingApproval": false]
    private func open(rows: Int = 3, controls: [String: Any] = [:]) -> CompanionModel {
        let suite = "companion-redraw-test-" + UUID().uuidString
        suites.append(suite)
        let model = CompanionModel(preferences: UserDefaults(suiteName: suite)!, transport: Transport())
        model.status = "Connected"
        let entries = (0..<rows).map { ["id": "r\($0)", "role": "assistant", "text": "Reply \($0)", "isLive": $0 == rows - 1] as [String: Any] }
        model.receiveRemote(["method": "session.snapshot", "params": ["cursor": 0, "chats": [Self.chat], "controls": controls,
            "selected": ["id": "a", "busy": true, "status": "Working", "entries": entries]]])
        return model
    }
    private func event(_ cursor: Int, _ event: [String: Any]) -> [String: Any] {
        ["method": "session.delta", "params": ["cursor": cursor, "event": event.merging(["chat": "a"]) { mine, _ in mine }]]
    }
    /// Every part a view can read, by name.
    private func parts(_ model: CompanionModel) -> [(String, () -> Void)] {
        let store = model.store
        return [("rows", { _ = store.visibleEntries }), ("chats", { _ = store.chats }), ("hasChats", { _ = store.hasChats }),
                ("approval", { _ = store.approval }), ("selectedID", { _ = store.selectedID }), ("notices", { _ = store.notices }),
                ("needsSnapshot", { _ = store.needsSnapshot }), ("controls", { _ = store.controls }), ("team", { _ = store.panel("team") }),
                ("activity", { _ = store.panel("activity") }), ("models", { _ = store.panel("models") }), ("board", { _ = store.tasksBoard }),
                ("busy", { _ = store.selectedBusy }), ("runStatus", { _ = store.selectedStatus }), ("hasOlder", { _ = store.hasOlder }),
                ("summaries", { _ = store.turnSummaries }), ("status", { _ = model.status }), ("draft", { _ = model.draft }),
                ("hasDraft", { _ = model.hasDraft }), ("canSteer", { _ = model.canSteer }), ("selectedChat", { _ = model.selectedChat }),
                ("chatOpen", { _ = model.hasSelectedChat }), ("clock", { _ = model.turnStartedAt }), ("run", { _ = model.runIsOpen })]
    }
    private func stale(_ model: CompanionModel, after change: () -> Void) -> Set<String> {
        final class Told: @unchecked Sendable { var parts = Set<String>() }
        let told = Told()
        for (name, read) in parts(model) { withObservationTracking(read) { told.parts.insert(name) } }
        change()
        return told.parts
    }

    func testAPieceOfAReplyMakesOnlyTheRowsStale() {
        let model = open(), before = model.store.revision
        XCTAssertEqual(stale(model) { model.receiveRemote(event(1, ["event": "delta", "id": "r2", "offset": 7, "text": " and more"])) }, ["rows"])
        XCTAssertEqual(model.store.visibleEntries.last?.text, "Reply 2 and more")
        XCTAssertEqual(model.store.revision, before + 1)
        model.receiveRemote(event(2, ["event": "chats", "chats": [Self.chat]]))
        XCTAssertEqual(model.store.revision, before + 1, "Nothing in that message was new")
    }

    /// A Mac sends its panels again with every inspection, changed or not.
    func testAPanelMakesOnlyItselfStaleAndOnlyWhenItChanged() {
        let team: [String: Any] = ["enabled": true, "members": [["id": "m", "name": "Sol", "status": "working"]]]
        let model = open(controls: ["version": 1, "extensionVersion": 9, "team": team, "activity": ["busy": true]])
        _ = model.store.panel("team"); _ = model.store.panel("activity"); _ = model.store.panel("models")
        XCTAssertEqual(stale(model) { model.receiveRemote(event(1, ["event": "control", "panel": "team", "value": team])) }, [])
        var idle = team; idle["members"] = [["id": "m", "name": "Sol", "status": "idle"]]
        XCTAssertEqual(stale(model) { model.receiveRemote(event(2, ["event": "control", "panel": "team", "value": idle])) }, ["controls", "team"])
        XCTAssertEqual(model.members.first?["status"].text, "idle")
    }

    func testTheListOfChatsAndTheConnectionSayNothingTwice() {
        let model = open()
        XCTAssertEqual(stale(model) { model.receiveRemote(event(1, ["event": "chats", "chats": [Self.chat]])) }, [])
        var renamed = Self.chat; renamed["title"] = "Renamed"
        XCTAssertEqual(stale(model) { model.receiveRemote(event(2, ["event": "chats", "chats": [renamed]])) }, ["chats", "selectedChat"],
                       "The chat is still open, and there are still chats")
        XCTAssertEqual(model.selectedChat?.title, "Renamed")
    }

    /// The field shows each key; the buttons round it change only with the first.
    func testAKeyMakesOnlyTheDraftStale() {
        let model = open(controls: ["version": 1, "extensionVersion": 9])
        XCTAssertEqual(stale(model) { model.draft = "H" }, ["draft", "hasDraft", "canSteer"])
        XCTAssertTrue(model.hasDraft); XCTAssertTrue(model.canSteer)
        XCTAssertEqual(stale(model) { model.draft = "He" }, ["draft"])
        XCTAssertEqual(stale(model) { model.draft = "" }, ["draft", "hasDraft", "canSteer"])
        XCTAssertFalse(model.hasDraft); XCTAssertFalse(model.canSteer)
    }

    /// Between turns the same two answers follow the draft, a file waiting to
    /// go with it, a message on its way and the chat it is for.
    func testWhatCanBeSentFollowsTheDraft() {
        let model = open()
        model.receiveRemote(["method": "session.snapshot", "params": ["cursor": 0, "chats": [["id": "a", "title": "A", "status": "ready", "busy": false, "pendingApproval": false],
                                                                                          ["id": "b", "title": "B", "status": "ready", "busy": false, "pendingApproval": false]],
            "selected": ["id": "a", "busy": false, "status": "Ready", "entries": []] as [String: Any]]])
        XCTAssertFalse(model.canSend)
        model.draft = "  \n"
        XCTAssertFalse(model.hasDraft); XCTAssertFalse(model.canSend)
        model.draft = "Hello"
        XCTAssertTrue(model.hasDraft); XCTAssertTrue(model.canSend)
        model.sendDraft()
        XCTAssertTrue(model.hasDraft, "The text stays until the Mac has it")
        XCTAssertFalse(model.canSend, "It is not sent twice")
        model.draft = "Hello again"
        XCTAssertTrue(model.canSend)
        model.select("b")
        XCTAssertFalse(model.hasDraft); XCTAssertFalse(model.canSend)
        model.attachmentDrafts["b"] = [RemoteDraftAttachment(name: "a.png", data: Data([1]))]
        XCTAssertTrue(model.hasDraft); XCTAssertTrue(model.canSend)
        model.attachmentSending = true
        XCTAssertTrue(model.hasDraft); XCTAssertFalse(model.canSend)
        model.attachmentSending = false
        model.select("a")
        XCTAssertEqual(model.draft, "Hello again"); XCTAssertTrue(model.canSend)
    }

    /// Drawn whole once, the screen then draws only what changed. A Team of
    /// ten and eighty rows once cost three times a whole drawing for each key.
    func testAKeyAndAPieceDrawASmallPartOfThePhonesScreen() {
        assertSmallParts(of: CGSize(width: 390, height: 844), under: 1 / 6)
    }

    /// With the chat list beside it, every row of the transcript was once laid
    /// out for widths nobody sees, so a piece cost a tenth of a whole drawing.
    func testAKeyAndAPieceDrawASmallPartOfTheIPadsScreen() {
        assertSmallParts(of: CGSize(width: 1180, height: 820), under: 1 / 15)
    }

    /// The main thread's own time is compared with itself, so it does not
    /// matter how busy or quick the computer is.
    private func assertSmallParts(of size: CGSize, under share: Double, file: StaticString = #filePath, line: UInt = #line) {
        let routes = ["claude/claude-opus-5", "codex/gpt-6-sol", "mistral/large", "grok/grok-4", "gemini/pro"]
        let members = (0..<10).map { ["id": "m\($0)", "name": "Member \($0)", "route": routes[$0 % 5], "label": "Model \($0)", "status": "working"] as [String: Any] }
        let model = open(controls: ["version": 1, "extensionVersion": 11, "team": ["enabled": true, "status": "working", "members": members],
            "configuration": ["choice": "claude/claude-opus-5|", "workspace": "/tmp", "approvalMode": "manual", "runBusy": true],
            "activity": ["busy": true, "rows": members.prefix(3).map { ["id": $0["id"]!, "name": $0["name"]!, "route": $0["route"]!, "status": "working", "entryID": "", "streaming": true] }]])
        // A table and some code are what a row costs most to lay out.
        let rich = "\n\n| Part | Before | After |\n| --- | :---: | ---: |\n| Writes | access first | refresh first |\n| Reads | twice | once |\n\n```swift\nlet session = try await store.restore()\n```"
        for index in 0..<80 {
            let who = members[index % 10], tool = index % 4 == 3
            model.receiveRemote(event(1 + index, ["event": "entry", "entry": ["id": "row\(index)", "role": tool ? "tool" : "assistant", "tool": tool ? "read_file" : "",
                "text": tool ? "" : "Some **words** about `part \(index)`, enough of them to fill a line or two on a phone." + (index % 4 == 0 ? rich : ""), "summary": "Read a file", "detail": "Done",
                "memberID": who["id"]!, "memberName": who["name"]!, "route": who["route"]!]]))
        }
        model.receiveRemote(event(81, ["event": "entry", "entry": ["id": "live", "role": "assistant", "text": "", "isLive": true, "memberID": "m0", "memberName": "Member 0"]]))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -9000, y: -9000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        window.contentView = host
        func cost(_ change: () -> Void) -> Double {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            change()
            for _ in 0..<2 {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.002))
                host.layoutSubtreeIfNeeded(); CATransaction.flush()
            }
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
        }
        func middle(_ change: () -> Void) -> Double { (0..<7).map { _ in cost(change) }.sorted()[3] }
        let whole = cost { host.rootView = AnyView(CompanionView(model: model).frame(width: size.width, height: size.height)) }
        for _ in 0..<10 { _ = cost {} }
        model.draft = "A draft"
        _ = cost {}
        let key = middle { model.draft += "a" }
        var cursor = 81, offset = 0
        let piece = middle {
            cursor += 1
            model.receiveRemote(event(cursor, ["event": "delta", "id": "live", "offset": offset, "text": "a few more words "])); offset += 17
        }
        window.close()
        let figures = "whole screen \(whole) ms, a key \(key) ms, a piece \(piece) ms"
        XCTAssertLessThan(key, whole * share, figures, file: file, line: line)
        XCTAssertLessThan(piece, whole * share, figures, file: file, line: line)
        if ProcessInfo.processInfo.environment["REDRAW_FIGURES"] != nil { print("FIGURES \(Int(size.width)):", figures) }
    }
}
