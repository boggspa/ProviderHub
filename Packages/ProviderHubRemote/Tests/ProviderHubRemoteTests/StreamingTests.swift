import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// A busy Team streaming into the phone. A row can leave the newest 30 while
/// its member is still writing, and several members write at once.
final class StreamingTests: XCTestCase {
    private final class Transport: CompanionTransport {
        var snapshots = 0
        var sent: [String] = []
        func connect(text: String) {}
        func disconnect() {}
        func snapshot() { snapshots += 1 }
        func send(_ command: RemoteCommand) { sent.append(command.method) }
    }
    private var suites: [String] = []
    override func tearDown() {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        suites = []
        super.tearDown()
    }

    private func connected() -> (CompanionModel, Transport) {
        let suite = "companion-streaming-test-" + UUID().uuidString, transport = Transport()
        suites.append(suite)
        let model = CompanionModel(preferences: UserDefaults(suiteName: suite)!, transport: transport)
        model.status = "Connected"
        return (model, transport)
    }
    private func reply(_ id: String, _ text: String = "", live: Bool = true, member: String = "m", time: Double? = nil) -> [String: Any] {
        var row: [String: Any] = ["id": id, "role": "assistant", "text": text, "isLive": live, "memberID": member, "memberName": member]
        row["time"] = time
        return row
    }
    private func snapshot(_ cursor: Int, _ rows: [[String: Any]], live: String = "", liveID: String? = nil, hasMore: Bool = false) -> [String: Any] {
        var selected: [String: Any] = ["id": "a", "entries": rows, "live": live, "hasMore": hasMore]
        selected["liveID"] = liveID
        return ["method": "session.snapshot", "params": ["cursor": cursor, "selected": selected,
            "chats": [["id": "a", "title": "A", "status": "working", "busy": true, "pendingApproval": false]]]]
    }
    private func delta(_ cursor: Int, _ event: [String: Any]) -> [String: Any] {
        ["method": "session.delta", "params": ["cursor": cursor, "event": event.merging(["chat": "a"]) { mine, _ in mine }]]
    }

    /// The reply grows where it stands, however many rows have come since,
    /// and the finished row replaces it there.
    func testAReplyThatOutlastsAPageOfRowsStaysInItsPlace() throws {
        for event in ["delta", "older_delta"] {
            let (model, transport) = connected()
            model.receiveRemote(snapshot(0, [reply("slow")]))
            model.receiveRemote(delta(1, ["event": "delta", "id": "slow", "offset": 0, "text": "Hello"]))
            for index in 0..<40 { model.receiveRemote(delta(2 + index, ["event": "entry", "entry": reply("r\(index)", "Done", live: false)])) }
            for index in 0..<200 { model.receiveRemote(delta(42 + index, ["event": event, "id": "slow", "offset": 5 + index, "text": "!"])) }
            XCTAssertEqual(transport.snapshots, 0, event)
            XCTAssertEqual(model.store.visibleEntries.first?.text, "Hello" + String(repeating: "!", count: 200))
            XCTAssertEqual(model.store.visibleEntries.first?.memberID, "m")
            XCTAssertEqual(model.store.visibleEntries.count, 41)
            model.receiveRemote(delta(242, ["event": "entry", "entry": reply("slow", "Finished", live: false)]))
            XCTAssertEqual(model.store.visibleEntries.count, 41)
            XCTAssertEqual(model.store.visibleEntries.first?.text, "Finished")
            XCTAssertEqual(model.store.visibleEntries.last?.id, "r39")
        }
    }

    /// An older Mac's copy holds one member's latest piece as if it were the
    /// whole text. The next piece does not fit it, and nor will any that
    /// follow until the row is finished.
    func testTwoMembersWritingAtOnceNeverAskForACopy() {
        let (model, transport) = connected()
        model.receiveRemote(snapshot(0, [reply("one"), reply("two")], live: " piece", liveID: "two"))
        let asked = transport.sent.count
        for index in 0..<100 {
            model.receiveRemote(delta(1 + index, ["event": "delta", "id": index % 2 == 0 ? "one" : "two", "offset": 500 + index, "text": "more"]))
        }
        XCTAssertEqual(transport.snapshots, 0)
        XCTAssertEqual(transport.sent.count, asked, "the chat was selected again")
        XCTAssertFalse(model.store.needsSnapshot, "the composer would be disabled")
        model.receiveRemote(delta(101, ["event": "entry", "entry": reply("two", "The whole reply", live: false)]))
        XCTAssertEqual(model.store.visibleEntries.last?.text, "The whole reply")
    }

