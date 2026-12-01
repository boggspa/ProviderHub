// swift-tools-version: 5.5
import PackageDescription

// The companion protocol without any views: the E2EE wire, the store, and the
// transcript outline. It stays on Foundation, CryptoKit and Network with a
// macOS 11 floor, so the iOS companion and the Mac remote (which runs on Big
// Sur) both build from it. Views live in Packages/ProviderHubRemote and
// mac-remote.
let package = Package(
    name: "ProviderHubRemoteCore",
    platforms: [
        .iOS(.v13),
        .macOS(.v11),
    ],
    products: [
        .library(name: "ProviderHubRemoteCore", targets: ["ProviderHubRemoteCore"]),
    ],
    targets: [
        .target(name: "ProviderHubRemoteCore"),
    ],
    swiftLanguageVersions: [.v5]
)
