import SwiftUI

/// The running turn's clock, beside the composer's stop button. A one-second
/// refresh scoped to this label, never the transcript/model loop. Short
/// turns finish without adding a clock to the toolbar.
struct ChatTurnTime: View {
    @ObservedObject var model: ChatModel
    var body: some View {
        if model.turnStartedAt != nil {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if model.turnElapsed >= 10 {
                    Text(model.turnTimecode).font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(HubTheme.Semantic.secondaryInk).fixedSize()
                        .accessibilityLabel("Turn time " + model.turnTimecode)
                }
            }
            .help("Turn time")
        }
    }
}
