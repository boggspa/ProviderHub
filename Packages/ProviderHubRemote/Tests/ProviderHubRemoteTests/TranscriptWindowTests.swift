import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// The transcript's window over its outline (ChatTranscriptWindow), shared by
/// the Mac and the phone: what it holds while following and while reading
/// history, how it grows, and that it never jumps as rows arrive above or below.
final class TranscriptWindowTests: XCTestCase {
    private typealias Segment = ChatTranscriptSegment<RemoteTranscriptItem>
    private typealias Window = ChatTranscriptWindow

    private func reply(_ id: String, member: String = "sol", text: String? = nil) -> RemoteEntry {
        RemoteEntry.decode(["id": id, "role": "assistant", "text": text ?? "Reply " + id, "route": "codex/" + member,
                            "memberID": member, "memberName": member], fallback: id)
    }
    private func question(_ id: String) -> RemoteEntry {
        RemoteEntry.decode(["id": id, "role": "user", "text": "Question " + id, "route": "codex/sol"], fallback: id)
    }
    private func tool(_ id: String) -> RemoteEntry {
        RemoteEntry.decode(["id": id, "role": "tool", "tool": "run_shell", "detail": "Done", "route": "codex/sol",
                            "memberID": "sol", "memberName": "sol"], fallback: id)
    }
    private func outline(_ entries: [RemoteEntry]) -> [Segment] {
        Segment.outline(entries.map(RemoteTranscriptItem.init), open: false, isLive: { _ in false })
    }
    /// A solo conversation: a question, then a reply under its header.
    private func turns(_ count: Int, from start: Int = 0) -> [RemoteEntry] {
        (start..<start + count).flatMap { [question("q\($0)"), reply("a\($0)", member: "")] }
    }

    func testFollowingHoldsTheLatestPage() {
        let rows = outline(turns(200))
        let shown = Window().visible(rows)
        XCTAssertEqual(shown.segments.map(\.id), Segment.visibleTail(rows, limit: Window.page).map(\.id))
        XCTAssertTrue(shown.hasEarlier)
        XCTAssertFalse(shown.hasLater)
        // The latest page moves on as rows arrive; it never grows.
        XCTAssertNil(Window().earlier(in: rows))
    }

    func testAHeldWindowKeepsItsFirstRowWhateverArrivesBelow() {
        let entries = turns(200)
        let held = Window().held(in: outline(entries))
        let first = held.visible(outline(entries)).segments.first?.id
        // Thirty turns more stay inside `cap`, so all of them are drawn.
        let more = outline(entries + turns(30, from: 200))
        let shown = held.visible(more)
        XCTAssertEqual(shown.segments.first?.id, first, "a row arriving below pushed one out of the top")
        XCTAssertEqual(shown.segments.last?.id, more.last?.id)
        XCTAssertFalse(shown.hasLater)
    }

    func testGrowingEarlierAddsAChunkAndStopsAtTheFirstRow() throws {
        let rows = outline(turns(200))
        var window = Window().held(in: rows)
        let lower = window.range(in: rows).lowerBound
        window = try XCTUnwrap(window.earlier(in: rows))
        XCTAssertEqual(window.range(in: rows).lowerBound, lower - Window.chunk)
        while let grown = window.earlier(in: rows) { window = grown }
        XCTAssertEqual(window.range(in: rows).lowerBound, 0)
        XCTAssertFalse(window.visible(rows).hasEarlier)
        // A held window lays out at most `cap` rows: those far below go.
        XCTAssertEqual(window.range(in: rows).count, Window.cap)
        XCTAssertTrue(window.visible(rows).hasLater)
    }

    func testGrowingLaterLetsGoOfTheTopPastTheCapAndMeetsTheLatest() throws {
        let rows = outline(turns(400))
        var window = Window().around(10, in: rows)
        XCTAssertTrue(window.visible(rows).hasLater, "a far jump should stop above the latest rows")
        var steps = 0
        while let grown = window.later(in: rows) {
            window = grown; steps += 1
            XCTAssertLessThanOrEqual(window.range(in: rows).count, Window.cap)
        }
        XCTAssertGreaterThan(steps, 0)
        XCTAssertFalse(window.visible(rows).hasLater)
        XCTAssertNil(window.last, "a window that reaches the latest row runs on with it")
        XCTAssertEqual(window.range(in: rows).upperBound, rows.count)
    }

