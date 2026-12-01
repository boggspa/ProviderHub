import SwiftUI

// The composer's roster on the iOS companion: the chip in the composer's
// bottom row and the sheet it opens, bound to CompanionModel. The picker is
// shared with the Mac (ChatSharedRosterPicker.swift): one seat is a solo chat
// on that model, two or more are a Team.

extension CompanionModel {
    /// The roster as the picker starts from it, read from the Mac's Team and
    /// configuration panels. A member's pending edit is what the user last
    /// asked for, so a new commit starts from there; a member on its way out
    /// is already gone.
    var roster: ChatRosterState {
        let seats = members.filter { !$0["pendingChange"]["remove"].flag }.map { member -> ChatRosterSeat in
            let change = member["pendingChange"]
            func field(_ key: String) -> String { change[key] == .null ? member[key].text : change[key].text }
            let choice = field("choice"), name = field("name")
            return ChatRosterSeat(id: member["id"].text, member: member["id"].text, name: name, choice: choice,
                                  effort: field("effort"), speed: field("speed"), responsibility: field("responsibility"),
                                  defaultName: ChatRoster.isDefault(name, label: models.first { $0["id"].text == choice }?["label"].text ?? member["label"].text))
        }
        let on = team["enabled"].flag && !seats.isEmpty
        let choice = configuration["choice"].text
        let solo = ChatRosterSeat(name: models.first { $0["id"].text == choice }?["label"].text ?? "", choice: choice,
                                  effort: configuration["effort"].text, speed: configuration["speed"].text)
        let execution = team["execution"]
        // A Team saved before run settings existed keeps one contribution each.
        var run = ChatRosterRun(mode: execution["mode"].text.isEmpty ? (team == .null ? "task" : "contribution") : execution["mode"].text,
                                minutes: execution["minutes"].optionalInt.map(String.init) ?? "",
                                tokens: execution["tokens"].optionalInt.map(String.init) ?? "")
        if let context = execution["contextTokens"].optionalInt { run.contextTokens = context }
        if let processes = execution["processes"].optionalInt { run.processes = processes }
        return ChatRosterState(seats: on ? seats : [solo], stored: on ? [] : seats, teamOn: on,
                               working: on && (runIsOpen || team["status"].text == "working"), run: run)
    }

