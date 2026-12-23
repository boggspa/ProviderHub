import SwiftUI

/// The Mac footer's turn clock, shown beside the stop button while a turn
/// runs. A one-second refresh scoped to this label, never the transcript.
///
/// The label ticks over a hidden one that keeps its room. A Text that changes
/// makes everything it is laid out with be measured again, and here that is
/// every form of the composer's bottom row.
struct CompanionTurnTime: View {
    var startedAt: Date
    var body: some View {
        // The room grows when an hour adds its digits, and at a hundred. A view
        // that first appears after them is given an earlier date than the last.
        TimelineView(.explicit([0, 3600, 360_000].map { startedAt.addingTimeInterval($0) })) { room in
            Text(Self.timecode(max(room.date, .now).timeIntervalSince(startedAt))).monospacedDigit().fixedSize().hidden()
                .overlay {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let code = Self.timecode(context.date.timeIntervalSince(startedAt))
                        Text(code).monospacedDigit().fixedSize().accessibilityLabel("Turn time " + code)
                    }
                }
        }.foregroundStyle(CompanionTheme.secondary)
    }
    static func timecode(_ elapsed: TimeInterval) -> String {
        let seconds = Int(min(max(0, elapsed), Double(Int.max / 2)))
        return seconds < 3600 ? String(format: "%02d:%02d", seconds / 60, seconds % 60)
            : String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }
}
