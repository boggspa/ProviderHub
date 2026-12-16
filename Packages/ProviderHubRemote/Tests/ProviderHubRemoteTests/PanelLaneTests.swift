import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// A Panel's lanes in the transcript (docs/chat-panel.md), shared by the Mac
/// and the phone: each dispatched lane's rows gathered into one card where
/// the lane began, everything else exactly where the Team outline puts it.
final class PanelLaneTests: XCTestCase {
    private typealias Segment = ChatTranscriptSegment<RemoteTranscriptItem>

    private func row(_ id: String, _ role: String = "assistant", member: String, lane: String? = nil, contribution: String = "k",
                     tool: String? = nil, files: [String] = []) -> RemoteEntry {
        var value: [String: Any] = ["id": id, "role": role, "text": role == "tool" ? "" : "Text " + id, "route": "codex/" + member,
                                    "memberID": member, "memberName": member, "contributionID": contribution + member,
                                    "changedFiles": files]
        if let lane { value["dispatchID"] = lane }
        if let tool { value["tool"] = tool; value["detail"] = "Done" }
        return RemoteEntry.decode(value, fallback: id)
    }
    private func gathered(_ entries: [RemoteEntry], open: Bool = false) -> [Segment] {
        ChatTranscriptLanes.gather(Segment.outline(entries.map(RemoteTranscriptItem.init), open: open, isLive: { _ in false })) { lane, first in
            RemoteTranscriptItem(entry: .laneCard(lane, first: first.entry))
        }
    }

    func testLanesGatherIntoOneCardWhereEachBegan() {
        let user = RemoteEntry.decode(["id": "u", "role": "user", "text": "Split it up", "route": "claude/opus"], fallback: "u")
        let entries = [user,
                       row("l1", member: "boss"),
                       row("l2", "tool", member: "boss", tool: "panel_dispatch"),
                       row("l3", "tool", member: "boss", tool: "panel_dispatch"),
                       row("a1", member: "sol", lane: "d1"),
                       row("b1", member: "medium", lane: "d2"),
                       row("a2", "tool", member: "sol", lane: "d1", tool: "read_file"),
                       row("a3", "tool", member: "sol", lane: "d1", tool: "run_shell"),
                       row("b2", "tool", member: "medium", lane: "d2", tool: "apply_patch", files: ["docs/kamino.md"]),
                       row("a4", member: "sol", lane: "d1"),
                       row("l4", member: "boss", contribution: "k2")]
        let segments = gathered(entries)
        let ids = segments.map(\.id)
        // One card per lane, in the order the lanes began; no lane row stays outside its card.
        XCTAssertEqual(ids.filter { $0.hasPrefix("panel-lane-") }, ["panel-lane-d1", "panel-lane-d2"])
        XCTAssertLessThan(ids.firstIndex(of: "panel-lane-d1")!, ids.firstIndex(of: "panel-lane-d2")!)
        for id in ["a1", "a4", "b1", "speaker-a1", "speaker-b1"] { XCTAssertFalse(ids.contains(id), id) }
        // The lead's rows and the user's message stay in the main column.
        XCTAssertTrue(ids.contains("u") && ids.contains("speaker-l1") && ids.contains("l4"))
        // A card's stand-in names its lane, member and route, and is never a lane row itself.
        guard case .entry(let card) = segments[ids.firstIndex(of: "panel-lane-d1")!].content else { return XCTFail("no card") }
        XCTAssertEqual(card.kind, ChatTranscriptLanes.kind)
        XCTAssertEqual(card.dispatchID, "d1")
        XCTAssertEqual(card.memberID, "sol")
        XCTAssertEqual(card.route, "codex/sol")
        XCTAssertNil(ChatTranscriptLanes.card(card))
        XCTAssertEqual(ChatTranscriptLanes.lane(ofCard: segments[ids.firstIndex(of: "panel-lane-d1")!]), "d1")

        // Each shown card's rows, oldest first; a page without the card has none of its rows.
        let items = entries.map(RemoteTranscriptItem.init)
        let rows = ChatTranscriptLanes.rows(items, shown: segments)
        XCTAssertEqual(rows["d1"]?.map(\.id), ["a1", "a2", "a3", "a4"])
        XCTAssertEqual(rows["d2"]?.map(\.id), ["b1", "b2"])
        XCTAssertEqual(ChatTranscriptLanes.rows(items, shown: segments.filter { $0.id != "panel-lane-d2" }).keys.sorted(), ["d1"])
        // A live row keeps its card on a paged window.
        XCTAssertEqual(ChatTranscriptLanes.liveCards(items, live: ["a4", "l4"]), ["panel-lane-d1"])
        XCTAssertEqual(ChatTranscriptLanes.liveCards(items, live: []), [])
    }

    func testATeamOutlineIsUntouched() {
        let entries = [row("a1", member: "sol"), row("a2", "tool", member: "sol", tool: "read_file"),
                       row("a3", "tool", member: "sol", tool: "run_shell"), row("b1", member: "medium")]
        let plain = Segment.outline(entries.map(RemoteTranscriptItem.init), open: false, isLive: { _ in false })
        XCTAssertEqual(gathered(entries).map(\.id), plain.map(\.id))
    }

    func testCardStatusWords() {
        XCTAssertEqual(ChatTranscriptLanes.status(dispatch: "working", member: "waiting", running: true), "Waiting")
        XCTAssertEqual(ChatTranscriptLanes.status(dispatch: "working", member: "working", running: true), "Working")
        XCTAssertEqual(ChatTranscriptLanes.status(dispatch: "working", member: "working", running: false), "Paused",
                       "a lane still open while the run is stopped")
        XCTAssertEqual(ChatTranscriptLanes.status(dispatch: "done", member: "done", running: false), "Done")
        XCTAssertEqual(ChatTranscriptLanes.status(dispatch: "superseded", member: nil, running: false), "Set aside")
        XCTAssertEqual(ChatTranscriptLanes.status(dispatch: nil, member: nil, running: false), "")
        XCTAssertTrue(ChatTranscriptLanes.running("queued") && !ChatTranscriptLanes.running("done"))
    }

    func testLeadToolsReadAsPanelSteps() {
        XCTAssertEqual(ChatToolDisplay.describe(tool: "panel_dispatch", summary: "Panel dispatch: Sol", live: false).verb, "Dispatched")
        XCTAssertEqual(ChatToolDisplay.describe(tool: "panel_dispatch", summary: "Panel dispatch: Sol", live: false).subject, "Sol")
        XCTAssertEqual(ChatToolDisplay.describe(tool: "panel_await", summary: "Panel: watching lanes", live: true).verb, "Watching the lanes")
        XCTAssertEqual(ChatToolDisplay.describe(tool: "panel_assign", summary: "Panel task assignment", live: false).verb, "Assigned a task")
        XCTAssertEqual(ChatToolDisplay.glyph("panel_dispatch"), "handoff")
        XCTAssertEqual(ChatToolDisplay.activity(["panel_dispatch", "panel_dispatch", "panel_await"]), "2 dispatches, 1 lane check")
    }

    func testWireRowsCarryTheirLane() {
        XCTAssertEqual(RemoteEntry.decode(["id": "x", "role": "assistant", "dispatchID": "d9"], fallback: "x").dispatchID, "d9")
        XCTAssertEqual(RemoteEntry.decode(["id": "y", "role": "assistant"], fallback: "y").dispatchID, "")
        XCTAssertNil(RemoteTranscriptItem(entry: RemoteEntry.decode(["id": "y", "role": "assistant"], fallback: "y")).dispatchID)
    }
}
