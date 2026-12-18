import AppKit
import XCTest
@testable import ProviderHubRemoteMac
import ProviderHubRemoteCore

final class PanelLaneTests: RemoteTestCase {
    private func click(_ link: String, in view: TranscriptView) throws {
        let storage = view.document.storage
        var position: Int?
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if value as? String == link { position = range.location }
        }
        let index = try XCTUnwrap(position, link)
        XCTAssertTrue(view.textView(view.textView, clickedOnLink: link, at: index))
    }

    func testFleetSelectsOnlyOneLaneAndStopsOnlyThatMember() throws {
        let (model, transport) = make("rows-fleet")
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 630, height: 400))
        view.onStopLane = model.stopLane
        view.show(model.transcript)
        let cards = view.document.keys.filter { $0.kind == .panel }
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.lanes.map(\.name), ["Opus", "Medium", "Scout", "Lin"])
        XCTAssertTrue(view.document.storage.string.contains("Fleet running · 1 of 4"))
        XCTAssertTrue(view.laneViews.isEmpty)
        XCTAssertTrue(view.reveal(entry: "lane5"))
        XCTAssertTrue(try XCTUnwrap(view.laneViews["d2"]).body.string.contains("Sun direction"))
        XCTAssertFalse(view.document.storage.string.contains("Stop"))
        try click("phr:lane:d0", in: view)
        XCTAssertEqual(Array(view.laneViews.keys), ["d0"])
        XCTAssertTrue(view.document.storage.string.contains("Check the importer"))
        try click("phr:stop-lane", in: view)
        XCTAssertEqual(control(transport, "team_member_stop")?.arguments?["member"], .string("m2"))
        try click("phr:lane:d0", in: view)
        XCTAssertTrue(view.laneViews.isEmpty)
        try click("phr:fleet", in: view)
        XCTAssertEqual(view.laneViews.count, 1)
        view.show(nil)
        XCTAssertTrue(view.laneViews.isEmpty)
    }

    func testLaneWindowExpandsFollowsAndKeepsChangesOutside() throws {
        let (model, _) = make("rows-panel")
        var snapshot = try XCTUnwrap(model.transcript)
        snapshot.entries[2].text = String(repeating: "Line of work.\n\n", count: 60)
        snapshot.entries[2].changedFiles = ["Importer.swift"]
        snapshot.entries[2].role = "tool"
        snapshot.entries[2].tool = "apply_patch"
        snapshot.entries[2].summary = "Patched Importer.swift"
        snapshot.entries[3].text = String(repeating: "Progress\n\n", count: 40)
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        view.show(snapshot)
        XCTAssertEqual(view.document.keys.filter { $0.kind == .panel }.count, 2)
        XCTAssertFalse(view.document.keys.contains { $0.kind == .changes })
        snapshot.runIsOpen = false
        view.show(snapshot)
        XCTAssertEqual(view.document.keys.filter { $0.kind == .changes }.flatMap(\.entries).map(\.id), ["lane3"])
        let lane = try XCTUnwrap(view.laneViews["d1"])
        XCTAssertEqual(lane.frame.height, 210)
        XCTAssertEqual(lane.contentView.bounds.maxY, lane.body.frame.height, accuracy: 1)
        snapshot.entries[3].text += "More work."
        view.show(snapshot)
        XCTAssertEqual(lane.contentView.bounds.maxY, lane.body.frame.height, accuracy: 1)
        try click("phr:expand-lane", in: view)
        XCTAssertGreaterThan(lane.frame.height, 210)
        snapshot.canStopLane = false
        view.show(snapshot)
        XCTAssertFalse(view.document.storage.string.contains("Stop"))
        XCTAssertTrue(view.reveal(entry: "lane3"))
    }

    func testNoLedgerKeepsIndividualCardsAndUntaggedHistoryStaysInline() throws {
        let (model, _) = make("rows-fleet")
        var snapshot = try XCTUnwrap(model.transcript)
        snapshot.dispatches = []
        func cards() -> [SegmentKey] {
            TranscriptBuilder.keys(snapshot, expansion: TranscriptExpansion(), style: TranscriptStyle()).filter { $0.kind == .panel }
        }
        XCTAssertEqual(cards().count, 4)
        for index in snapshot.entries.indices { snapshot.entries[index].dispatchID = "" }
        XCTAssertTrue(cards().isEmpty)
    }

    func testPanelFixturesKeepLeadsRankedAndOutOfLanes() throws {
        for scenario in ["rows-panel", "rows-fleet"] {
            let (model, _) = make(scenario)
            let snapshot = try XCTUnwrap(model.transcript)
            let members = Dictionary(uniqueKeysWithValues: snapshot.members.map { member in
                (member["id"].text, member)
            })
            let assignees = Set(snapshot.dispatches.map { $0["to"].text })
            for dispatch in snapshot.dispatches {
                let leadID = dispatch["from"].text
                let lead = try XCTUnwrap(members[leadID], "\(scenario) lead \(leadID)")
                let target = try XCTUnwrap(members[dispatch["to"].text], "\(scenario) target")
                XCTAssertTrue(lead["rank"].text == "boss" || lead["rank"].text == "captain", scenario)
                XCTAssertEqual(target["rank"].text, "member", scenario)
                XCTAssertFalse(assignees.contains(leadID), "\(scenario) lead \(leadID) is also assigned")
            }
        }
    }
}
