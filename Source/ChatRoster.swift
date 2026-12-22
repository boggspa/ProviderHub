import SwiftUI

// The composer's roster on the Mac: the chip in the composer's right-hand
// cluster and the roster picker it opens, bound to ChatModel. The picker is
// shared with the iOS companion (ChatSharedRosterPicker.swift): one seat is a
// solo chat on that model, two or more are a Team.

private typealias Semantic = HubTheme.Semantic

extension ChatModel {
    /// The roster as the picker starts from it. A member's pending edit is
    /// what the user last asked for, so a new commit starts from there; a
    /// member on its way out is already gone.
    var roster: ChatRosterState {
        let members = (team?.members ?? []).filter { $0.pendingChange?.remove != true }.map { member in
            let change = member.pendingChange
            let choice = change?.choice ?? member.choice, name = change?.name ?? member.name
            return ChatRosterSeat(id: member.id, member: member.id, name: name, choice: choice, effort: change?.effort ?? member.effort,
                                  speed: change?.speed ?? member.speed ?? "", responsibility: change?.responsibility ?? member.responsibility,
                                  defaultName: ChatRoster.isDefault(name, label: models.first { $0.id == choice }?.label ?? member.label),
                                  rank: member.panelRank.rawValue)
        }
        let on = team?.enabled == true && !members.isEmpty
        let pending = selected?.pendingChange
        let pendingRoute = pending.flatMap { change in models.first { $0.id == change.choice } }
        let soloChoice = pending?.choice ?? selectedRoute?.id ?? ""
        let soloLabel = pendingRoute?.label ?? pending?.label ?? selectedRoute?.label ?? ""
        let solo = ChatRosterSeat(name: soloLabel, choice: soloChoice,
                                  effort: pending?.effort ?? selected?.effort ?? "",
                                  speed: pending?.speed ?? selected?.speed ?? "")
        // A Team saved before run settings existed keeps one contribution each.
        let execution = team.map { $0.execution ?? ChatTeamExecution(mode: "contribution") } ?? ChatTeamExecution()
        // A chat on the Tasks board stays a Team at one seat, so its task
        // board survives; every other chat keeps one seat as a solo chat.
        var state = ChatRosterState(seats: on ? members : [solo], stored: on ? [] : members, teamOn: on,
                                    working: busy || (on && team?.status == "working"), run: ChatRosterRun(execution),
                                    board: isOnBoard(stateChatID))
        // This Mac's own Host always runs a Panel (docs/chat-panel.md), and
        // takes the choice to resume members when a usage limit resets.
        state.panelAvailable = true
        state.resumeAvailable = true
        return state
    }

    /// One seat without a Team is the model selection the chat always had.
    /// Anything else configures the Team, whose first member's model becomes
    /// the chat's own whether or not it is on (chat_team.configure).
    func commitRoster(_ commit: ChatRosterCommit) {
        switch commit {
        case let .model(choice, effort, speed):
            guard let route = models.first(where: { $0.id == choice }) else { return }
            let pending = selected?.pendingChange
            // The same model and account keep their context; only the effort and speed change.
            if pending == nil && route.id == selectedRoute?.id && route.scope == selected?.scope { setEffort(effort, speed: speed) }
            else { setSelection(route.id, effort: effort, speed: speed) }
        case let .team(enabled, seats, run):
            configureTeam(enabled: enabled, members: seats.map { seat in
                var member: [String: Any] = ["name": seat.name, "choice": seat.choice, "effort": seat.effort,
                                             "speed": seat.speed, "responsibility": seat.responsibility, "rank": seat.rank]
                if let id = seat.member { member["id"] = id }
                return member
            }, execution: ChatTeamExecution(mode: run.mode, contextTokens: run.contextTokens, processes: run.processes,
                                            minutes: run.minuteLimit, tokens: run.tokenLimit, structure: run.structure,
                                            resumeAtReset: run.resumeAtReset))
        }
    }

    func hasSeveralAccounts(_ provider: String) -> Bool {
        Set(models.filter { $0.provider == provider }.map(\.account)).count > 1
    }
}

extension ChatRosterRun {
    init(_ execution: ChatTeamExecution) {
        self.init(mode: execution.mode, minutes: execution.minutes.map(String.init) ?? "", tokens: execution.tokens.map(String.init) ?? "",
                  contextTokens: execution.contextTokens, processes: execution.processes, structure: execution.structure ?? "team",
                  resumeAtReset: execution.resumeAtReset ?? true)
    }
}

/// The roster chip. A solo chat shows its model: mark, name and effort (and
/// the account where its provider has several) while the labelled toolbar
/// fits, then speed and a chevron. A Team shows a compact roster selector.
/// A click opens the roster picker. Both working Teams and working solo chats
/// stay adjustable mid-turn: solo changes take effect immediately or after the
/// current action, and Team edits land at each member's next safe point.
struct ChatRosterChip: View {
    @ObservedObject var model: ChatModel
    var labels: Bool
    @State private var showing = false
    private let markSize: CGFloat = 20

