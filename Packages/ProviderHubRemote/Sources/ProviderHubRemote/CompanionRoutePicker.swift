import SwiftUI
#if os(iOS)
import UIKit
#endif

/// A catalogue row (ProviderHubRemoteCore's ChatPickerRules.swift) in the
/// companion's marks and colours.
extension CompanionPickerChoice: ChatPickerChoice {
    var presentation: CompanionPresentation {
        row["presentation"] == .null ? CompanionBranding.presentation(route: row["route"].text, label: label) : CompanionPresentation(row["presentation"], fallback: label)
    }
    var connectionPresentation: CompanionPresentation {
        row["connectionPresentation"] == .null ? CompanionBranding.presentation(route: connectionID + "/", label: connectionLabel) : CompanionPresentation(row["connectionPresentation"], fallback: connectionLabel)
    }
    var accent: Color { presentation.accent }
    var connectionAccent: Color { connectionPresentation.accent }
}

/// The plain model picker, for a new chat and the Side Chat; the composer's
/// roster chip opens the roster picker (CompanionRoster.swift).
struct CompanionRoutePicker: View {
    @ObservedObject var model: CompanionModel
    var initialChoiceID: String? = nil
    var initialEffort: String? = nil
    var choose: (RemoteValue, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var owner: String?
    var body: some View {
        let activeChoiceID = initialChoiceID ?? model.configuration["choice"].text
        NavigationStack {
            ChatSharedModelPicker(choices: model.models.map(CompanionPickerChoice.init),
                initialChoiceID: activeChoiceID,
                initialEffort: initialEffort ?? model.configuration["effort"].text,
                disabled: !model.isConnected,
                refresh: { Task { @MainActor in await model.refreshRemoteOptions() } },
                choose: { id, effort in
                    guard owner == model.selectedChatID, let row = model.models.first(where: { $0["id"].text == id }) else { dismiss(); return }
                    choose(row, effort); dismiss()
                }) { row, connection, size in
                    CompanionProviderMark(presentation: connection ? row.connectionPresentation : row.presentation, size: size)
                }
                .navigationTitle("Models").companionInlineTitle()
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .modifier(ChatPickerGlassSurface())
        .presentationDetents([.height(540), .large]).presentationDragIndicator(.visible)
        .onAppear { owner = model.selectedChatID }
    }
}
