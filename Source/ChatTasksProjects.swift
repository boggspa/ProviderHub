import SwiftUI

// The Tasks board by project. Everything the board holds (Teams, chats with
// tasks, and tasks not yet given to anyone) belongs to exactly one project,
// and the projects are Code's: the same folders and named projects, with the
// same names, in the same order. This file has the grouping, the sidebar that
// lists the projects, and the strip of what needs the user; the sections
// themselves are in ChatTasksBoard.swift with the cards they draw.
//
// The grouping is the viewer's own, worked out from the Host's `tasks_board`
// and Code's chat list. Nothing here is saved or sent.

// MARK: - Projects

/// Code's projects as the board needs them, and which one each chat is in.
struct ChatTasksPlaces {
    struct Place: Identifiable, Equatable {
        /// The folder's real path, a named project's id, or `noFolder`.
        var id: String
        var name: String
        /// The primary first.
        var folders: [String]
        /// A project the user named, which may span several folders.
        var named = false

        /// The folders a new Team here starts with. A plain folder's attached
        /// folders reach every chat in it, so only the primary is named.
        var teamFolders: [String] { named ? Array(folders.prefix(8)) : Array(folders.prefix(1)) }
    }

    /// Chats without a folder, and tasks that name none.
    static let noFolder = "providerhub:no-folder"

    static let nowhere = Place(id: noFolder, name: "No Folder", folders: [])

    /// In the order of Code's sidebar.
    var order: [Place] = []
    /// Chat id to place id, for the chats Code lists.
    var chats: [String: String] = [:]
    /// A path as Code compares it (ChatWorkspaceGroup.identity).
    var resolve: (String) -> String = { $0 }

    /// The place a chat is in: the one the Host names, which also knows a
    /// worktree taken off the board. From a Host that names none, its named
    /// project, the repository its worktree was made from, then its folder.
    fileprivate func place(chat: String, host: String?, folder: String?, repository: String? = nil) -> String {
        if let host, !host.isEmpty { return resolve(host) }
        let listed = chats[chat]
        if let listed, order.contains(where: { $0.id == listed && $0.named }) { return listed }
        if let repository, !repository.isEmpty { return resolve(repository) }
        if let listed { return listed }
        guard let folder, !folder.isEmpty else { return Self.noFolder }
        return resolve(folder)
    }

    /// The place a task is in: the named project it was put in, while there
    /// is one, or its folder's. A folder Code lists only as a named project's
    /// primary means that project.
    func place(folder: String?, project: String? = nil, host: String? = nil) -> String {
        if let host, !host.isEmpty { return resolve(host) }
        if let project, order.contains(where: { $0.id == project && $0.named }) { return project }
        guard let folder, !folder.isEmpty else { return Self.noFolder }
        let path = resolve(folder)
        if order.contains(where: { $0.id == path }) { return path }
        return order.first { $0.named && $0.folders.first.map(resolve) == path }?.id ?? path
    }

    /// Code's places, then these it does not list, with No Folder last.
    func inOrder(_ unlisted: [String]) -> [Place] {
        let extra = unlisted.filter { $0 != Self.noFolder } + unlisted.filter { $0 == Self.noFolder }
        return order + extra.map(Self.unlisted)
    }

    fileprivate static func unlisted(_ id: String) -> Place {
        guard id != noFolder else { return nowhere }
        return Place(id: id, name: id == NSHomeDirectory() ? "Home" : ChatTasksTeam.folderName(id), folders: [id])
    }
}

/// A card on the board: a Team the user put there, or a chat with tasks.
enum ChatTasksCard: Identifiable {
    case team(ChatTasksTeam, tasks: [ChatTaskItem])
    /// With what Code knows of the chat now: the board's own rows do not say
    /// that a chat waits for an approval or an answer.
    case thread(ChatTaskThread, ChatStanding)

    /// What a card is doing, in the order cards are drawn.
    enum Phase: Int { case needsYou, failed, heldUp, working, queued, idle, done }

    var id: String {
        switch self {
        case .team(let team, _): return "team/" + team.id
        case .thread(let thread, _): return "chat/" + thread.id
        }
    }
    var chat: String {
        switch self {
        case .team(let team, _): return team.id
        case .thread(let thread, _): return thread.id
        }
    }
    var title: String {
        switch self {
        case .team(let team, _): return team.name
        case .thread(let thread, _): return thread.title
        }
    }

