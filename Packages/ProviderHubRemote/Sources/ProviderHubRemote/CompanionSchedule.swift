import SwiftUI

// Scheduled messages on the companion: the composer's clock, the line docked
// above the composer and the meta line under a delivered message. The Mac's
// Chat Host owns the bank and delivers it (docs/chat-host.md, "Scheduled
// messages"); this file only shows it and sends the four actions.

/// Under a message the Host delivered at a set time: when it was scheduled
/// for. Draws nothing for an ordinary message.
struct CompanionScheduledMeta: View {
    var entry: RemoteEntry
    var size: CGFloat
    var body: some View { EmptyView() }
}
