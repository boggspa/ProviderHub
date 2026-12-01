import SwiftUI

/// The Mac footer's turn clock, shown beside the stop button while a turn
/// runs. A one-second refresh scoped to this label, never the transcript.
struct CompanionTurnTime: View {
    var startedAt: Date
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let code = Self.timecode(context.date.timeIntervalSince(startedAt))
            Text(code).monospacedDigit().fixedSize().accessibilityLabel("Turn time " + code)
        }.foregroundStyle(CompanionTheme.secondary)
    }
    static func timecode(_ elapsed: TimeInterval) -> String {
        let seconds = Int(min(max(0, elapsed), Double(Int.max / 2)))
        return seconds < 3600 ? String(format: "%02d:%02d", seconds / 60, seconds % 60)
            : String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }
}