    var phase: Phase {
        switch self {
        case .team(let team, let tasks):
            switch team.state {
            case .needsApproval: return .needsYou
            case .failed: return .failed
            case .working: return .working
            case .waiting: return .queued
            case .idle: return !tasks.isEmpty && tasks.allSatisfy { $0.status == "completed" } ? .done : .idle
            }
        case .thread(let thread, let standing):
            switch standing {
            case .asks: return .needsYou
            case .failed: return .failed
            case .working: return .working
            case .idle: break
            }
            switch thread.state {
            case .running: return .working
            case .attention: return .heldUp
            case .idle: return .idle
            case .done: return .done
            }
        }
    }

    /// Waits on the user before it can go on.
    var callsForUser: Bool { [.needsYou, .failed, .heldUp].contains(phase) }

    /// Folded into one line. A Team that is only idle keeps its card: the
    /// user put it on the board to give it tasks.
    var quiet: Bool {
        switch (self, phase) {
        case (_, .done), (.thread, .idle): return true
        default: return false
        }
    }

    /// Why it calls for the user, in a few words.
    var reason: String {
        switch self {
        case .team(let team, _):
            switch team.state {
            case .needsApproval: return team.approval == nil ? "Has a question" : "Needs your approval"
            case .failed:
                let seat = team.seats.first { $0.status == "error" && !$0.failure.isEmpty }?.failure
                return seat ?? (team.failure.isEmpty ? "Failed" : team.failure)
            default: return ""
            }
        case .thread(let thread, let standing):
            switch standing {
            case .asks(let note), .failed(let note): return note
            case .working, .idle: break
            }
            guard phase == .heldUp, let lane = thread.lanes.first(where: { $0.done < $0.total && ["blocked", "paused"].contains($0.status) })
            else { return "" }
            return (lane.status == "blocked" ? "Blocked: " : "Paused: ") + lane.title
        }
    }
}

/// One project's share of the board.
struct ChatTasksProject: Identifiable {
    var place: ChatTasksPlaces.Place
    /// Drawn as cards: what needs the user first, then what works, then the
    /// queued, then Teams ready for a task.
    var live: [ChatTasksCard] = []
    /// Tasks about this project that no Team has yet.
    var inbox: [ChatTaskItem] = []
    /// Chats idle and work finished, the latest first; folded by default.
    var quiet: [ChatTasksCard] = []

    var id: String { place.id }
    var cards: [ChatTasksCard] { live + quiet }
    var calls: [ChatTasksCard] { live.filter(\.callsForUser) }
    /// Everything it holds, for the sidebar's count.
    var count: Int { live.count + inbox.count + quiet.count }

    /// "2 need you · 1 working · 3 to do", then what is folded away.
    var summary: String {
        let working = live.filter { $0.phase == .working }.count
        let queued = live.filter { $0.phase == .queued }.count
        let ready = live.filter { $0.phase == .idle }.count
        var parts: [String] = []
        if !calls.isEmpty { parts.append(calls.count == 1 ? "1 needs you" : "\(calls.count) need you") }
        if working > 0 { parts.append("\(working) working") }
        if queued > 0 { parts.append("\(queued) queued") }
        if ready > 0 { parts.append("\(ready) ready") }
        if !inbox.isEmpty { parts.append("\(inbox.count) to do") }
        return parts.isEmpty ? quietSummary : parts.joined(separator: " · ")
    }

    /// "17 idle · 13 finished"
    var quietSummary: String {
        let done = quiet.filter { $0.phase == .done }.count
        return [(quiet.count - done, "idle"), (done, "finished")].filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }

