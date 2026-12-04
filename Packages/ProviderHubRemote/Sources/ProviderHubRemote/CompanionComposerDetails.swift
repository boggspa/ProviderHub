import SwiftUI
import UniformTypeIdentifiers

extension CompanionModel {
    var canPickWorkspace: Bool { configurable && store.controls["options"]?["workspaceSelection"].flag == true }

    var composerContext: CompanionContext? {
        guard selectionBound, let chat = selectedChat else { return nil }
        return CompanionContext(chat: chat, configuration: configuration, team: team, models: models, running: runIsOpen)
    }

    /// Look up Git only for the subscribed chat. Refresh when its turn ends,
    /// the host reconnects or the app returns to the foreground.
    var gitRefreshKey: String? {
        guard isConnected, selectionBound, (store.controls["options"]?["version"].int ?? 0) >= 4,
              let chat = selectedChatID else { return nil }
        return chat + (runIsOpen ? "/working" : "/idle")
    }
}

struct CompanionContextButton: View {
    let context: CompanionContext
    let models: [RemoteValue]
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            ring(context.total, tint: .primary, size: 14)
                .frame(width: 32, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(context.title).accessibilityValue(context.total.readout)
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(context.title).font(.headline)
                    Spacer()
                    if context.isTeam { Text(context.total.readout).font(.subheadline).monospacedDigit() }
                    Button { showing = false } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .accessibilityLabel("Close context usage")
                }
                Divider()
                ViewThatFits(in: .vertical) {
                    rows
                    ScrollView { rows }
                }
            }.padding(16).frame(idealWidth: 320, maxWidth: 380, maxHeight: 340)
                .presentationDetents([.medium, .large])
        }
    }

    private var rows: some View {
        VStack(spacing: 12) {
            ForEach(context.seats) { seat in
                let brand = CompanionBranding.presentation(route: seat.route, label: seat.model, models: models)
                HStack(spacing: 8) {
                    CompanionProviderMark(presentation: brand, size: 18)
                    ring(seat.usage, tint: seat.usage.fraction >= 0.95 ? .red : seat.usage.fraction >= 0.8 ? .orange : brand.accent, size: 12)
                    VStack(alignment: .leading) {
                        Text(seat.name).fontWeight(seat.working ? .semibold : .regular)
                        if !seat.model.isEmpty, seat.model != seat.name {
                            Text(seat.model).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    Text(seat.usage.readout).font(.caption).monospacedDigit()
                }.accessibilityElement(children: .combine)
            }
        }
    }

    private func ring(_ usage: CompanionContext.Usage, tint: Color, size: CGFloat) -> some View {
        ZStack {
            Circle().stroke(tint.opacity(0.24), lineWidth: 2)
            Circle().trim(from: 0, to: usage.fraction).stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct CompanionWorkspaceFooter: View {
    var hostName = "Paired Mac"
    var computers: (() -> Void)? = nil
    var chooseWorkspace: (() -> Void)? = nil
    let workspace: String
    let git: CompanionGitSummary?
    let showChanges: () -> Void

    var body: some View {
        if !workspace.isEmpty || git != nil {
            ViewThatFits(in: .horizontal) {
                HStack { place.fixedSize(); Spacer(minLength: 8); changes.fixedSize() }
                VStack(alignment: .leading, spacing: 2) { place; changes }
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
        }
    }

    private var place: some View {
        HStack(spacing: 8) {
            if let computers {
                Button(action: computers) { Label(hostName, systemImage: "desktopcomputer") }
                    .buttonStyle(.plain).accessibilityLabel("Execution computer: " + hostName)
            }
            if !workspace.isEmpty {
                let label = Label(RemoteWorkspaceChoice.name(workspace), systemImage: "folder")
                if let chooseWorkspace {
                    Button(action: chooseWorkspace) { label }.buttonStyle(.plain).accessibilityHint("Choose a host workspace")
                } else { label }
            }
            if let git { Label(git.branch, systemImage: "arrow.triangle.branch") }
        }.lineLimit(1).truncationMode(.middle)
    }

    @ViewBuilder private var changes: some View {
        if let git {
            Button(action: showChanges) {
                HStack(spacing: 4) {
                    Text("\(git.files) \(git.files == 1 ? "file" : "files")")
                    Text("+\(git.added)").foregroundStyle(ChatSharedPatchText.added)
                    Text("−\(git.deleted)").foregroundStyle(ChatSharedPatchText.removed)
                    if git.ahead > 0 { Text("↑\(git.ahead)") }
                    if let behind = git.behind, behind > 0 { Text("↓\(behind)") }
                }.monospacedDigit().padding(.vertical, 5)
            }.buttonStyle(.plain).accessibilityHint("Open Changes")
        }
    }
}
