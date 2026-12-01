// swift-tools-version: 5.5
import PackageDescription

// Provider Hub Remote: an AppKit client for Provider Hub chats that run on
// another Mac. Everything is in the library so the tests can import it; the
// executable is one line. The floor is macOS 11 because the Mac this is for
// runs Big Sur, so nothing here may need a newer SDK or the Swift concurrency
// runtime. build.sh assembles the universal app.
let package = Package(
    name: "ProviderHubRemoteMac",
    platforms: [.macOS(.v11)],
    products: [
        .library(name: "ProviderHubRemoteMac", targets: ["ProviderHubRemoteMac"]),
        .executable(name: "ProviderHubRemoteApp", targets: ["ProviderHubRemoteApp"]),
    ],
    dependencies: [
        .package(path: "../Packages/ProviderHubRemoteCore"),
    ],
    targets: [
        .target(name: "ProviderHubRemoteMac",
                dependencies: [.product(name: "ProviderHubRemoteCore", package: "ProviderHubRemoteCore")]),
        .executableTarget(name: "ProviderHubRemoteApp", dependencies: ["ProviderHubRemoteMac"]),
        .testTarget(name: "ProviderHubRemoteMacTests", dependencies: ["ProviderHubRemoteMac"]),
    ],
    swiftLanguageVersions: [.v5]
)