    /// The board by project: those Code lists, in its order, then any it does
    /// not, and what has no folder last. A project with nothing is left out.
    static func group(_ snapshot: ChatTasksSnapshot, places: ChatTasksPlaces,
                      standing: (String) -> ChatStanding = { _ in .idle }) -> [ChatTasksProject] {
        var found: [String: ChatTasksProject] = [:], unlisted: [String] = []
        let known = Dictionary(places.order.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func add(_ id: String, _ change: (inout ChatTasksProject) -> Void) {
            if found[id] == nil {
                found[id] = ChatTasksProject(place: known[id] ?? ChatTasksPlaces.unlisted(id))
                if known[id] == nil { unlisted.append(id) }
            }
            change(&found[id]!)
        }
        func place(_ card: ChatTasksCard, in id: String) {
            add(id) { if card.quiet { $0.quiet.append(card) } else { $0.live.append(card) } }
        }
        let given = Dictionary(grouping: snapshot.tasks, by: { $0.team ?? "" })
        for team in snapshot.teams {
            place(.team(team, tasks: given[team.id] ?? []),
                  in: places.place(chat: team.id, host: team.place, folder: team.workspaces.first, repository: team.taskWorktree?.repository))
        }
        // A chat the board already has as a Team draws once, as its Team.
        let teams = Set(snapshot.teams.map(\.id))
        for thread in snapshot.activity where !teams.contains(thread.id) {
            place(.thread(thread, standing(thread.id)), in: places.place(chat: thread.id, host: thread.place, folder: thread.folders.first))
        }
        for task in snapshot.inbox { add(places.place(folder: task.workspace, project: task.project, host: task.place)) { $0.inbox.append(task) } }

        return places.inOrder(unlisted).compactMap { found[$0.id] }.map { project in
            var project = project
            // Stable: cards that do the same thing keep the Host's order.
            project.live = project.live.enumerated().sorted {
                ($0.element.phase.rawValue, $0.offset) < ($1.element.phase.rawValue, $1.offset)
            }.map(\.element)
            return project
        }
    }
}

// MARK: - Views

private typealias Semantic = HubTheme.Semantic

/// Tasks' sidebar: New task and New Team, then the projects with work on the
/// board, then the rest of Code's, folded. A click shows one project alone.
struct ChatTasksRail: View {
    var projects: [ChatTasksProject]
    /// Code's projects with nothing on the board.
    var others: [ChatTasksPlaces.Place]
    /// The chosen project, "" for all of them.
    @Binding var scope: String
    var newTask: () -> Void
    var newTeam: () -> Void
    /// Takes a to-do dropped on a project; nil where what can be dragged is
    /// a Team's own task, which stays with its Team.
    var drop: ((String, ChatTasksPlaces.Place) -> Void)?
    @State private var showsOthers = false
    /// The project a drag is over.
    @State private var dropTarget: String?

    var body: some View {
        let names = Dictionary(grouping: projects.map(\.place) + others, by: \.name)
        VStack(alignment: .leading, spacing: 0) {
            HubSidebarActions {
                HubSidebarAction(icon: "square.and.pencil", title: "New task", hint: "⌘N", action: newTask)
                HubSidebarAction(icon: "person.2", title: "New Team", hint: "⇧⌘N", action: newTeam)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    HubSidebarSectionHeader(title: "Projects")
                    row(id: "", icon: "square.stack", name: "All projects", count: projects.reduce(0) { $0 + $1.count })
                    ForEach(projects) { project in
                        row(id: project.id, icon: icon(project.place), name: project.place.name, count: project.count,
                            calls: project.calls.count, path: path(project.place, names))
                            .modifier(target(project.place))
                    }
                    if !others.isEmpty {
                        othersHeader
                        // The chosen one shows even while the rest are folded.
                        ForEach(others.filter { showsOthers || $0.id == scope }) { place in
                            row(id: place.id, icon: icon(place), name: place.name, count: 0, path: path(place, names))
                                .modifier(target(place))
                        }
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 8)
            }
        }
    }

    private func target(_ place: ChatTasksPlaces.Place) -> ChatTasksProjectDrop {
        ChatTasksProjectDrop(place: place, over: $dropTarget, drop: drop)
    }

    private func icon(_ place: ChatTasksPlaces.Place) -> String {
        place.id == ChatTasksPlaces.noFolder ? "tray" : place.folders.count > 1 ? "folder.on.folder" : "folder"
    }

    /// Two folders with one name are told apart by their paths, as in Code.
    private func path(_ place: ChatTasksPlaces.Place, _ names: [String: [ChatTasksPlaces.Place]]) -> String? {
        guard (names[place.name]?.count ?? 0) > 1, let first = place.folders.first else { return nil }
        return (first as NSString).abbreviatingWithTildeInPath
    }

