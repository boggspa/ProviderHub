import SwiftUI

// The composer's roster on the iOS companion: the chip in the composer's
// bottom row and the sheet it opens, bound to CompanionModel. The picker is
// shared with the Mac (ChatSharedRosterPicker.swift): one seat is a solo chat
// on that model, two or more are a Team.

extension CompanionModel {
    /// The roster as the picker starts from it (CompanionRoster in
    /// ProviderHubRemoteCore, which Provider Hub Remote reads too).
    var roster: ChatRosterState {
        CompanionRoster.state(team: team, configuration: configuration, models: models, runIsOpen: runIsOpen, panel: panelHost)
    }

    /// The Mac's Host runs Panels and takes ranks (remote options version 6).
    var panelHost: Bool { store.panel("options")["version"].int >= CompanionRoster.panelVersion }

    /// One seat without a Team is the chat's own model, effort and speed.
    /// Anything else configures the Team, whose first member's model becomes
    /// the chat's own whether or not it is on (chat_team.configure).
    func commitRoster(_ commit: ChatRosterCommit) {
        switch commit {
        case let .model(choice, effort, speed):
            configure(["choice": .string(choice), "effort": .string(effort), "speed": .string(speed)])
        case let .team(enabled, seats, run):
            configureMembers(CompanionRoster.members(seats, panel: panelHost), enabled: enabled,
                             execution: CompanionRoster.execution(run, panel: panelHost))
        }
    }

    /// A member's mark and accent: its own route, or its chosen model's.
    func brand(of member: RemoteValue) -> CompanionPresentation {
        let route = member["route"].text.isEmpty ? String(member["choice"].text.split(separator: "|").first ?? "") : member["route"].text
        return CompanionBranding.presentation(route: route, label: member["label"].text, models: models)
    }
}

/// The roster chip. A solo chat shows its model's mark, then as much of its
/// name and effort (and the account, where its provider has several) as the
/// row has room for, then speed and a chevron; a Team shows its seats as one
/// row of marks. A tap opens the roster sheet. Working Teams and working solo
/// chats both stay adjustable mid-turn.
struct CompanionRosterChip: View {
    var model: CompanionModel
    /// How much of a solo model's name and effort the composer's row can show.
    enum Detail { case full, name, mark }
    var detail: Detail
    var open: () -> Void

    private func composerBrand(route: String, label: String) -> CompanionPresentation {
        var brand = CompanionBranding.presentation(route: route, label: label, models: model.models)
        brand.logo = brand.logo.composerLogo(route: route)
        return brand
    }

    private func mark(_ brand: CompanionPresentation) -> some View {
        CompanionProviderMark(presentation: brand, size: 20)
            .scaleEffect(ChatRosterMark.composerArtworkScale(logo: brand.logo["light"].text))
    }

