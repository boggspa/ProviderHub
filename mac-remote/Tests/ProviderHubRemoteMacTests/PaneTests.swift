import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The Mac's pane keys and drops (ChatWorkspaceUI, ChatSplitWorkspace), and
/// ⌘Return's Send and Start Fresh (ChatModel.send(thenStartFresh:)).
final class PaneTests: RemoteTestCase {
    private func controller(version: Int = 8) -> (MainWindowController, RemoteModel, NullTransport, NSView) {
        let (model, transport) = make("chat")
        model.load([Fixtures.snapshot(Fixtures.solo, busy: false, extra: ["extensionVersion": version])])
        let controller = MainWindowController(model: model, preferences: defaults(), size: NSSize(width: 1600, height: 1000), fixed: true)
        controller.toggleSidebar(nil)
        controller.toggleInspector(nil)
        return (controller, model, transport, controller.window!.contentView!)
    }

    private func item(_ action: Selector) -> NSMenuItem { NSMenuItem(title: "", action: action, keyEquivalent: "") }

    func testMaximizeFillsTheWindowAndTheNextPaneTakesItsPlace() throws {
        let (controller, model, _, content) = controller()
        defer { controller.window?.close() }
        let maximize = item(#selector(MainWindowController.toggleMaximizedPane(_:)))
        XCTAssertFalse(controller.validateMenuItem(maximize), "one pane has nothing to maximize over")
        controller.showChatPane(Fixtures.team, sideBySide: true)
        XCTAssertEqual(views(CenterView.self, in: content).count, 2)
        XCTAssertTrue(controller.validateMenuItem(maximize))
        XCTAssertEqual(maximize.title, "Maximize Pane")

        controller.toggleMaximized(0)
        XCTAssertEqual(controller.maximizedPane, 0)
        let alone = try XCTUnwrap(views(CenterView.self, in: content).first)
        XCTAssertEqual(views(CenterView.self, in: content).count, 1, "the others wait, open, off screen")
        XCTAssertGreaterThan(alone.frame.width, 1400)
        _ = controller.validateMenuItem(maximize)
        XCTAssertEqual(maximize.title, "Show All Panes")
        XCTAssertFalse(controller.validateMenuItem(item(#selector(MainWindowController.closeChatPane(_:)))),
                       "the window's own pane never closes")

        // ⌥⌘] moves on, and the next pane takes the window; ⌥⌘[ comes back.
        controller.nextPane(nil)
        XCTAssertEqual(controller.maximizedPane, 1)
        XCTAssertEqual(views(CenterView.self, in: content).count, 1)
        XCTAssertEqual(controller.paneModels.first?.selectedChatID, Fixtures.team)
        controller.previousPane(nil)
        XCTAssertEqual(controller.maximizedPane, 0)

        controller.toggleMaximizedPane(nil)
        XCTAssertNil(controller.maximizedPane)
        XCTAssertEqual(views(CenterView.self, in: content).count, 2, "Show All Panes gives them their room back")
        XCTAssertEqual(model.selectedChatID, Fixtures.solo)
    }

    func testTheDropZonesAreTheMacs() {
        let size = NSSize(width: 800, height: 600)
        let any: (PaneDropZone) -> Bool = { _ in true }
        XCTAssertEqual(PaneDropZone.at(NSPoint(x: 50, y: 300), in: size, allowed: any), .left)
        XCTAssertEqual(PaneDropZone.at(NSPoint(x: 790, y: 300), in: size, allowed: any), .right)
        XCTAssertEqual(PaneDropZone.at(NSPoint(x: 400, y: 10), in: size, allowed: any), .top)
        XCTAssertEqual(PaneDropZone.at(NSPoint(x: 400, y: 590), in: size, allowed: any), .bottom)
        XCTAssertEqual(PaneDropZone.at(NSPoint(x: 400, y: 300), in: size, allowed: any), .center)
        // The band is a quarter of the pane, at most 120 points.
        XCTAssertEqual(PaneDropZone.at(NSPoint(x: 130, y: 300), in: size, allowed: any), .center)
        XCTAssertEqual(PaneDropZone.at(NSPoint(x: 30, y: 100), in: NSSize(width: 160, height: 600), allowed: any), .left)
        // An edge that is not allowed gives way to the next nearest, then the middle.
        XCTAssertEqual(PaneDropZone.at(NSPoint(x: 20, y: 30), in: size) { $0 != .left }, .top)
        XCTAssertEqual(PaneDropZone.at(NSPoint(x: 50, y: 300), in: size) { $0 == .center }, .center)
        XCTAssertEqual(PaneDropZone.left.preview(in: NSRect(x: 0, y: 0, width: 800, height: 600)), NSRect(x: 0, y: 0, width: 400, height: 600))
        XCTAssertEqual(PaneDropZone.bottom.preview(in: NSRect(x: 0, y: 0, width: 800, height: 600)), NSRect(x: 0, y: 300, width: 800, height: 300))
        XCTAssertEqual(ChatDrag.chat({
            let board = NSPasteboard(name: NSPasteboard.Name("PaneTests-\(UUID().uuidString)"))
            board.clearContents()
            board.writeObjects([ChatDrag.item(Fixtures.team)])
            return board
        }()), Fixtures.team)
    }

    func testAChatDroppedOnAPaneEdgeOpensBesideItAndInTheMiddleTakesItsPlace() throws {
        let (controller, model, transport, content) = controller()
        defer { controller.window?.close() }
        let pane = try XCTUnwrap(views(CenterView.self, in: content).first)
        let right = NSPoint(x: pane.bounds.width - 10, y: pane.bounds.midY)
        XCTAssertEqual(pane.chatZone(Fixtures.team, at: right), .right)
        pane.onDropChat?(Fixtures.team, .right)
        let both = views(CenterView.self, in: content)
        XCTAssertEqual(both.count, 2)
        let frames = both.map { $0.convert($0.bounds, to: content) }
        XCTAssertLessThanOrEqual(frames[0].maxX, frames[1].minX + 1, "dropped on the right edge, opened on the right")
        XCTAssertNotNil(transport.sent.last { $0.chat == Fixtures.team }?.pane)

        // A chat already on screen is only brought forward: its edges take nothing.
        XCTAssertEqual(pane.chatZone(Fixtures.team, at: NSPoint(x: 10, y: pane.bounds.midY)), .center)
        pane.onDropChat?(Fixtures.team, .center)
        XCTAssertEqual(views(CenterView.self, in: content).count, 2)

        // In the middle of the window's own pane, the chat takes its place.
        pane.onDropChat?(Fixtures.idle, .center)
        XCTAssertEqual(model.selectedChatID, Fixtures.idle)
        XCTAssertEqual(views(CenterView.self, in: content).count, 2)
    }

    func testAMacBeforeSplitPanesTakesADropOnlyInTheMiddle() throws {
        let (controller, model, _, content) = controller(version: 7)
        defer { controller.window?.close() }
        let pane = try XCTUnwrap(views(CenterView.self, in: content).first)
        XCTAssertEqual(pane.chatZone(Fixtures.team, at: NSPoint(x: pane.bounds.width - 10, y: pane.bounds.midY)), .center)
        pane.onDropChat?(Fixtures.team, .right)
        XCTAssertEqual(views(CenterView.self, in: content).count, 1)
        pane.onDropChat?(Fixtures.team, .center)
        XCTAssertEqual(model.selectedChatID, Fixtures.team)
    }

    // MARK: ⌘Return

    func testCommandReturnSendsThenStartsAChatSetUpTheSame() throws {
        let (model, transport) = make("chat")
        model.load([Fixtures.snapshot(Fixtures.solo, busy: false, extra: ["extensionVersion": 10])])
        XCTAssertTrue(model.canStartFresh)
        model.setDraft("Tighten the intro")
        model.sendDraftThenStartFresh()
        let send = try XCTUnwrap(transport.sent.last { $0.method == "chat.send" })
        XCTAssertEqual(send.chat, Fixtures.solo)
        XCTAssertEqual(send.text, "Tighten the intro")
        let create = try XCTUnwrap(control(transport, "remote_create"))
        XCTAssertEqual(create.arguments?["choice"]?.text, "codex/gpt-6.1-sol|")
        XCTAssertEqual(create.arguments?["workspace"]?.text, Fixtures.workspace)
        XCTAssertEqual(create.arguments?["effort"]?.text, "high")
        XCTAssertEqual(create.arguments?["approvalMode"]?.text, "manual")
        XCTAssertNil(create.arguments?["team"], "a chat without a Team starts without one")
        // The Mac's new chat comes on screen here; the first keeps working there.
        ack(model, create, result: ["chat": Fixtures.other])
        XCTAssertEqual(model.selectedChatID, Fixtures.other)
        XCTAssertEqual(transport.sent.last { $0.method == "chat.select" }?.chat, Fixtures.other)
    }

    func testCommandReturnCarriesTheTeamAndSaysWhenTheMacCouldNot() throws {
        let (model, transport) = make("team")
        model.load([Fixtures.snapshot(Fixtures.team, busy: false, extra: ["extensionVersion": 10])])
        model.setDraft("Check the sun direction")
        model.sendDraftThenStartFresh()
        let create = try XCTUnwrap(control(transport, "remote_create"))
        let team = try XCTUnwrap(create.arguments?["team"])
        XCTAssertEqual(team["enabled"], .bool(true))
        XCTAssertEqual(team["members"].rows.map { $0["name"].text }, ["Sol", "Opus", "Medium"])
        XCTAssertEqual(team["members"].rows.map { $0["responsibility"].text }, ["Importer and renderer", "Review", "Docs"])
        XCTAssertEqual(team["members"].rows.first?["id"], .null, "each member's settings only, as the Mac's Cmd+Return sends them")
        ack(model, create, result: ["chat": Fixtures.other, "notice": "The new chat started without its Team: no route."])
        XCTAssertEqual(model.composeNotice, "The new chat started without its Team: no route.")
    }

    func testCommandReturnOnlySendsOnAnOlderMacOrDuringARun() throws {
        let (model, transport) = make("chat")
        model.load([Fixtures.snapshot(Fixtures.solo, busy: false, extra: ["extensionVersion": 9])])
        XCTAssertFalse(model.canStartFresh)
        model.setDraft("Just send this")
        model.sendDraftThenStartFresh()
        XCTAssertEqual(transport.sent.last { $0.method == "chat.send" }?.text, "Just send this")
        XCTAssertNil(control(transport, "remote_create"))

        let (busy, busyTransport) = make("chat")
        busy.load([Fixtures.snapshot(Fixtures.solo, busy: true, extra: ["extensionVersion": 10])])
        busy.setDraft("Steer instead")
        busy.sendDraftThenStartFresh()
        XCTAssertNil(control(busyTransport, "remote_create"), "during a run ⌘Return steers, as Return does")
    }
}
