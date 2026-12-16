import AppKit
import XCTest
@testable import ProviderHubRemoteMac

final class ActivityTests: XCTestCase {
    private func member(_ id: String, _ verb: String) -> Activity {
        Activity(id: id, name: id, route: "", entryID: id,
                 description: ActivityDescription(verb: verb, live: verb != "Waiting"))
    }

    func testOverviewKeepsTransitionsAndWaitsDistinct() {
        let rows = [member("A", "Reading"), member("B", "Thinking…"), member("C", "Waiting"), member("D", "Stopping…")]
        XCTAssertEqual(ActivityBucket.overview(ActivityBucket.group(rows)), "2 working · 1 waiting · 1 stopping")
        XCTAssertEqual(ActivityBucket.overview(ActivityBucket.group([member("A", "Interrupting for your update…")])),
                       "1 interrupting for your update")
    }

    /// Four or more members share the overview's states, and each state keeps
    /// every member it counts, so the strip draws their marks beside it.
    func testOverviewGroupsKeepEveryMember() {
        let rows = [member("A", "Reading"), member("B", "Waiting"), member("C", "Thinking…"), member("D", "Editing"), member("E", "Stopping…")]
        let groups = ActivityBucket.overviewGroups(ActivityBucket.group(rows))
        XCTAssertEqual(groups.map(\.title), ["working", "waiting", "stopping"])
        XCTAssertEqual(groups[0].people.map(\.id), ["A", "C", "D"])
        XCTAssertTrue(groups[0].live)
        XCTAssertFalse(groups[1].live)
    }

    func testDisclosureSurvivesAChangeInWorkingMemberCount() {
        let strip = ActivityStrip(frame: NSRect(x: 0, y: 0, width: 240, height: 30))
        let rows = [member("A", "Reading"), member("B", "Waiting"), member("C", "Thinking…"), member("D", "Editing")]
        strip.update(rows: rows, brands: [:], note: "", zoom: 1)
        let closed = strip.intrinsicContentSize.height
        XCTAssertTrue(strip.accessibilityPerformPress())
        XCTAssertGreaterThan(strip.intrinsicContentSize.height, closed)
        strip.update(rows: [rows[0]], brands: [:], note: "", zoom: 1)
        strip.update(rows: rows, brands: [:], note: "", zoom: 1)
        XCTAssertGreaterThan(strip.intrinsicContentSize.height, closed)
        strip.update(rows: [], brands: [:], note: "", zoom: 1)
        strip.update(rows: rows, brands: [:], note: "", zoom: 1)
        XCTAssertEqual(strip.intrinsicContentSize.height, closed)
    }
}