    var body: some View {
        let context = model.composerContext
        let seats = context?.isTeam == true ? context?.seats ?? [] : []
        let chat = model.selectedChat
        let pending = model.selectionBound ? model.configuration["pendingChange"] : .null
        let hasPending = !pending["choice"].text.isEmpty
        let choice = model.selectionBound ? (hasPending ? pending["choice"].text : model.configuration["choice"].text) : ""
        let row = model.models.first { $0["id"].text == choice }
        let solo = context?.seats.first
        let route = hasPending ? pending["route"].text : (solo?.route ?? chat?.route ?? "")
        let brand = composerBrand(route: route, label: chat?.displayModel ?? "Assistant")
        let name = row?["label"].text ?? (hasPending ? pending["label"].text : chat?.displayModel ?? "Model")
        let effort = hasPending ? pending["effort"].text : model.configuration["effort"].text
        let speed = hasPending ? pending["speed"].text : model.configuration["speed"].text
        let accounts = Set(model.models.filter { $0["provider"] == row?["provider"] }.map { $0["accountLabel"].text })
        let details = [accounts.count > 1 ? row?["accountLabel"].text : nil,
                       effort.isEmpty ? nil : ChatSharedEffort.title(effort),
                       hasPending ? "Switching…" : nil]
            .compactMap { $0 }.filter { !$0.isEmpty }
        let opens = seats.isEmpty ? model.canEditSettings : model.isConnected && model.controlSurfaceAvailable && model.selectionBound
        let face = HStack(spacing: 5) {
            if seats.isEmpty {
                if let solo, solo.status != .idle {
                    ChatRosterStatusIcon(status: solo.status, accent: brand.accent, size: 20) {
                        mark(brand)
                    }
                } else { mark(brand) }
                if detail != .mark { Text(name).font(.footnote.weight(.medium)).lineLimit(1) }
                if detail == .full, !details.isEmpty {
                    Text(details.joined(separator: " · ")).font(.footnote).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
                }
                if !speed.isEmpty { ChatSpeedGlyph(speed: speed).foregroundStyle(brand.accent) }
            } else {
                ChatComposerRosterMarks(count: seats.count, limit: ChatRosterMark.phoneLimit, size: 20) { index in
                    let seat = seats[index]
                    let brand = composerBrand(route: seat.route, label: seat.model)
                    // A box of the icon's own size, with the icon over it: the rows
                    // that are tried for width place boxes and never look inside.
                    Color.clear.frame(width: 20, height: 25).overlay {
                        ChatRosterStatusIcon(status: seat.status, accent: brand.accent, size: 20) {
                            mark(brand)
                        }
                    }
                }
            }
            if opens { Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(CompanionTheme.secondary) }
        }
        .padding(.horizontal, 6).frame(height: 38).contentShape(Rectangle())
        let value = seats.isEmpty ? ([name] + details).joined(separator: ", ")
            : "\(seats.count) members: " + seats.map { $0.status == .idle ? $0.name : $0.name + ", " + $0.status.rawValue }.joined(separator: "; ")
        Group {
            if opens { Button(action: open) { face }.buttonStyle(.plain).companionHover() }
            else { face.accessibilityElement(children: .ignore) }
        }
        // Served before the row's spacer, which would otherwise take half of
        // what is left and squeeze the chip's text; the row's variants decide
        // what the chip shows.
        .layoutPriority(1)
        .accessibilityLabel(seats.isEmpty ? "Model" : "Team").accessibilityValue(value)
    }
}

/// The roster picker in a sheet. A commit closes it, as the Team editor's
/// Apply did: a solo choice is the chat's configuration and a Team change goes
/// to the Mac's Team host, whose refusal arrives as the composer's notice.
struct CompanionRosterSheet: View {
    var model: CompanionModel
    @Environment(\.dismiss) private var dismiss
    @State private var owner: String?

    var body: some View {
        let teamOn = model.team["enabled"].flag
        NavigationStack {
            ChatSharedRosterPicker(choices: model.models.map(CompanionPickerChoice.init), roster: model.roster,
                                   disabled: teamOn ? !(model.isConnected && model.controlSurfaceAvailable && model.selectionBound) : !model.canEditSettings,
                                   critical: CompanionTheme.yolo, refresh: { Task { @MainActor in await model.refreshRemoteOptions() } },
                                   applySolo: applySolo, commit: commit) { row, connection, size in
                CompanionProviderMark(presentation: connection ? row.connectionPresentation : row.presentation, size: size)
            }
            .navigationTitle(teamOn ? "Team" : "Model").companionInlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(teamOn ? "Cancel" : "Done") { dismiss() } } }
        }
        .modifier(ChatPickerGlassSurface())
        .presentationDetents([.height(620), .large]).presentationDragIndicator(.visible)
        .onAppear { owner = model.selectedChatID }
    }

    private func applySolo(_ choice: String, _ effort: String, _ speed: String) {
        guard owner == model.selectedChatID else { dismiss(); return }
        CompanionHaptic.selection.play()
        model.commitRoster(.model(choice: choice, effort: effort, speed: speed))
    }

    private func commit(_ commit: ChatRosterCommit) {
        // The sheet outlived its chat: nothing it drafted belongs to the one now shown.
        if owner == model.selectedChatID {
            CompanionHaptic.success.play()
            model.commitRoster(commit)
        }
        dismiss()
    }
}