    /// Text from the middle of a row the phone has never had makes no row. The
    /// finished row is older than what is held, so it comes with its page.
    func testTextFromTheMiddleOfARowNotHeldIsLeftOut() {
        let (model, transport) = connected()
        model.receiveRemote(snapshot(0, [reply("first", "Shown", live: false, time: 100)], hasMore: true))
        model.receiveRemote(delta(1, ["event": "older_delta", "id": "above", "offset": 0, "text": "Begins"]))
        model.receiveRemote(delta(2, ["event": "delta", "id": "above", "offset": 900, "text": "goes on"]))
        model.receiveRemote(delta(3, ["event": "entry", "entry": reply("above", "Ends", live: false, time: 40)]))
        XCTAssertEqual(model.store.visibleEntries.map(\.id), ["first"])
        model.receiveRemote(delta(4, ["event": "entry", "entry": reply("next", time: 101)]))
        XCTAssertEqual(model.store.visibleEntries.map(\.id), ["first", "next"])
        XCTAssertEqual(transport.snapshots, 0)
    }

    /// The start of a reply makes its row when nothing announced it, as the
    /// Mac Remote's own check of itself does, and the finished row replaces it.
    func testAReplyNobodyAnnouncedMakesItsRow() {
        for hasMore in [false, true] {
            let (model, transport) = connected()
            model.receiveRemote(snapshot(0, [reply("first", "Shown", live: false, time: 100)], hasMore: hasMore))
            model.receiveRemote(delta(1, ["event": "delta", "id": "new", "offset": 0, "text": "Begins"]))
            model.receiveRemote(delta(2, ["event": "delta", "id": "new", "offset": 6, "text": " and goes on"]))
            XCTAssertEqual(model.store.visibleEntries.map(\.text), ["Shown", "Begins and goes on"])
            XCTAssertEqual(model.store.visibleEntries.last?.isLive, true)
            model.receiveRemote(delta(3, ["event": "entry", "entry": reply("new", "Ends", live: false, time: 101)]))
            XCTAssertEqual(model.store.visibleEntries.map(\.text), ["Shown", "Ends"])
            XCTAssertEqual(transport.snapshots, 0)
        }
    }

    /// A hole in the events is one request, however many messages find it
    /// before the copy lands, and a later hole is another.
    func testAMissedEventAsksForOneCopyAndWaitsForIt() {
        let (model, transport) = connected()
        model.receiveRemote(snapshot(0, [reply("one", "Text")]))
        for index in 5..<60 { model.receiveRemote(delta(index, ["event": "delta", "id": "one", "offset": index, "text": "more"])) }
        XCTAssertTrue(model.store.needsSnapshot)
        XCTAssertEqual(transport.snapshots, 1)
        model.receiveRemote(snapshot(60, [reply("one", "Text and more")]))
        XCTAssertFalse(model.store.needsSnapshot)
        XCTAssertEqual(transport.snapshots, 1)
        model.receiveRemote(delta(63, ["event": "delta", "id": "one", "offset": 13, "text": "!"]))
        XCTAssertEqual(transport.snapshots, 2)
    }

    /// Every row a copy carries goes on from the text it carries.
    func testACopyWithEveryRowsTextLetsAllOfThemGoOn() {
        let (model, transport) = connected()
        model.receiveRemote(snapshot(0, [reply("one", "First ☀"), reply("two", "Second")], live: "Second", liveID: "two"))
        model.receiveRemote(delta(1, ["event": "delta", "id": "one", "offset": 7, "text": " goes on"]))
        model.receiveRemote(delta(2, ["event": "delta", "id": "two", "offset": 4, "text": "nd goes on"]))
        XCTAssertEqual(model.store.visibleEntries.map(\.text), ["First ☀ goes on", "Second goes on"])
        XCTAssertEqual(transport.snapshots, 0)
    }

    /// The Mac cuts a row at 8,000 scalars and so does the phone, wherever in
    /// a piece the limit falls.
    func testALongReplyIsCutWhereTheMacCutsIt() {
        var store = CompanionStore()
        try? store.receive(snapshot(0, [reply("one", String(repeating: "é", count: 7990))]))
        try? store.receive(delta(1, ["event": "delta", "id": "one", "offset": 7990, "text": String(repeating: "x", count: 40)]))
        XCTAssertEqual(store.visibleEntries.first?.text.unicodeScalars.count, 8000)
        try? store.receive(delta(2, ["event": "delta", "id": "one", "offset": 8000, "text": ""]))
        XCTAssertEqual(store.visibleEntries.first?.text.unicodeScalars.count, 8000)
        XCTAssertFalse(store.needsSnapshot)
    }
}