    func testJumpsInsideTheWindowOrNearTheEndHoldWhatIsThere() {
        let rows = outline(turns(400))
        let tail = Window()
        // Inside the latest page: that page, held.
        let inside = tail.around(rows.count - 30, in: rows)
        XCTAssertEqual(inside.visible(rows).segments.map(\.id), tail.visible(rows).segments.map(\.id))
        XCTAssertNotEqual(inside.start, .tail)
        // Just above it: the latest rows out to it, which reach the end.
        let near = tail.around(rows.count - Window.page - 30, in: rows)
        XCTAssertFalse(near.visible(rows).hasLater)
        XCTAssertTrue(near.visible(rows).segments.contains { $0.id == rows[rows.count - Window.page - 30].id })
        // Far back: a page around it, which grows as the reader moves.
        let far = tail.around(100, in: rows)
        XCTAssertTrue(far.visible(rows).hasLater)
        XCTAssertTrue(far.range(in: rows).contains(100))
    }

    /// The phone receives older pages above its first row. The window holds
    /// by id, so a page landing above it never moves what it shows; the
    /// window takes the new rows a chunk at a time as it grows.
    func testAnEarlierPageLandsAboveAHeldWindowWithoutMovingIt() throws {
        let latest = turns(15, from: 100)
        var window = Window().held(in: outline(latest))
        while let grown = window.earlier(in: outline(latest)) { window = grown }
        let before = window.visible(outline(latest))
        XCTAssertFalse(before.hasEarlier)
        let page = turns(15, from: 85)
        let rows = outline(page + latest)
        let after = window.visible(rows)
        XCTAssertEqual(after.segments.map(\.id), before.segments.map(\.id), "the page moved the window")
        XCTAssertTrue(after.hasEarlier)
        let grown = try XCTUnwrap(window.earlier(in: rows))
        XCTAssertEqual(grown.range(in: rows).lowerBound, rows.count - after.segments.count - Window.chunk)
    }

    /// A page from the same member can hold the reply that opened the
    /// section the phone's first rows belong to. That section's header moves
    /// up to the reply, and the header the window started at is gone; the
    /// window finds the row it headed instead of falling back to the latest.
    func testASectionThatGainsEarlierRowsKeepsTheWindowAtItsRow() throws {
        let latest = (11..<20).map { tool("t\($0)") } + turns(20, from: 100)
        let first = try XCTUnwrap(outline(latest).first)
        XCTAssertEqual(first.id, "speaker-t11")
        var window = Window()
        window.start = .segment(first.id)
        let rows = outline((0..<11).map { reply("r\($0)") } + latest)
        XCTAssertFalse(rows.contains { $0.id == "speaker-t11" })
        let shown = window.visible(rows)
        XCTAssertEqual(shown.segments.first?.id, "speaker-r10")
        XCTAssertEqual(shown.segments.dropFirst().first?.id, "fold-t11", "the window lost its first row")
        XCTAssertEqual(shown.borrowed, ["speaker-r10"])
        XCTAssertTrue(shown.hasEarlier)
    }

    /// Tool rows fold once three run together, so a window held at one of
    /// them finds it in the fold.
    func testAWindowHeldAtARowThatJoinsAFoldFindsTheFold() {
        let start = turns(5) + [reply("lead"), tool("x1"), tool("x2")] + turns(5, from: 50)
        var window = Window()
        window.start = .segment("x1")
        XCTAssertTrue(outline(start).contains { $0.id == "x1" })
        let folded = outline(Array(start.prefix(13)) + [tool("x3")] + Array(start.dropFirst(13)))
        let index = window.range(in: folded).lowerBound
        guard case .fold(let items) = folded[index].content else { return XCTFail("the window did not start at the fold") }
        XCTAssertTrue(items.contains { $0.id == "x1" })
    }
}
