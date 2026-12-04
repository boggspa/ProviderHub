import ProviderHubRemote
import SwiftUI

/// Thin private-network companion; execution and provider credentials stay on Mac.
@main
struct ProviderHubCompanionApp: App {
    var body: some Scene {
        WindowGroup {
            CompanionClientView()
        }
    }
}
