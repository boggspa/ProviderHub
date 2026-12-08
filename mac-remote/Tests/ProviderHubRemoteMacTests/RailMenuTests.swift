import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The right-click menu on a rail row: the Mac's items, which of them this
/// host can run, and the commands they send.
final class RailMenuTests: RemoteTestCase {
    /// Titles and enabled states, with the "Open in" submenu flattened under its heading.
    private func entries(_ menu: NSMenu) -> [String: Bool] {
        var result: [String: Bool] = [:]
        for item in menu.items where !item.isSeparatorItem {
            result[item.title] = item.isEnabled
            for child in item.submenu?.items ?? [] { result[item.title + " > " + child.title] = child.isEnabled }
        }
        return result
    }

    private func window(extension version: Int) throws -> (MainWindowController, RemoteModel) {
        let model = RemoteModel(transport: NullTransport(), preferences: defaults())
        model.load([Fixtures.snapshot(Fixtures.solo, busy: false,
                                      extra: ["extensionVersion": version, "tasks": Fixtures.board()])])
        return (MainWindowController(model: model, preferences: defaults(), fixed: true), model)
    }

    func testAnExtensionEightMacSplitsAndBoardsButCannotRenameOrDelete() throws {
        let (controller, _) = try window(extension: 8)
        defer { controller.window?.close() }
        let flat = entries(try XCTUnwrap(controller.chatMenu(Fixtures.team)))
        XCTAssertEqual(flat["Open in > Split View"], true)
        XCTAssertEqual(flat["Open in > Split View Below"], true)
        XCTAssertEqual(flat["Rename"], false, "rename needs the Mac's extension 9")
        XCTAssertEqual(flat["Delete…"], false, "delete needs the Mac's extension 9")
        XCTAssertTrue(flat.keys.contains("Show on Tasks board") || flat.keys.contains("Remove from Tasks board"))
    }

    func testTheSelectedChatIsNotSplitBesideItself() throws {
        let (controller, _) = try window(extension: 9)
        defer { controller.window?.close() }
        let flat = entries(try XCTUnwrap(controller.chatMenu(Fixtures.solo)))
        XCTAssertEqual(flat["Open in > Split View"], false)
        XCTAssertEqual(flat["Rename"], true, "an idle chat can be renamed on extension 9")
        XCTAssertEqual(flat["Delete…"], true)
        XCTAssertNil(controller.chatMenu(String(repeating: "ff", count: 16)), "a chat the Mac no longer lists has no menu")
    }

    func testRenameAndDeleteSendTheChatsOwnControl() {
        let rename = RemoteChatRailCommand.rename(chat: Fixtures.team, title: "Renamed")
        XCTAssertEqual(rename.method, "chat.control")
        XCTAssertEqual(rename.chat, Fixtures.team)
        XCTAssertEqual(rename.action, "rename")
        XCTAssertEqual(rename.arguments?["title"], .string("Renamed"))
        let delete = RemoteChatRailCommand.delete(chat: Fixtures.team)
        XCTAssertEqual(delete.action, "delete")
        XCTAssertEqual(delete.chat, Fixtures.team)
        XCTAssertEqual(delete.arguments?.isEmpty, true)
    }
}
