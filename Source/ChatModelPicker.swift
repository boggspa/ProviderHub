import SwiftUI

extension ChatRoute: ChatPickerChoice {
    var speedOptions: [ChatPickerSpeed] { (speeds ?? []).map { ChatPickerSpeed(id: $0.id, label: $0.label, detail: $0.detail) } }

    /// A row's mark in a picker; the provider rail shows its connection's.
    @ViewBuilder func pickerMark(connection: Bool, size: CGFloat) -> some View {
        if let presentation = connection ? connectionPresentation ?? presentation : presentation {
            ProviderMark(presentation: presentation, size: size)
        } else { Image(systemName: "sparkle").font(.system(size: size - 2)).foregroundStyle(.secondary) }
    }
}

/// The Side Chat's model picker: the shared provider-rail picker over the
/// chat's catalogue. The chat's own model and its Team are chosen in the
/// composer's roster picker (ChatRoster.swift).
struct ChatModelPicker: View {
    /// One height for every Mac picker: tall enough for about eight model
    /// rows and a full Reasoning + Speed column. The roster picker adds its
    /// seat strip above it.
    static let height: CGFloat = 500
    @ObservedObject var model: ChatModel
    var dismiss: () -> Void
    var initialChoiceID: String?
    var initialEffort: String
    var onSelect: (String, String) -> Void
    @State private var ownerID: String?
    var body: some View {
        ChatSharedModelPicker(choices: model.models, initialChoiceID: initialChoiceID, initialEffort: initialEffort,
                              refresh: model.refresh, choose: commit) { row, connection, size in
            row.pickerMark(connection: connection, size: size)
        }
        .frame(width: 520, height: Self.height)
        .onAppear { ownerID = model.selectedID; model.refresh() }
        .onExitCommand(perform: dismiss)
    }
    private func commit(_ id: String, _ effort: String) {
        if ownerID == model.selectedID, model.models.contains(where: { $0.id == id }) { onSelect(id, effort) }
        dismiss()
    }
}