    /// One seat without a Team is the chat's own model, effort and speed.
    /// Anything else configures the Team, whose first member's model becomes
    /// the chat's own whether or not it is on (chat_team.configure).
    func commitRoster(_ commit: ChatRosterCommit) {
        switch commit {
        case let .model(choice, effort, speed):
            configure(["choice": .string(choice), "effort": .string(effort), "speed": .string(speed)])
        case let .team(enabled, seats, run):
            configureMembers(seats.map { seat in
                var row: [String: RemoteValue] = ["name": .string(seat.name), "choice": .string(seat.choice), "effort": .string(seat.effort),
                                                  "speed": .string(seat.speed), "responsibility": .string(seat.responsibility)]
                if let id = seat.member { row["id"] = .string(id) }
                return .object(row)
            }, enabled: enabled, execution: .object([
                "mode": .string(run.mode), "contextTokens": .number(Double(run.contextTokens)), "processes": .number(Double(run.processes)),
                "minutes": run.minuteLimit.map { .number(Double($0)) } ?? .null, "tokens": run.tokenLimit.map { .number(Double($0)) } ?? .null]))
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
/// row of marks. A tap opens the roster sheet. A solo chat mid-turn keeps the
/// model it is using, so its chip is a plain label until the turn ends; a
/// working Team's chip still opens, and its edits land at each member's next
/// safe point.
struct CompanionRosterChip: View {
    @ObservedObject var model: CompanionModel
    /// How much of the model the composer's row has room for: a solo chat's
    /// name and effort, or a Team's plates (three when tight).
    enum Detail { case full, name, mark }
    var detail: Detail
    var open: () -> Void

    var body: some View {
        let members = model.team["enabled"].flag ? model.members : []
        let chat = model.selectedChat
        let choice = model.configuration["choice"].text
        let row = model.models.first { $0["id"].text == choice }
        let brand = CompanionBranding.presentation(route: chat?.route ?? String(choice.split(separator: "|").first ?? ""),
                                                   label: chat?.displayModel ?? "Assistant", models: model.models)
        let name = row?["label"].text ?? chat?.displayModel ?? "Model"
        let effort = model.configuration["effort"].text, speed = model.configuration["speed"].text
        let accounts = Set(model.models.filter { $0["provider"] == row?["provider"] }.map { $0["accountLabel"].text })
        let details = [accounts.count > 1 ? row?["accountLabel"].text : nil, effort.isEmpty ? nil : ChatSharedEffort.title(effort)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        let opens = members.isEmpty ? model.configurable : model.isConnected && model.controlSurfaceAvailable && model.selectionBound
        let face = HStack(spacing: 5) {
            if members.isEmpty {
                CompanionProviderMark(presentation: brand, size: 15)
                if detail != .mark { Text(name).font(.footnote.weight(.medium)).lineLimit(1) }
                if detail == .full, !details.isEmpty {
                    Text(details.joined(separator: " · ")).font(.footnote).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
                }
                if !speed.isEmpty { ChatSpeedGlyph(speed: speed).foregroundStyle(brand.accent) }
            } else {
                ChatSharedRosterStack(count: members.count, size: 22, limit: detail == .mark ? 3 : 5, fill: CompanionTheme.composerFill,
                                      rim: CompanionTheme.composerRim, secondary: CompanionTheme.secondary,
                                      working: { members[$0]["status"].text == "working" ? model.brand(of: members[$0]).accent : nil }) { index in
                    CompanionProviderMark(presentation: model.brand(of: members[index]), size: 14)
                }
            }
            if opens { Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(CompanionTheme.secondary) }
        }
        .padding(.horizontal, 6).frame(height: 38).contentShape(Rectangle())
        let value = members.isEmpty ? ([name] + details).joined(separator: ", ")
            : "\(members.count) members: " + members.map { $0["name"].text }.joined(separator: ", ")
        Group {
            if opens { Button(action: open) { face }.buttonStyle(.plain).companionHover() }
            else { face.accessibilityElement(children: .ignore) }
        }
        // Served before the row's spacer, which would otherwise take half of
        // what is left and squeeze the chip's text; the row's variants decide
        // what the chip shows.
        .layoutPriority(1)
        .accessibilityLabel(members.isEmpty ? "Model" : "Team").accessibilityValue(value)
    }
}

/// The roster picker in a sheet. A commit closes it, as the Team editor's
/// Apply did: a solo choice is the chat's configuration and a Team change goes
/// to the Mac's Team host, whose refusal arrives as the composer's notice.
struct CompanionRosterSheet: View {
    @ObservedObject var model: CompanionModel
    @Environment(\.dismiss) private var dismiss
    @State private var owner: String?

    var body: some View {
        let teamOn = model.team["enabled"].flag
        NavigationStack {
            ChatSharedRosterPicker(choices: model.models.map(CompanionPickerChoice.init), roster: model.roster,
                                   disabled: teamOn ? !(model.isConnected && model.controlSurfaceAvailable && model.selectionBound) : !model.configurable,
                                   critical: CompanionTheme.yolo, refresh: { Task { @MainActor in await model.refreshRemoteOptions() } },
                                   commit: commit) { row, connection, size in
                CompanionProviderMark(presentation: connection ? row.connectionPresentation : row.presentation, size: size)
            }
            .navigationTitle(teamOn ? "Team" : "Model").companionInlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        // Opaque, as the inspector's sheet is: model names must not sit over the transcript.
        .presentationBackground(CompanionTheme.surface)
        .presentationDetents([.height(600), .large]).presentationDragIndicator(.visible)
        .onAppear { owner = model.selectedChatID }
    }

    private func commit(_ commit: ChatRosterCommit) {
        // The sheet outlived its chat: nothing it drafted belongs to the one now shown.
        if owner == model.selectedChatID { model.commitRoster(commit) }
        dismiss()
    }
}
