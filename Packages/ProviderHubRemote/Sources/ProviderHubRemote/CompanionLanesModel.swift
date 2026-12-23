import SwiftUI

// The selected chat's lanes and what they may ask of the Mac. The commands are
// the Team inspector's and the Tasks board's; a refusal comes back as the Team
// panel's notice, above the composer.

/// What the lanes were read from, as cheaply as it can be compared.
struct CompanionLanesKey: Equatable {
    var revision: Int
    var chat: String
    var started: Date?
}

extension CompanionModel {
    /// The selected chat as lanes; empty until the Mac has sent it. They are
    /// read once for each message that changed something, by whichever view
    /// asks first: a keystroke in the composer reads nothing.
    var lanes: CompanionLanes {
        guard let chat = selectedChat, selectionBound else { return CompanionLanes() }
        // The revision moves on with everything else read here, so it alone
        // brings a view back, whether it made the lanes or found them made.
        let key = CompanionLanesKey(revision: store.revision, chat: chat.id, started: turnStartedAt)
        if let lanesRead, lanesRead.key == key { return lanesRead.lanes }
        let lanes = readLanes(chat)
        lanesRead = (key, lanes)
        return lanes
    }

    private func readLanes(_ chat: RemoteChat) -> CompanionLanes {
        let entries = store.visibleEntries
        let mine = store.approval.flatMap { $0.chat == nil || $0.chat == chat.id ? $0 : nil }
        let chosen = String(configuration["choice"].text.prefix { $0 != "|" })
        return CompanionLanes(.init(entries: entries, controls: store.controls, approval: mine, busy: runIsOpen, status: store.selectedStatus,
                                    turnStarted: turnStartedAt?.timeIntervalSince1970,
                                    live: CompanionTranscriptState.liveEntryIDs(entries: entries, runIsOpen: runIsOpen, activities: liveActivities),
                                    solo: (chat.displayModel, chosen.isEmpty ? chat.route ?? "" : chosen)))
    }

    /// What waits on the user beside this chat's composer, less what they have
    /// put away. An approval of another chat is not here: the Mac takes the
    /// answers of the chat a device has open, and the list says which waits.
    func needs(_ lanes: CompanionLanes, cleared: Set<String>) -> [CompanionNeed] {
        lanes.needs.filter { need in
            // Without a way to try again, a solo chat's failure only ends its transcript.
            if case .failure(let lane) = need.kind, lane.memberID == nil, startMember == nil { return false }
            return !cleared.contains(need.id)
        }
    }

    /// The files of the last run, once the Mac has counted them.
    var lastChanges: RemoteValue {
        guard !runIsOpen, let turn = store.visibleEntries.last(where: { $0.role == "user" })?.id,
              let summary = store.turnSummaries.last, summary["turnID"].text == turn else { return .null }
        return summary
    }

    private var controlsMembers: Bool { isConnected && controlSurfaceAvailable && selectionBound && team["enabled"].flag && !store.selectedInterrupting }

    /// Ends one member's part of the run; the others go on.
    var stopMember: ((CompanionLane) -> Void)? {
        guard controlsMembers, runIsOpen else { return nil }
        return { [weak self] lane in self?.control("team_member_stop", ["member": .string(lane.id)]) }
    }
    /// Starts a member that is at rest: beside the others while they run,
    /// else where it left off, or on a new contribution once it had finished.
    /// The Mac takes none while a member waits for the user's words. A solo
    /// chat's failed message is sent again, from extension 11.
    var startMember: ((CompanionLane) -> Void)? {
        if !team["enabled"].flag, isConnected, selectionBound, !runIsOpen, store.panel("extensionVersion").int >= 11 {
            return { [weak self] _ in self?.control("retry") }
        }
        guard controlsMembers, !members.contains(where: { $0["status"].text == "needs_input" }) else { return nil }
        return { [weak self] lane in
            guard let self else { return }
            let resumes = !self.runIsOpen && (lane.state == .failed || lane.state == .stopped)
            self.control(resumes ? "team_resume" : "team_member_start", ["member": .string(lane.id)])
        }
    }
    /// Hands a task on the Team's board to another member.
    var giveTask: ((String, CompanionLane) -> Void)? {
        guard controlsMembers, let board = store.teamTasks else { return nil }
        return { [weak self] id, lane in
            guard let task = board.tasks.first(where: { $0.id == id }) else { return }
            self?.sendSelected { RemoteTasksCommand.changeTeamTask(chat: $0, task: task, owner: lane.id) }
        }
    }

    /// Puts a member's tag at the head of the draft, once.
    func address(_ lane: CompanionLane) {
        guard let member = mentionTargets.first(where: { $0.id == lane.memberID }) else { return }
        let tags = CompanionMentions.resolve(draft, members: mentionTargets)
        guard !tags.contains(where: { $0.target.id == member.id }) else { return }
        draft = "@" + member.name + " " + draft
    }
}
