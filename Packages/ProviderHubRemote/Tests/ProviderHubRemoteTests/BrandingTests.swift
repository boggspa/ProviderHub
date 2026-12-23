import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// A provider's name, colour and picture, looked up for every row drawn.
@MainActor
final class BrandingTests: XCTestCase {
    func testAPictureIsReadOnceAndAMissingOneIsNotLookedForAgain() throws {
        let file = CompanionBranding.presentation(route: "claude/claude-opus-5").logo["light"].text
        let first = try XCTUnwrap(CompanionBranding.artwork(file)), second = try XCTUnwrap(CompanionBranding.artwork(file))
        XCTAssertEqual(first.image, second.image, "Two readings of one file are two pictures")
        XCTAssertNil(CompanionBranding.artwork("provider-logos/provider-logo-no-such-one.png"))
        XCTAssertNil(CompanionBranding.artwork("../secrets.png"))
    }

    func testABrandFollowsTheMacsCatalogue() {
        func row(_ label: String, _ accent: String) -> RemoteValue {
            .object(["route": .string("claude/x"), "label": .string(label), "presentation": .object(["displayProvider": .string("claude"), "accent": .string(accent)])])
        }
        let bundled = CompanionBranding.presentation(route: "claude/x", label: "X")
        XCTAssertEqual(bundled.label, "X")
        XCTAssertEqual(CompanionBranding.presentation(route: "claude/x", label: "X", models: [row("One", "#111111")]).accentHex, "#111111")
        XCTAssertEqual(CompanionBranding.presentation(route: "claude/x", label: "X", models: [row("Two", "#222222")]).accentHex, "#222222")
        XCTAssertEqual(CompanionBranding.presentation(route: "claude/x", label: "X", models: [row("Two", "#222222")]).label, "Two")
        XCTAssertEqual(CompanionBranding.presentation(route: "claude/x", label: "Y", models: [.object(["route": .string("other")])]).label, "Y")
        XCTAssertEqual(CompanionBranding.presentation(route: "claude/x", label: "X"), bundled)
    }
}