    private func row(id: String, icon: String, name: String, count: Int, calls: Int = 0, path: String? = nil) -> some View {
        let selected = scope == id
        return Button { scope = id } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk).frame(width: 16, height: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 13, weight: selected ? .medium : .regular)).foregroundStyle(Semantic.ink).lineLimit(1)
                    if let path {
                        Text(path).font(.system(size: 10)).foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 4)
                if calls > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "hand.raised.fill").font(.system(size: 8.5))
                        Text("\(calls)").font(.system(size: 11, weight: .medium)).monospacedDigit()
                    }
                    .foregroundStyle(Semantic.approvalManual).fixedSize()
                }
                if count > 0 {
                    Text("\(count)").font(.system(size: 11)).monospacedDigit().foregroundStyle(Semantic.secondaryInk).fixedSize()
                }
            }
            .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 5).frame(minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill())
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(selected ? Semantic.selection : .clear))
        .help(id.hasPrefix("/") ? id : name)
        .accessibilityLabel(name)
        .accessibilityValue([calls > 0 ? (calls == 1 ? "1 needs you" : "\(calls) need you") : nil, count > 0 ? "\(count) on the board" : nil]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var othersHeader: some View {
        Button { showsOthers.toggle() } label: {
            HStack(spacing: 5) {
                Text("No recent tasks").font(.system(size: 11, weight: .semibold))
                Text("\(others.count)").font(.system(size: 11)).monospacedDigit()
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(showsOthers ? 90 : 0)).opacity(0.7).frame(width: 16, height: 16)
            }
            .foregroundStyle(Semantic.secondaryInk).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 12).padding(.trailing, 6).padding(.top, 14).padding(.bottom, 2)
        // A drag held here opens the list, so it can go on to a project in it.
        .onDrop(of: drop == nil ? [] : [.chatTeamTask],
                isTargeted: Binding(get: { false }, set: { if $0 { showsOthers = true } })) { _ in false }
        .accessibilityLabel("Projects with no recent tasks").accessibilityValue(showsOthers ? "Expanded" : "Collapsed")
    }
}

/// A project that takes a to-do: its sidebar row, and its section of the
/// board, with a ring while the drag is over it.
struct ChatTasksProjectDrop: ViewModifier {
    var place: ChatTasksPlaces.Place
    /// The project under the drag, shared so only one shows a ring.
    @Binding var over: String?
    var drop: ((String, ChatTasksPlaces.Place) -> Void)?
    var inset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .overlay {
                if over == place.id, drop != nil {
                    RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                        .strokeBorder(Semantic.ink.opacity(0.55), lineWidth: 1.5).padding(-inset).allowsHitTesting(false)
                }
            }
            .onDrop(of: drop == nil ? [] : [.chatTeamTask], isTargeted: Binding(get: { over == place.id }, set: { on in
                if on { over = place.id } else if over == place.id { over = nil }
            })) { providers in
                guard let drop else { return false }
                // Only a to-do has no Team before its id.
                return ChatTasksDrag.receive(providers) { team, task in if team.isEmpty { drop(task, place) } }
            }
    }
}

/// What waits on the user, whichever project it is in, so a folded or
/// unselected project never hides it. A click opens the card.
struct ChatTasksCallStrip: View {
    struct Call: Identifiable {
        var card: ChatTasksCard
        var project: String
        var id: String { card.id }

        /// Something to answer, then what failed, then what is held up, so
        /// the rows past the first few are never the ones that matter most.
        static func urgentFirst(_ calls: [Call]) -> [Call] {
            calls.enumerated().sorted {
                ($0.element.card.phase.rawValue, $0.offset) < ($1.element.card.phase.rawValue, $1.offset)
            }.map(\.element)
        }
    }
    var calls: [Call]
    var open: (ChatTasksCard) -> Void
    /// Rows shown before "N more".
    static let compact = 3
    @State private var showsAll = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HubTheme.Radius.panel, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(showsAll ? calls : Array(calls.prefix(Self.compact))) { row($0) }
            if calls.count > Self.compact {
                Button { showsAll.toggle() } label: {
                    Text(showsAll ? "Show fewer" : "\(calls.count - Self.compact) more")
                        .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                        .padding(.leading, 34).frame(maxWidth: .infinity, minHeight: 24, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(shape.fill(Semantic.cardFill))
        .overlay(shape.strokeBorder(Semantic.approvalManual.opacity(0.45), lineWidth: 1))
        .accessibilityElement(children: .contain).accessibilityLabel("Needs you")
    }

    private func row(_ call: Call) -> some View {
        Button { open(call.card) } label: {
            HStack(spacing: 8) {
                mark(call.card.phase).frame(width: 16)
                Text(call.card.title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Semantic.ink).layoutPriority(1)
                Text(call.card.reason).font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
                Spacer(minLength: 8)
                Text(call.project).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).fixedSize()
            }
            .lineLimit(1).truncationMode(.tail)
            .padding(.horizontal, 10).frame(minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill())
        .help(call.card.reason)
        .accessibilityLabel("\(call.card.title), \(call.card.reason), in \(call.project)")
    }

    private func mark(_ phase: ChatTasksCard.Phase) -> some View {
        let (icon, tone): (String, Color) = switch phase {
        case .failed: ("exclamationmark.triangle.fill", Semantic.approvalYolo)
        case .heldUp: ("exclamationmark.circle", ChatSharedPatchText.removed)
        default: ("hand.raised.fill", Semantic.approvalManual)
        }
        return Image(systemName: icon).font(.system(size: 11)).foregroundStyle(tone).accessibilityHidden(true)
    }
}