    var body: some View {
        let members = model.team?.enabled == true ? model.team?.members ?? [] : []
        let route = model.selectedRoute
        let pending = members.isEmpty ? model.selected?.pendingChange : nil
        let displayRoute = pending.flatMap { change in model.models.first { $0.id == change.choice } } ?? route
        let name = displayRoute?.label ?? pending?.label ?? "Choose model"
        let effort = pending?.effort ?? model.selected?.effort ?? ""
        let speed = pending?.speed ?? model.selected?.speed ?? ""
        // The account only where the provider has several; then the effort.
        let details = [displayRoute.flatMap { model.hasSeveralAccounts($0.provider) && !$0.accountLabel.isEmpty ? $0.accountLabel : nil },
                       effort.isEmpty ? nil : ChatSharedEffort.title(effort),
                       pending != nil ? "Switching…" : nil].compactMap { $0 }
        let identity = displayRoute.map { route in
            [labels ? "" : route.label, route.presentation?.displayProvider ?? route.provider, route.accountLabel]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        } ?? "Choose a model"
        let locked = members.isEmpty && (model.interrupting || model.branchBusy)
        let names = members.map(\.name).joined(separator: ", ")
        let activeIDs = Set(model.team?.activeMemberIDs ?? [])
        let teamValue = "\(members.count) members: " + members.map { member in
            let status = ChatRosterMark(status: member.status, active: activeIDs.contains(member.id) || member.id == model.team?.activeMemberID)
            return status == .idle ? member.name : member.name + ", " + status.rawValue
        }.joined(separator: "; ")
        let modelValue = ([name] + details).joined(separator: ", ")
        let face = chatToolbarPill {
            if members.isEmpty {
                let status = ChatRosterMark(status: model.status, active: model.busy)
                if status != .waiting { mark(displayRoute?.presentation) }
                else {
                    ChatRosterStatusIcon(status: status, accent: displayRoute?.accent ?? Semantic.secondaryInk, size: markSize) {
                        mark(displayRoute?.presentation)
                    }
                }
                if labels {
                    Text(name).font(HubTheme.Typography.rowTitle).foregroundStyle(Semantic.ink)
                    if !details.isEmpty {
                        Text(details.joined(separator: " · ")).font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
                    }
                }
                if !speed.isEmpty {
                    ChatSpeedGlyph(speed: speed).foregroundStyle(displayRoute?.accent ?? Semantic.secondaryInk)
                        .accessibilityLabel(speed == "ultrafast" ? "Ultrafast" : "Fast")
                }
            } else {
                ChatComposerRosterMarks(count: members.count, limit: ChatRosterMark.macLimit, size: markSize) { index in
                    let member = members[index]
                    let route = model.models.first { $0.id == member.choice }
                    ChatRosterStatusIcon(status: member.status == "needs_input" ? .waiting : .idle,
                                         accent: route?.accent ?? model.accent(for: member.route), size: markSize) {
                        mark(route?.presentation)
                    }
                }
            }
            if !locked {
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
            }
        }
        if locked {
            face.accessibilityElement(children: .ignore)
                .accessibilityLabel("Model: " + modelValue)
                .help(identity + ". Available once the current action settles.")
        } else {
            let soloHelp = pending.map { "Switching to \($0.label) after the current action." }
                ?? (model.busy ? identity + ". Changes apply immediately or after the current action." : identity)
            Button { showing = true; model.refresh() } label: { face }
                .buttonStyle(.plain).modifier(ChatHoverFill())
                .layoutPriority(members.isEmpty ? 0 : 1)
                .popover(isPresented: $showing, arrowEdge: .top) { ChatRosterPicker(model: model) { showing = false } }
                .onChange(of: model.selectedID) { _, _ in showing = false }
                .accessibilityLabel(members.isEmpty ? "Model" : "Team")
                .accessibilityValue(members.isEmpty ? modelValue : teamValue)
                .help(members.isEmpty ? soloHelp : "Team: " + names)
        }
    }

    @ViewBuilder private func mark(_ presentation: ProviderPresentation?) -> some View {
        if let presentation {
            ProviderMark(presentation: presentation, size: markSize,
                         accentSilhouette: ChatRosterMark.accentSilhouette(presentation.runtimeProvider))
                .scaleEffect(ChatRosterMark.composerArtworkScale(logo: presentation.logo?.light))
        } else {
            ChatProviderIcon(size: markSize)
        }
    }
}

/// The roster picker in the chip's popover. A Team change stays open until
/// the Host answers, so a refusal shows in its footer; anything else closes it.
struct ChatRosterPicker: View {
    @ObservedObject var model: ChatModel
    var dismiss: () -> Void
    @State private var ownerID: String?
    /// The Team change on its way.
    @State private var sent: String?

    var body: some View {
        ChatSharedRosterPicker(choices: model.models, roster: model.roster, disabled: !model.canEditRoster,
                               pending: model.teamRequest != nil, notice: model.teamNotice, critical: Semantic.contextCritical,
                               refresh: model.refresh, applySolo: applySolo, commit: commit) { row, connection, size in
            row.pickerMark(connection: connection, size: size)
        }
        .frame(width: 408, height: 568)
        .modifier(ChatPickerGlassSurface())
        .onAppear { ownerID = model.selectedID }
        .onExitCommand(perform: dismiss)
        .onChange(of: model.teamRequest) { _, request in
            guard let sent, request != sent else { return }
            self.sent = nil
            if model.teamNotice.isEmpty { dismiss() }
        }
    }

    private func applySolo(_ choice: String, _ effort: String, _ speed: String) {
        guard ownerID == model.selectedID else { dismiss(); return }
        model.commitRoster(.model(choice: choice, effort: effort, speed: speed))
    }

    private func commit(_ commit: ChatRosterCommit) {
        // The popover outlived its chat: nothing it drafted belongs to the one now shown.
        guard ownerID == model.selectedID else { dismiss(); return }
        model.commitRoster(commit)
        if case .model = commit { dismiss() } else { sent = model.teamRequest }
    }
}

extension ChatTeamMember {
    /// The member's Panel rank; a member saved before ranks is a Member.
    var panelRank: ChatPanelRank { ChatPanelRank(rank ?? "") }
}
