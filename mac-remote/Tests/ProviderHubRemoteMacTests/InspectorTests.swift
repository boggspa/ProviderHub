import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The inspector's panes and sections, the menus' approval keys, and the
/// fields that grow as they are typed in: the Mac's, on the remote.
final class InspectorTests: RemoteTestCase {
    private func inspector(_ model: RemoteModel) -> InspectorView {
        let inspector = InspectorView()
        inspector.frame = NSRect(x: 0, y: 0, width: 320, height: 1400)
        inspector.show(.team)
        inspector.update(model)
        inspector.layoutSubtreeIfNeeded()
        return inspector
    }

    private func headers(_ inspector: InspectorView) -> [String] { views(SectionHeader.self, in: inspector).map(\.shown) }

    func testTheInspectorHasTheMacsFiveTabs() {
        XCTAssertEqual(InspectorPane.allCases.map(\.label), ["Changes", "Team", "Side Chat", "Processes", "Browser"])
        XCTAssertEqual(InspectorPane.allCases.map(\.title), ["File Changes", "Team", "Side Chat", "Background Processes", "Browser"])
        XCTAssertNil(InspectorPane(rawValue: "todos"), "To-dos is a section of the Team pane now")
        XCTAssertEqual(InspectorSection(rawValue: "blackboard"), .blackboard)
    }

    func testTheTeamPaneFoldsItsSectionsAsTheMacDoes() {
        let (model, _) = make("team")
        deliver(model, ["event": "control", "chat": Fixtures.team, "panel": "blackboard", "value": Fixtures.panels(Fixtures.team, busy: true)["blackboard"] ?? NSNull()])
        let pane = inspector(model)
        // The Team and its files start open; To-dos and the Blackboard closed.
        XCTAssertEqual(headers(pane), ["v Team", "> To-dos 3/7", "> Blackboard 3/48", "v Images & attachments 0"])
        XCTAssertEqual(views(LaneCard.self, in: pane).count, 0)
        XCTAssertTrue(views(NSTextField.self, in: pane).contains { $0.stringValue == "One contribution each." })
        views(SectionHeader.self, in: pane)[1].performClick(nil)
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(headers(pane)[1], "v To-dos 3/7")
        XCTAssertEqual(views(LaneCard.self, in: pane).count, 3, "Sol's, Opus's and the shared list")
        views(SectionHeader.self, in: pane)[0].performClick(nil)
        XCTAssertEqual(headers(pane)[0], "> Team")
        XCTAssertTrue(views(MemberCard.self, in: pane).isEmpty, "a folded Team hides its members")
        // A working Team offers Stop Team in its header, as the Mac's does.
        var stopped = false
        pane.onStopTeam = { stopped = true }
        let stop = views(NSButton.self, in: pane).first { $0.attributedTitle.string == "Stop Team" }
        stop?.performClick(nil)
        XCTAssertTrue(stopped)
        // A snapshot or a menu can open one section and show the pane.
        let other = inspector(model)
        other.reveal(.blackboard)
        other.layoutSubtreeIfNeeded()
        XCTAssertEqual(headers(other)[2], "v Blackboard 3/48")
        XCTAssertTrue(views(NSTextField.self, in: other).contains { $0.stringValue.hasPrefix("Pinned facts, decisions and files") })
    }

    func testAllowAndDenyAnswerOnlyTheApprovalOnScreen() {
        let (model, transport) = make("approval")
        let controller = MainWindowController(model: model, preferences: defaults(), fixed: true)
        defer { controller.window?.close() }
        let allow = NSMenuItem(title: "Allow Once", action: #selector(MainWindowController.allowOnce(_:)), keyEquivalent: "y")
        let deny = NSMenuItem(title: "Deny", action: #selector(MainWindowController.deny(_:)), keyEquivalent: "d")
        XCTAssertTrue(controller.validateMenuItem(allow))
        XCTAssertTrue(controller.validateMenuItem(deny))
        controller.allowOnce(nil)
        XCTAssertEqual(transport.sent.last?.method, "chat.approve")
        XCTAssertEqual(transport.sent.last?.allow, true)
        let (calm, _) = make("chat")
        let other = MainWindowController(model: calm, preferences: defaults(), fixed: true)
        defer { other.window?.close() }
        XCTAssertFalse(other.validateMenuItem(allow), "nothing to answer")
    }

    func testAnAnswerFieldGrowsFromTwoLinesToSix() {
        let field = GrowingTextField(string: "", lines: 2...6)
        field.font = Theme.font(12.5)
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 20)
        let two = field.intrinsicContentSize.height
        field.stringValue = "short"
        XCTAssertEqual(field.intrinsicContentSize.height, two, "a short answer keeps two lines")
        field.stringValue = String(repeating: "a longer answer that wraps ", count: 4)
        let grown = field.intrinsicContentSize.height
        XCTAssertGreaterThan(grown, two)
        field.stringValue = String(repeating: "a much longer answer that keeps wrapping ", count: 40)
        let capped = field.intrinsicContentSize.height
        XCTAssertEqual(capped, (two - 2) / 2 * 6 + 2, accuracy: 0.5, "six lines at most")
    }
}
