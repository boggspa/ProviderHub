import SwiftUI
import UniformTypeIdentifiers

extension CompanionModel {
    var canPickWorkspace: Bool { configurable && store.panel("options")["workspaceSelection"].flag }

    var composerContext: CompanionContext? {
        guard selectionBound, let chat = selectedChat else { return nil }
        return CompanionContext(chat: chat, configuration: configuration, team: team, models: models, running: runIsOpen)
    }

    /// Look up Git only for the subscribed chat. Refresh when its turn ends,
    /// the host reconnects or the app returns to the foreground.
    var gitRefreshKey: String? {
        guard isConnected, selectionBound, store.panel("options")["version"].int >= 4,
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
    /// Set on a phone, where this line ends with what has changed in place of
    /// a pill above the composer.
    var showChanges: (() -> Void)?

    var body: some View {
        if !workspace.isEmpty || git != nil {
            HStack(spacing: 12) {
                place
                if let git, let showChanges {
                    Spacer(minLength: 0)
                    CompanionGitPill(git: git, plain: true, showChanges: showChanges).layoutPriority(1)
                }
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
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
                    Button(action: chooseWorkspace) { label.modifier(CompanionLineTarget()) }.buttonStyle(.plain).accessibilityHint("Choose a host workspace")
                } else { label }
            }
            if let git { Label(git.branch, systemImage: "arrow.triangle.branch") }
        }.lineLimit(1).truncationMode(.middle)
    }
}

/// A finger's height for a word on a line of small type, without moving the line.
private struct CompanionLineTarget: ViewModifier {
    func body(content: Content) -> some View { content.padding(.vertical, 14).contentShape(Rectangle()).padding(.vertical, -14) }
}

struct CompanionGitPill: View {
    let git: CompanionGitSummary
    /// The counts alone, at the end of a line.
    var plain = false
    let showChanges: () -> Void

    private var hasDiff: Bool { git.files > 0 || git.added > 0 || git.deleted > 0 }
    private var behind: Int { git.behind ?? 0 }

    var body: some View {
        if plain {
            if hasDiff || git.ahead > 0 || behind > 0 {
                Button(action: showChanges) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { files; lines; commitCounts }.fixedSize()
                        HStack(spacing: 8) { lines; commitCounts }.fixedSize()
                    }.font(.caption.weight(.medium)).monospacedDigit().modifier(CompanionLineTarget())
                }
                .buttonStyle(.plain).companionHover().accessibilityLabel(accessibilitySummary).accessibilityHint("Open Changes")
            }
        } else if hasDiff || git.ahead > 0 || behind > 0 {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            Button(action: showChanges) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { diffCounts; commitCounts }.fixedSize(horizontal: true, vertical: false)
                    VStack(spacing: 3) { diffCounts; commitCounts }
                }
                .font(.caption2.weight(.semibold)).monospacedDigit()
                .padding(.bottom, showRatio ? 5 : 0)
                .overlay(alignment: .bottom) {
                    if showRatio { ratioBar }
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(CompanionTheme.surface, in: shape)
                .overlay(shape.strokeBorder(CompanionTheme.composerRim, lineWidth: 0.75))
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).companionHover(cornerRadius: 10)
            .accessibilityLabel(accessibilitySummary)
            .accessibilityHint("Open Changes")
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var diffCounts: some View {
        if hasDiff { HStack(spacing: 7) { files; lines }.lineLimit(1).minimumScaleFactor(0.75) }
    }

    @ViewBuilder private var files: some View {
        if hasDiff { Text(git.files == 1 ? "1 file" : "\(git.files) files").foregroundStyle(CompanionTheme.secondary) }
    }

    @ViewBuilder private var lines: some View {
        if hasDiff {
            HStack(spacing: 7) {
                DigitOdometer(value: git.added, sign: "+", size: 11, weight: .semibold, color: ChatSharedPatchText.added)
                DigitOdometer(value: git.deleted, sign: "−", size: 11, weight: .semibold, color: ChatSharedPatchText.removed)
            }
        }
    }

    @ViewBuilder private var commitCounts: some View {
        if git.ahead > 0 || behind > 0 {
            HStack(spacing: 7) {
                if git.ahead > 0 { Text("↑ \(git.ahead)").foregroundStyle(CompanionTheme.gitAhead) }
                if behind > 0 { Text("↓ \(behind)").foregroundStyle(CompanionTheme.manual) }
            }.lineLimit(1).minimumScaleFactor(0.75)
        }
    }

    private var showRatio: Bool { git.added > 0 || git.deleted > 0 }

    private var ratioBar: some View {
        GeometryReader { geometry in
            let added = Double(git.added)
            Rectangle().fill(ChatSharedPatchText.removed)
                .overlay(alignment: .leading) {
                    Rectangle().fill(ChatSharedPatchText.added)
                        .frame(width: geometry.size.width * (added / (added + Double(git.deleted))))
                }
                .clipShape(Capsule())
        }.frame(height: 2).accessibilityHidden(true)
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        if hasDiff {
            parts.append(git.files == 1 ? "1 file changed" : "\(git.files) files changed")
            parts.append("\(git.added) lines added, \(git.deleted) lines removed")
        }
        if git.ahead > 0 {
            parts.append(git.upstream == nil ? "\(git.ahead) local commits, no upstream" : "\(git.ahead) commits ahead")
        }
        if behind > 0 { parts.append("\(behind) commits behind") }
        return parts.joined(separator: ", ")
    }
}
