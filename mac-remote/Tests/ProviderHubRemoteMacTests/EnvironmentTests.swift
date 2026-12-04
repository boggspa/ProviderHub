import AppKit
import ProviderHubRemoteCore
import XCTest
@testable import ProviderHubRemoteMac

final class EnvironmentTests: XCTestCase {
    @MainActor func testSearchUsesExactHostPathEvenForDuplicateFolderNames() {
        let rows: [RemoteValue] = [
            .object(["name": .string("App"), "path": .string("/Volumes/NAS/App"), "environment": .string("Studio share")]),
            .object(["name": .string("App"), "path": .string("/work/App")]),
            .object(["name": .string("No Folder"), "path": .string(RemoteWorkspaceChoice.noFolder)])
        ]
        let picker = HostFolderChooser(rows: rows, selected: "/work/App")
        XCTAssertEqual(picker.selectedPath, "/work/App")
        picker.search.stringValue = "studio"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(picker.selectedPath, "/Volumes/NAS/App")
        picker.search.stringValue = "No Folder"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(picker.selectedPath, RemoteWorkspaceChoice.noFolder)
        picker.search.stringValue = "doesn't exist"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertNil(picker.selectedPath)
    }
}
