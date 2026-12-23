import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// Paging back while a question from before the newest rows still waits. The
/// Mac sends such a question however old it is, with a gap after it.
final class OlderRowsTests: XCTestCase {
    private var cursor = 0
    private func row(_ number: Int) -> [String: Any] { ["id": "r\(number)", "role": "assistant", "text": "Row \(number)", "time": Double(number)] }
    private func question(_ number: Int, _ status: String = "pending") -> [String: Any] {
        ["id": "r\(number)", "role": "assistant", "text": "", "time": Double(number),
         "question": ["id": "q\(number)", "status": status, "mode": "wait", "asker": "Astra", "answers": [:],
                      "questions": [["id": "one", "header": "", "question": "Which?", "options": [], "multiSelect": false]]]]
    }
    private func copy(_ rows: [[String: Any]], more: Bool = true) -> [String: Any] {
        cursor += 1
        return ["method": "session.snapshot", "params": ["cursor": cursor, "selected": ["id": "a", "entries": rows, "hasMore": more],
            "chats": [["id": "a", "title": "A", "status": "Ready", "busy": false, "pendingApproval": false]]]]
    }
    private func event(_ event: [String: Any]) -> [String: Any] {
        cursor += 1
        return ["method": "session.delta", "params": ["cursor": cursor, "event": event.merging(["chat": "a"]) { mine, _ in mine }]]
    }
    private func ids(_ numbers: [Int]) -> [String] { numbers.map { "r\($0)" } }

    func testAnOpenQuestionTakesItsPlaceWhenItsPageComes() throws {
        var store = CompanionStore()
        try store.receive(copy([question(40)] + (71...100).map(row)))
        XCTAssertEqual(store.visibleEntries.first?.id, "r40", "it is there to be answered")
        XCTAssertEqual(store.firstInOrder?.id, "r71", "the rows after it are not")
        try store.receive(event(["event": "history", "before": "r71", "entries": (41...70).map(row), "hasMore": true]))
        XCTAssertEqual(store.visibleEntries.map(\.id), ids([40] + Array(41...100)))
        XCTAssertEqual(store.firstInOrder?.id, "r41")
        try store.receive(event(["event": "history", "before": "r41", "entries": (11...39).map(row) + [question(40)], "hasMore": true]))
        XCTAssertEqual(store.visibleEntries.map(\.id), ids(Array(11...100)), "once, and in its place")
        XCTAssertEqual(store.firstInOrder?.id, "r11")
        XCTAssertTrue(store.hasOlder)
        try store.receive(event(["event": "history", "before": "r11", "entries": (1...10).map(row), "hasMore": false]))
        XCTAssertEqual(store.visibleEntries.map(\.id), ids(Array(1...100)))
        XCTAssertFalse(store.hasOlder)
    }

    /// The page the user asked for goes before the row it was asked from: an
    /// answer to an earlier request changes nothing.
    func testAPageForAnotherPlaceIsLeftOut() throws {
        var store = CompanionStore()
        try store.receive(copy([question(40)] + (71...100).map(row)))
        try store.receive(event(["event": "history", "before": "r40", "entries": (10...39).map(row), "hasMore": true]))
        XCTAssertEqual(store.visibleEntries.map(\.id), ids([40] + Array(71...100)))
    }

    func testAFreshCopyKeepsHistoryAndTheQuestionInIt() throws {
        var store = CompanionStore()
        try store.receive(copy([question(40)] + (71...100).map(row)))
        try store.receive(event(["event": "history", "before": "r71", "entries": [row(39), question(40)] + (41...70).map(row), "hasMore": true]))
        try store.receive(copy([question(40)] + (73...102).map(row)))
        XCTAssertEqual(store.visibleEntries.map(\.id), ids(Array(39...102)))
        XCTAssertEqual(store.firstInOrder?.id, "r39")
        XCTAssertTrue(store.hasOlder)
    }

    /// The Mac names every question still open, so one that is missing was
    /// settled while the device was away, and must not wait here for ever.
    func testAQuestionSettledElsewhereDoesNotStay() throws {
        var store = CompanionStore()
        try store.receive(copy([question(40)] + (71...100).map(row)))
        try store.receive(copy((73...102).map(row)))
        XCTAssertEqual(store.visibleEntries.map(\.id), ids(Array(71...102)), "ahead of its page")
        try store.receive(event(["event": "history", "before": "r71", "entries": [question(40)] + (42...70).map(row), "hasMore": true]))
        try store.receive(copy((75...104).map(row)))
        XCTAssertFalse(store.visibleEntries.contains { $0.question?.status == "pending" }, "and in it")
        XCTAssertEqual(store.visibleEntries.last?.id, "r104")
        XCTAssertTrue(store.hasOlder)
    }

    /// A question asked in the newest page is a row like any other.
    func testAQuestionInTheNewestPage() throws {
        var store = CompanionStore()
        try store.receive(copy((71...99).map(row) + [question(100)]))
        XCTAssertEqual(store.firstInOrder?.id, "r71")
        try store.receive(event(["event": "entry", "entry": question(100, "answered")]))
        XCTAssertEqual(store.visibleEntries.map(\.id), ids(Array(71...100)))
        try store.receive(copy([question(71)] + (72...100).map(row), more: false))
        XCTAssertEqual(store.visibleEntries.map(\.id), ids(Array(71...100)), "nor is one that opens it lost")
        XCTAssertFalse(store.hasOlder)
    }

    func testAnswersComeWhereTheQuestionStands() throws {
        var store = CompanionStore()
        try store.receive(copy([question(40)] + (71...100).map(row)))
        try store.receive(event(["event": "entry", "entry": question(40, "answered")]))
        XCTAssertEqual(store.visibleEntries.first?.question?.status, "answered")
        XCTAssertEqual(store.firstInOrder?.id, "r71", "answering it does not bring the rows after it")
    }
}
