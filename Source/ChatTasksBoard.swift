import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The Tasks part of the window: every Team on one open board, the tasks the
// user writes for them, and those not yet given to a Team, all by project.
//
// A Team is a Code chat with a roster, chosen in the roster picker the
// composer opens: one seat is a single agent, two or more a Team. Its tasks
// are that chat's Team task board (chat_todos.py) with a description and
// references added, so Code's inspector and this board show the same rows.
// The board runs nothing itself: it draws a snapshot of plain values
// (ChatTasksSnapshot), which the Chat Host's `tasks_board` fills through
// ChatTasksModel (and fixtures fill for the render harness), sends every
// change as a command through that model, and "Open in Code" goes to the
// thread where a Team works. Without a model (the harness) its buttons do
// nothing.

private typealias Semantic = HubTheme.Semantic

// MARK: - What the board draws

/// A task the user wrote. It waits in the Inbox until it is given to a Team;
/// then it is a row on that Team's task board, assigned to a member or left
/// unassigned for one of them to take.
struct ChatTaskItem: Identifiable, Equatable {
    var id: String
    var title: String
    /// The longer description: what is wanted and how to tell it is done.
    var detail = ""
    var references: [ChatTaskReference] = []
    /// The Team's Code chat, or nil while the task is in the Inbox.
    var team: String?
    /// The member holding it, or empty while it is unassigned.
    var owner = ""
    /// The Team task board's states: pending, in_progress, blocked, paused, completed.
    var status = "pending"
    /// The folder an Inbox task is about, which suggests the Team for it.
    var workspace: String?
    /// The named project it was put in, which may share its folder with others.
    var project: String?
    /// The project the Host says it is in (ChatTasksPlaces); nil from an older one.
    var place: String?
    var updated = Date()
    /// The member's name, as the Host resolved it.
    var ownerName = ""
    /// "user" (given from the board or added in Code's inspector), "member"
    /// (written by a member), or nil for rows saved before the board.
    var source: String?
    /// "held" until the board posts it to the Team, then "sent"; nil for
    /// rows that never go through the board.
    var delivery: String?
    /// `updated` exactly as the Host wrote it: an edit sends it back as
    /// `expectedUpdated`, so a stale sheet is refused rather than applied.
    var stamp = ""
    var created: Date?
    var completedAt: Date?

    /// Given from the board and not yet posted: still editable, can come
    /// back to the Inbox, and goes with "Send now".
    var isHeld: Bool { team != nil && delivery == "held" }
}

/// A screenshot, a file or a link that goes with a task.
struct ChatTaskReference: Identifiable, Equatable {
    enum Kind: Equatable { case image, file, link }
    var id: String
    var kind: Kind
    var name: String
    /// A path on this Mac, or the link's address.
    var location: String
    var size: Int?
    /// Added in this sheet and not yet sent: a file on this Mac the Host
    /// copies in, or a link it has not seen.
    var local = false
}

/// A Team as the board draws it: the Code chat behind it, its seats in
/// roster order, the folders it works in (the primary first), its approval
/// mode, and the one thing it is doing now.
struct ChatTasksTeam: Identifiable {
    struct Worktree: Decodable {
        var repository: String
        var branch: String
        var baseBranch: String
        var baseCommit: String
    }
    struct Seat: Identifiable, Equatable {
        var id: String
        var name: String
        /// The route the seat runs on, as the roster picker names it.
        var choice: String
        var effort = ""
        var responsibility = ""
        /// The member's status as chat_team.py publishes it.
        var status = "ready"
        var nextStep = ""
        /// Why the member stopped, when its status is "error".
        var failure = ""
        var usage: Int?
        var context: Int?
    }
    /// One mark per Team, as the rail gives one per chat: waiting on the
    /// user, failed, working, queued for a free slot, or idle.
    enum State: Equatable { case working, needsApproval, failed, waiting, idle }
    var id: String
    var name: String
    var seats: [Seat]
    var workspaces: [String]
    var approvalMode: String
    var state: State
    /// The approval it waits on, and the seat that asked for it.
    var approval: ChatApproval?
    var approvalSeat: String?
    /// "task" works on through checkpoints; "contribution" is one turn each.
    var mode = "task"
    var updated = Date()
    /// Why a queued Team has not started: the board's own limit, or one of
    /// the host's ceilings (16 chats, 16 model requests) that every chat shares.
    var waitReason = ""
    /// Why a failed Team stopped, when no seat says so itself.
    var failure = ""
    /// Tasks given from the board and not yet posted to the Team.
    var held = 0
    var busy = false
    /// The chat's Team is on (a board Team always should be).
    var enabled = true
    var taskWorktree: Worktree?
    /// The project the Host says it is in.
    var place: String?

    static func folderName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    /// The card's one mark for "this waits on you": an approval or a question
    /// the Team has put to the user, a task a member has blocked on, or a
    /// seat that stopped in error. Working, queued and idle Teams need no one.
    var needsUser: Bool {
        state == .needsApproval || state == .failed
    }
}

struct ChatTaskThread: Decodable, Identifiable {
    struct Lane: Decodable, Identifiable {
        let owner, name, kind, title, status: String
        let done, total: Int
        var id: String { kind + "/" + owner }
        var progress: String {
            let noun = kind == "tasks" ? "task" : "to-do"
            return "\(done) of \(total) \(noun)\(total == 1 ? "" : "s") done"
        }
    }
    let chat, title, updated: String
    let active: Bool
    let folders: [String]
    let lanes: [Lane]
    /// The project the Host says it is in.
    var place: String?
    var id: String { chat }
    /// The card's one mark, as a Team card has one: running in Code, held up
    /// on a blocked or paused item, every lane finished, or idle.
    enum State: Equatable { case running, attention, done, idle }
    var state: State {
        if active { return .running }
        if lanes.contains(where: { $0.done < $0.total && ($0.status == "blocked" || $0.status == "paused") }) { return .attention }
        return lanes.allSatisfy { $0.done >= $0.total } ? .done : .idle
    }
    var stateLabel: String {
        switch state {
        case .running: return "Running"
        case .attention: return "Needs attention"
        case .done: return "Work complete"
        case .idle: return "Idle"
        }
    }
}

/// Everything the board shows at once.
struct ChatTasksSnapshot {
    var teams: [ChatTasksTeam]
    var tasks: [ChatTaskItem]
    /// How many Teams the board may start at once; nil (the default) is no
    /// limit. Runs typed in Code are never held, and the host's own ceilings
    /// (16 chats, 16 model requests) apply either way.
    var limit: Int?
    /// The highest limit the user can choose: the host's running-chat ceiling.
    static let ceiling = 16
    var hostCeiling = ChatTasksSnapshot.ceiling
    /// Board Teams the Host counts as active, the count the limit compares with.
    var hostRunning: Int?
    /// Finished tasks the archive holds.
    var archived = 0
    var activity: [ChatTaskThread] = []
    /// Filled from the Host, rather than an empty board waiting for it.
    var loaded = true
    /// Teams mid-run, an approval or a question included.
    var running: Int { hostRunning ?? teams.filter { $0.state == .working || $0.state == .needsApproval }.count }
    var inbox: [ChatTaskItem] { tasks.filter { $0.team == nil } }
    func tasks(of team: String) -> [ChatTaskItem] { tasks.filter { $0.team == team } }
    func team(_ id: String) -> ChatTasksTeam? { teams.first { $0.id == id } }
}

/// The words, glyphs and tones of the Team task board, as Code's inspector
/// draws them (ChatTeam.swift keeps its own copies private today).
enum ChatTaskStatus {
    static func label(_ status: String) -> String { status == "in_progress" ? "In progress" : status.capitalized }
    static func tone(_ status: String) -> Color? {
        switch status {
        case "blocked", "paused": return ChatSharedPatchText.removed
        case "completed": return ChatSharedPatchText.added
        default: return nil
        }
    }
    static func symbol(_ status: String) -> String {
        switch status {
        case "in_progress": return "circle.dashed"
        case "blocked": return "exclamationmark.circle"
        case "paused": return "pause.circle"
        case "completed": return "checkmark.circle.fill"
        default: return "circle"
        }
    }
}

// MARK: - The part

/// What the Tasks part shows: the board, one Team opened out, or the
/// archive of finished tasks.
enum ChatTasksFocus: Equatable { case board, team(String), thread(String), archive }

/// What a new Team starts from before the user changes it.
struct ChatTasksTeamDraft: Equatable {
    var name = ""
    var folders: [String] = []
    var approval = "manual"
}

enum ChatTasksSheet: Equatable {
    case task(ChatTaskItem), team(ChatTasksTeamDraft), worktree(ChatTaskItem)
}

/// A task in a drag, as Code's inspector drags its chips (UTType.chatTeamTask,
/// visible only to this process): "<Team chat>\n<task>", the chat empty for
/// an Inbox task.
enum ChatTasksDrag {
    static func provider(team: String?, task: String) -> NSItemProvider {
        let provider = NSItemProvider()
        let payload = Data(((team ?? "") + "\n" + task).utf8)
        provider.registerDataRepresentation(for: .chatTeamTask, visibility: .ownProcess) { @Sendable completion in
            completion(payload, nil)
            return nil
        }
        return provider
    }

    /// The dropped task's Team ("" for the Inbox) and id, on the main actor.
    static func receive(_ providers: [NSItemProvider], _ handle: @escaping @MainActor (String, String) -> Void) -> Bool {
        let type = UTType.chatTeamTask.identifier
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(type) }) else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
            guard let data, data.count <= 512, let text = String(data: data, encoding: .utf8) else { return }
            let parts = text.components(separatedBy: "\n")
            guard parts.count == 2, !parts[1].isEmpty else { return }
            Task { @MainActor in handle(parts[0], parts[1]) }
        }
        return true
    }
}

/// The Tasks part as the app installs it: the board drawn from the Host's
/// last `tasks_board`, with Code's routes for the marks and the roster
/// picker, and every button wired to the model.
struct ChatTasksPart: View {
    @ObservedObject var model: ChatTasksModel
    @ObservedObject var chat: ChatModel

    var body: some View {
        ChatTasksWindow(snapshot: model.snapshot, routes: chat.models, roster: roster, model: model, archive: model.archive,
                        defaultFolder: chat.selected?.workspace ?? chat.recentFolders.first,
                        connection: connection, attached: chat.workspaceProjects, places: places, standing: chat.standing)
    }

    /// Code's own sidebar groups, without its sorting of every chat.
    private var places: ChatTasksPlaces {
        let groups = ChatWorkspaceGroup.rail(chats: [], folders: chat.recentFolders, projects: chat.workspaceProjects,
                                             namedProjects: chat.namedProjects).groups
        let named = Set(chat.namedProjects.map(\.id))
        return ChatTasksPlaces(
            order: groups.map { ChatTasksPlaces.Place(id: $0.id, name: $0.name, folders: $0.id == ChatTasksPlaces.noFolder ? [] : $0.folders,
                                                      named: $0.project != nil) },
            chats: Dictionary(chat.chats.map { row in
                (row.id, row.projectID.flatMap { named.contains($0) ? $0 : nil } ?? Self.resolved(row.workspace))
            }, uniquingKeysWith: { first, _ in first }),
            resolve: Self.resolved)
    }
    /// Links are followed on disk, so each path is looked up once.
    private static var paths: [String: String] = [:]
    private static func resolved(_ path: String) -> String {
        if let known = paths[path] { return known }
        let value = ChatWorkspaceGroup.identity(path)
        paths[path] = value
        return value
    }

    /// A new Team starts as one seat on Code's current model (or the first
    /// that can use tools), already a board Team so the picker keeps it a Team.
    private var roster: ChatRosterState {
        let route = chat.selectedRoute.flatMap { $0.supportsTools ? $0 : nil } ?? chat.models.first { $0.supportsTools }
        let seat = ChatRosterSeat(name: route?.label ?? "", choice: route?.id ?? "",
                                  effort: chat.selected?.effort ?? route?.efforts.last ?? "")
        return ChatRosterState(seats: [seat], board: true, resumeAvailable: true)
    }

    private var connection: String? {
        if chat.connected { return model.loaded ? nil : "Loading the board…" }
        return chat.connectionError.isEmpty ? "Connecting to Chat…" : chat.connectionError
    }
}

/// The Tasks part, laid out as Code is: the title row, the projects where Code
/// keeps its rail (the window's switch at its head), and the board on the
/// paper Code's transcript uses, one section per project.
struct ChatTasksWindow: View {
    var snapshot: ChatTasksSnapshot
    var routes: [ChatRoute]
    /// The roster a new Team starts from.
    var roster: ChatRosterState
    /// The window's switch; the app passes it through the window context.
    var tabs: HubWindowTabs?
    /// Where every change goes; nil draws the board with no-op buttons.
    var model: ChatTasksModel?
    var archive: [ChatArchivedTask]
    /// The folder a new Team starts in when the board has none to offer.
    var defaultFolder: String?
    /// Why the board cannot show the Host's state yet, if it cannot.
    var connection: String?
    /// Code's projects: a primary folder's attached folders, which a Team
    /// shares with every chat there (as opposed to its own folders).
    var attached: [String: [String]]
    /// Code's projects, which the board is grouped by.
    var places: ChatTasksPlaces
    /// What a chat is doing now, as Code's and Lanes' lists say it.
    var standing: (String) -> ChatStanding
    @State private var focus: ChatTasksFocus
    @State private var sheet: ChatTasksSheet?
    /// The sidebar is Code's: one width and one shown/hidden choice for both.
    @AppStorage(HubSidebarMetrics.visibleKey) private var railPreferred = true
    @AppStorage(HubSidebarMetrics.widthKey) private var railWidth = Double(ChatPaneSizing.railDefault)
    /// The one project shown, "" for all: this viewer's own choice, never the Host's.
    @AppStorage("tasksWorkspaceFilter") private var chosenProject = ""
    @AppStorage(HubTheme.WindowStyle.defaultsKey) private var windowStyle = HubTheme.WindowStyle.Mode.glass
    @Environment(\.hubWindow) private var hubWindow

    init(snapshot: ChatTasksSnapshot, routes: [ChatRoute], roster: ChatRosterState, tabs: HubWindowTabs? = nil,
         focus: ChatTasksFocus = .board, sheet: ChatTasksSheet? = nil, model: ChatTasksModel? = nil,
         archive: [ChatArchivedTask] = [], defaultFolder: String? = nil, connection: String? = nil,
         attached: [String: [String]] = [:], places: ChatTasksPlaces = ChatTasksPlaces(),
         standing: @escaping (String) -> ChatStanding = { _ in .idle }) {
        self.snapshot = snapshot; self.routes = routes; self.roster = roster; self.tabs = tabs
        self.model = model; self.archive = archive; self.defaultFolder = defaultFolder
        self.connection = connection; self.attached = attached; self.places = places; self.standing = standing
        _focus = State(initialValue: focus); _sheet = State(initialValue: sheet)
    }

    private var switchTabs: HubWindowTabs? { tabs ?? hubWindow?.tabs }

    /// A new Team works in the project it is made from, or the one shown.
    private func teamDraft(_ place: ChatTasksPlaces.Place?) -> ChatTasksTeamDraft {
        if let folders = place?.teamFolders, !folders.isEmpty { return ChatTasksTeamDraft(folders: folders) }
        return ChatTasksTeamDraft(folders: snapshot.teams.first?.workspaces.first.map { [$0] } ?? defaultFolder.map { [$0] } ?? [])
    }

    /// The project shown alone, if it is still one: on the board, or in Code.
    private func scope(_ projects: [ChatTasksProject]) -> ChatTasksPlaces.Place? {
        chosenProject.isEmpty ? nil : projects.first { $0.id == chosenProject }?.place ?? places.order.first { $0.id == chosenProject }
    }

    var body: some View {
        let projects = ChatTasksProject.group(snapshot, places: places, standing: standing)
        let scope = scope(projects)
        let onBoard = Set(projects.map(\.id))
        let others = places.order.filter { !onBoard.contains($0.id) }
        // Choosing a project always leads back to the board.
        let choice = Binding(get: { scope?.id ?? "" }, set: { chosenProject = $0; focus = .board })
        VStack(spacing: 0) {
            HubTitleRow {
                if let hubWindow { HubQuickControls(model: hubWindow.hub, attention: hubWindow.attention) }
            }
            GeometryReader { proxy in
                let panes = ChatPaneSizing.layout(window: proxy.size.width, railPreferred: railPreferred, inspectorVisible: false,
                                                  rail: railWidth, inspector: 0)
                HStack(spacing: 0) {
                    if panes.rail > 0 {
                        HubSidebar(tabs: switchTabs) {
                            ChatTasksRail(projects: projects, others: others, scope: choice,
                                          newTask: { newTask(in: scope) }, newTeam: { newTeam(in: scope) },
                                          drop: focus == .board ? { id, place in move(id, to: place) } : nil)
                        }
                        .hubGlassPane(.sidebar).frame(width: panes.rail)
                        ChatPaneDivider(label: "Sidebar width", width: panes.rail, direction: 1,
                            resize: { railWidth = Double(ChatPaneSizing.clamp($0, 150, 360)) },
                            reset: { railWidth = Double(ChatPaneSizing.railDefault) })
                    }
                    VStack(spacing: 0) {
                        if panes.rail == 0, let switchTabs { HubModeSwitchBand(tabs: switchTabs) }
                        ChatTasksHeader(snapshot: snapshot, cards: projects.flatMap(\.cards), places: projects.map(\.place) + others,
                                        focus: $focus, scope: choice, railVisible: panes.rail > 0,
                                        toggleRail: { railPreferred.toggle() }, newTask: { newTask(in: scope) },
                                        setLimit: { model?.setLimit($0) }, openArchive: openArchive)
                        if let notice = model?.notice, !notice.isEmpty { noticeLine(notice) }
                        Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width)
                        content(projects, others: others, scope: scope).frame(maxWidth: .infinity, maxHeight: .infinity).hubGlassPane(.transcript)
                    }
                }
            }
            // A launch or gateway notice from the title row shows here too.
            .overlay(alignment: .top) { if let hubWindow { HubNoticeOverlay(model: hubWindow.hub) } }
        }
        .frame(minWidth: 720, minHeight: 500)
        .overlay { sheetLayer }
        // ⌘N and ⇧⌘N stay with the part whether or not the sidebar shows; the
        // hidden part never gets them (HubWindowContent).
        .background {
            Button("New task") { newTask(in: scope) }.keyboardShortcut("n", modifiers: .command)
                .disabled(sheet != nil).frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            Button("New Team") { newTeam(in: scope) }.keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(sheet != nil).frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
        .onChange(of: model?.sheetDone) { _, _ in sheet = nil }
        .onChange(of: model?.requestedChat, initial: true) { _, chat in
            guard let chat else { return }
            focus = snapshot.team(chat) == nil ? .thread(chat) : .team(chat)
            model?.requestedChat = nil
        }
        .environment(\.hubSurfaceStyle, windowStyle)
        .chatHues()
        .background {
            if windowStyle == .glass { VibrancyBackground().overlay(Semantic.glassScrim).ignoresSafeArea() }
            else { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
        }
        .ignoresSafeArea()
    }

    /// A new task: given to `team` when written from one, otherwise one of
    /// its project's to-dos.
    private func newTask(team: String? = nil, in place: ChatTasksPlaces.Place? = nil) {
        guard sheet == nil else { return }
        model?.closeSheet()
        sheet = .task(ChatTaskItem(id: "new-" + UUID().uuidString, title: "", team: team,
                                   workspace: team == nil ? place?.folders.first : nil,
                                   project: team == nil && place?.named == true ? place?.id : nil))
    }
    /// A to-do put in another project; dropped on its own it stays as it is.
    private func move(_ id: String, to place: ChatTasksPlaces.Place) {
        guard let task = snapshot.inbox.first(where: { $0.id == id }),
              places.place(folder: task.workspace, project: task.project, host: task.place) != place.id else { return }
        model?.move(task, folder: place.folders.first, project: place.named ? place.id : nil)
    }
    private func newTeam(in place: ChatTasksPlaces.Place?) {
        guard sheet == nil else { return }
        model?.closeSheet()
        sheet = .team(teamDraft(place))
    }
    private func openArchive() {
        focus = .archive
        model?.loadArchive()
    }
    private func dismissSheet() {
        model?.closeSheet()
        sheet = nil
    }

    private func noticeLine(_ notice: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(notice).font(HubTheme.Typography.detail).foregroundStyle(Semantic.accentOnSurface)
                .textSelection(.enabled).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button { model?.notice = "" } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }
                .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk).accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, HubTheme.Spacing.md).padding(.bottom, 6)
    }

    @ViewBuilder private func content(_ projects: [ChatTasksProject], others: [ChatTasksPlaces.Place], scope: ChatTasksPlaces.Place?) -> some View {
        switch focus {
        case .board:
            let shown = scope.map { scope in projects.filter { $0.id == scope.id } } ?? projects
            // Shown alone, a project's own cards say what needs the user; the
            // strip then has only what the other projects would hide.
            let calls = ChatTasksCallStrip.Call.urgentFirst(projects.filter { $0.id != scope?.id }.flatMap { project in
                project.calls.map { ChatTasksCallStrip.Call(card: $0, project: project.place.name) }
            })
            if projects.isEmpty {
                ChatTasksEmpty(text: connection ?? "Chats appear here when they have tasks or to-dos. Choose New Team to give work to a Team.")
            } else {
                ChatTasksProjectSections(projects: shown, calls: calls, single: scope, teams: snapshot.teams, routes: routes, model: model,
                                         places: (projects.map(\.place) + others).filter { $0.id != ChatTasksPlaces.noFolder }
                                             + [ChatTasksPlaces.nowhere],
                                         move: move, show: show, open: { sheet = .task($0) },
                                         runInWorktree: { model?.closeSheet(); sheet = .worktree($0) },
                                         newTask: { newTask(in: $0) }, newTeam: { newTeam(in: $0) })
            }
        case .team(let id), .thread(let id):
            if let team = snapshot.team(id) {
                ChatTasksTeamBoard(team: team, tasks: snapshot.tasks(of: id), routes: routes, model: model,
                                   own: ownFolders(team), newTask: { newTask(team: id) },
                                   open: { sheet = .task($0) })
            } else if let thread = snapshot.activity.first(where: { $0.id == id }) {
                ScrollView {
                    ChatTaskActivityCard(thread: thread, standing: standing(thread.id), expanded: true, details: {}, open: { model?.open(id) }).padding(20)
                }
            } else {
                ChatTasksEmpty(text: "This chat no longer has work on the board.")
            }
        case .archive:
            ChatTasksArchive(rows: archive, places: places, loading: model?.archiveLoading ?? false, routes: routes, clear: { model?.clearArchive() })
        }
    }

    private func placeName(_ task: ChatTaskItem) -> String? {
        let id = places.place(folder: task.workspace, project: task.project, host: task.place)
        return places.order.first { $0.id == id }?.name
    }

    private func show(_ card: ChatTasksCard) {
        switch card {
        case .team(let team, _): focus = .team(team.id)
        case .thread(let thread, _): focus = .thread(thread.id)
        }
    }

    /// A Team's own folders: those beyond its primary that are not the
    /// primary's attached project folders (Code's rail owns those).
    private func ownFolders(_ team: ChatTasksTeam) -> [String] {
        guard let primary = team.workspaces.first else { return [] }
        let shared = Set(attached[primary] ?? [])
        return team.workspaces.dropFirst().filter { !shared.contains($0) }
    }

    /// A sheet sits under the title row over a veil, as a window sheet does.
    @ViewBuilder private var sheetLayer: some View {
        if let sheet {
            ZStack(alignment: .top) {
                Rectangle().fill(Semantic.dynamic(light: NSColor.black.withAlphaComponent(0.16),
                                                  dark: NSColor.black.withAlphaComponent(0.52)))
                    .onTapGesture {}
                switch sheet {
                case .task(let task):
                    let original = snapshot.tasks.first { $0.id == task.id }
                    ChatTaskEditor(task: task, isNew: original == nil, teams: snapshot.teams,
                                   routes: routes, place: placeName(task), teamLocked: original?.team != nil,
                                   pending: model?.sheetPending ?? false, notice: model?.sheetNotice ?? "",
                                   cancel: dismissSheet,
                                   save: { edited in
                                       if let model { model.save(edited, original: original) } else { self.sheet = nil }
                                   },
                                   delete: original.map { original -> () -> Void in { model?.delete(original, fromSheet: true) } })
                        .padding(.top, HubWindowMetrics.titleHeight + 14)
                case .team(let draft):
                    ChatTasksNewTeam(draft: draft, routes: routes, roster: roster, pending: model?.sheetPending ?? false,
                                     notice: model?.sheetNotice ?? "", boardFolders: snapshot.teams.compactMap(\.workspaces.first),
                                     refresh: { model?.refresh() },
                                     cancel: dismissSheet,
                                     create: { name, folders, approval, seats, run in
                                         model?.createTeam(name: name, folders: folders, approvalMode: approval, seats: seats, run: run)
                                     },
                                     problem: { model?.sheetNotice = $0 })
                        .padding(.top, HubWindowMetrics.titleHeight + 14)
                case .worktree(let task):
                    let folder = task.workspace ?? teamDraft(nil).folders.first
                    ChatTasksNewTeam(draft: ChatTasksTeamDraft(folders: folder.map { [$0] } ?? []),
                                     routes: routes, roster: roster, pending: model?.sheetPending ?? false,
                                     notice: model?.sheetNotice ?? "", refresh: { model?.refresh() }, cancel: dismissSheet,
                                     problem: { model?.sheetNotice = $0 }, worktreeTask: task,
                                     launch: { workspace, base, approval, seats, run in
                                         model?.runInWorktree(task, workspace: workspace, baseBranch: base,
                                                              approvalMode: approval, seats: seats, run: run)
                                     })
                        .padding(.top, HubWindowMetrics.titleHeight + 14)
                }
            }
        }
    }
}

/// What the board says when it has no Teams to draw.
private struct ChatTasksEmpty: View {
    var text: String
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk).multilineTextAlignment(.center)
            .frame(maxWidth: 420).padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Header

/// The board's header, as Code's chat header: the rail control and the
/// project shown on the left; on the right the archive, what is working, and
/// how many Teams may work at once. Away from the board, whose strip and
/// sections say it, the header also counts what needs the user.
private struct ChatTasksHeader: View {
    var snapshot: ChatTasksSnapshot
    var cards: [ChatTasksCard]
    /// Every project the board can show alone.
    var places: [ChatTasksPlaces.Place]
    @Binding var focus: ChatTasksFocus
    /// The project shown, "" for all of them.
    @Binding var scope: String
    var railVisible: Bool
    var toggleRail: () -> Void
    var newTask: () -> Void
    var setLimit: (Int?) -> Void
    var openArchive: () -> Void

    var body: some View {
        HStack(spacing: HubTheme.Spacing.sm) {
            iconButton("sidebar.left", label: railVisible ? "Hide the sidebar" : "Show the sidebar", help: "Projects (⌃⌘S)", action: toggleRail)
                .keyboardShortcut("s", modifiers: [.command, .control])
            if !railVisible { iconButton("square.and.pencil", label: "New task", help: "New task (⌘N)", action: newTask) }
            switch focus {
            case .board:
                // The sidebar picks the project; with it hidden the title does.
                if railVisible { title } else { projectMenu }
            case .team, .thread:
                back
            case .archive:
                back
                Text("Done").font(.system(size: 13, weight: .semibold)).foregroundStyle(Semantic.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 8)
            if focus != .archive, snapshot.archived > 0 { archiveButton }
            summary
        }
        .padding(.horizontal, HubTheme.Spacing.md).padding(.vertical, 7)
        .frame(minHeight: 36)
    }

    private func iconButton(_ icon: String, label: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 13)).foregroundStyle(Semantic.secondaryInk)
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).help(help)
    }

    private var back: some View {
        Button { focus = .board } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                Text("Tasks").font(.system(size: 13, weight: .medium))
            }.foregroundStyle(Semantic.secondaryInk).padding(.horizontal, 6).frame(height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill()).help("Back to the board").accessibilityLabel("Back to the board")
    }

    private var title: some View {
        Text(places.first { $0.id == scope }?.name ?? "All projects").font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Semantic.ink).lineLimit(1).accessibilityAddTraits(.isHeader)
    }

    private var projectMenu: some View {
        Menu {
            Button { scope = "" } label: {
                if scope.isEmpty { Label("All projects", systemImage: "checkmark") } else { Text("All projects") }
            }
            Divider()
            ForEach(places) { place in
                Button { scope = place.id } label: {
                    if place.id == scope { Label(place.name, systemImage: "checkmark") } else { Text(place.name) }
                }
                .help(place.folders.first ?? place.name)
            }
        } label: {
            HStack(spacing: 4) {
                title
                Image(systemName: "chevron.down").font(.system(size: 8)).foregroundStyle(Semantic.secondaryInk)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Project").accessibilityValue(places.first { $0.id == scope }?.name ?? "All projects")
        .help("Show one project or all of them")
    }

    /// The archive of finished tasks, one click from the board.
    private var archiveButton: some View {
        Button(action: openArchive) {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle").font(.system(size: 10.5))
                Text("Done")
                Text("\(snapshot.archived)").monospacedDigit()
            }
            .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
            .padding(.horizontal, 7).frame(height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill())
        .help("Tasks the board's Teams finished").accessibilityLabel("Done, \(snapshot.archived) finished tasks")
    }

    /// What needs the user, what failed, what works and what waits; a narrow
    /// header keeps the marks and their numbers.
    private var summary: some View {
        ViewThatFits(in: .horizontal) {
            summaryRow(words: true)
            summaryRow(words: false)
        }
    }

    private func summaryRow(words: Bool) -> some View {
        let count = { (state: ChatTasksTeam.State) in snapshot.teams.filter { $0.state == state }.count }
        let working = count(.working), waiting = count(.waiting)
        let failed = focus == .board ? 0 : cards.filter { $0.phase == .failed }.count
        let needs = focus == .board ? 0 : cards.filter(\.callsForUser).count - failed
        // Without a limit the menu's own label says how many run; with one it
        // names the limit, so the working count goes beside it.
        let counts = [working > 0 && snapshot.limit != nil ? "\(working) working" : nil, waiting > 0 ? "\(waiting) queued" : nil].compactMap { $0 }
        return HStack(spacing: 10) {
            if needs > 0 {
                mark("hand.raised.fill", Semantic.approvalManual, words ? (needs == 1 ? "1 needs you" : "\(needs) need you") : "\(needs)")
                    .help(needs == 1 ? "1 chat or Team needs you" : "\(needs) chats or Teams need you")
            }
            if failed > 0 {
                mark("exclamationmark.triangle.fill", Semantic.approvalYolo, words ? "\(failed) failed" : "\(failed)")
                    .help(failed == 1 ? "1 chat or Team failed" : "\(failed) chats or Teams failed")
            }
            if words, !counts.isEmpty { Text(counts.joined(separator: " · ")) }
            limitMenu(words: words)
        }
        .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).lineLimit(1).fixedSize()
    }

    private func mark(_ icon: String, _ tone: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 10)).foregroundStyle(tone)
            Text(text).monospacedDigit().foregroundStyle(Semantic.ink)
        }
        .accessibilityElement(children: .combine)
    }

    private func limitMenu(words: Bool) -> some View {
        let running = snapshot.running + snapshot.activity.filter(\.active).count
        let title: String = {
            guard let limit = snapshot.limit else { return "\(running) running" }
            return words ? "Up to \(limit) at once" : "\(limit) at once"
        }()
        return Menu {
            Section("Teams the board starts at once") {
                Button { setLimit(nil) } label: {
                    if snapshot.limit == nil { Label("No limit", systemImage: "checkmark") } else { Text("No limit") }
                }
                ForEach(Array(1...max(1, snapshot.hostCeiling)), id: \.self) { count in
                    Button { setLimit(count) } label: {
                        if count == snapshot.limit { Label("\(count)", systemImage: "checkmark") } else { Text("\(count)") }
                    }
                }
            }
            Section {
                Text("Provider Hub runs at most \(snapshot.hostCeiling) chats and \(ChatTasksSnapshot.ceiling) model requests at once, with or without a limit.")
            }
        } label: {
            HStack(spacing: 3) {
                Text(title).monospacedDigit()
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold))
            }
            .foregroundStyle(Semantic.secondaryInk).padding(.horizontal, 6).frame(height: 22).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().modifier(ChatHoverFill())
        .accessibilityLabel(snapshot.limit.map { "Teams the board starts at once: up to \($0)" } ?? "\(running) chats running, no Team limit")
        .help(snapshot.limit == nil
              ? "No limit: the board starts every Team that has tasks. Choose a limit to queue the rest, first come first served."
              : "How many Teams the board starts at once. The rest wait for a free slot, first come first served. Runs you start in Code are never held.")
    }
}

// MARK: - Tasks

/// A task's references as quiet counts, then the folder it is about and its age.
struct ChatTaskMeta: View {
    var task: ChatTaskItem
    var showsWorkspace = false
    var showsAge = true

    var body: some View {
        let images = task.references.filter { $0.kind == .image }.count
        let others = task.references.count - images
        let place = [showsWorkspace ? task.workspace.map(ChatTasksTeam.folderName) : nil,
                     showsAge ? ChatRailTime.short(task.updated) : nil].compactMap { $0 }.joined(separator: " · ")
        HStack(spacing: 8) {
            if images > 0 { count("photo", images, label: images == 1 ? "1 screenshot" : "\(images) screenshots") }
            if others > 0 { count("link", others, label: others == 1 ? "1 reference" : "\(others) references") }
            if !place.isEmpty { Text(place).lineLimit(1).truncationMode(.tail) }
        }
        .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
    }

    private func count(_ icon: String, _ value: Int, label: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9.5))
            Text("\(value)").monospacedDigit()
        }
        .fixedSize().accessibilityElement(children: .ignore).accessibilityLabel(label)
    }
}

// MARK: - Board

/// The board: what needs the user, then a section for each project, in Code's
/// order whatever they are doing, so a project is always where it was.
private struct ChatTasksProjectSections: View {
    var projects: [ChatTasksProject]
    /// What needs the user and the sections below would not show at once.
    var calls: [ChatTasksCallStrip.Call]
    /// The one project shown, if the board is not showing them all.
    var single: ChatTasksPlaces.Place?
    /// Every Team on the board, for "Give to".
    var teams: [ChatTasksTeam]
    var routes: [ChatRoute]
    var model: ChatTasksModel?
    /// Every project a to-do can move to.
    var places: [ChatTasksPlaces.Place]
    var move: (String, ChatTasksPlaces.Place) -> Void
    var show: (ChatTasksCard) -> Void
    var open: (ChatTaskItem) -> Void
    var runInWorktree: (ChatTaskItem) -> Void
    var newTask: (ChatTasksPlaces.Place) -> Void
    var newTeam: (ChatTasksPlaces.Place) -> Void
    /// Folded projects by id, a line each: this viewer's own, like the choice of project.
    @AppStorage("tasksFoldedProjects") private var folded = ""
    /// Projects whose idle and finished work is not as it starts: folded on
    /// the whole board, open where the project is shown alone.
    @State private var quietFlipped: Set<String> = []
    @State private var quietShowsAll: Set<String> = []
    /// The project a dragged to-do is over.
    @State private var dropTarget: String?
    /// Quiet rows shown before "Show more".
    private static let quietRows = 12

    var body: some View {
        GeometryReader { proxy in
            let columns = max(1, min(4, Int((proxy.size.width - 40 + 16) / (300 + 16))))
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !calls.isEmpty { ChatTasksCallStrip(calls: calls, open: show) }
                    if projects.contains(where: { !$0.live.isEmpty }) { ChatTasksKey().padding(.bottom, -8) }
                    ForEach(projects) { section($0, columns: columns) }
                    if let single, projects.isEmpty { nothing(in: single) }
                }
                .padding(20)
            }
        }
    }

    // MARK: A project

    private func section(_ project: ChatTasksProject, columns: Int) -> some View {
        // With nothing but idle and finished work the header folds that.
        let onlyQuiet = project.live.isEmpty && project.inbox.isEmpty
        let open = single != nil || (onlyQuiet ? quietOpen(project) : !foldedIDs.contains(project.id))
        return VStack(alignment: .leading, spacing: 12) {
            if single == nil {
                header(project, open: open) { if onlyQuiet { flipQuiet(project) } else { fold(project.id, open) } }
            }
            if open {
                if !project.live.isEmpty { cards(project, columns: columns) }
                if !project.inbox.isEmpty { todos(project) }
                if !project.quiet.isEmpty { quiet(project, folds: single != nil || !onlyQuiet) }
            }
        }
        // Anywhere in a section takes a to-do for its project; a Team's own
        // card, on top, takes it for that Team.
        .contentShape(Rectangle())
        .modifier(ChatTasksProjectDrop(place: project.place, over: $dropTarget, drop: move, inset: 8))
        .accessibilityElement(children: .contain).accessibilityLabel(project.place.name)
    }

    private func header(_ project: ChatTasksProject, open: Bool, toggle: @escaping () -> Void) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button(action: toggle) {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                            .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12, height: 16)
                        Text(project.place.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Semantic.ink).layoutPriority(1)
                        Text(project.summary).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
                        Spacer(minLength: 0)
                    }
                    .lineLimit(1).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(project.place.folders.first ?? project.place.name)
                .accessibilityLabel(project.place.name + ", " + project.summary).accessibilityValue(open ? "Expanded" : "Collapsed")
                .accessibilityAddTraits(.isHeader)
                addMenu(project.place)
            }
            Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width)
        }
    }

    private func addMenu(_ place: ChatTasksPlaces.Place) -> some View {
        Menu {
            Button("New Task…") { newTask(place) }
            Button("New Team…") { newTeam(place) }
        } label: {
            Image(systemName: "plus").font(.system(size: 11, weight: .medium)).foregroundStyle(Semantic.secondaryInk)
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().modifier(ChatHoverFill())
        .help("New task or Team in \(place.name)").accessibilityLabel("New task or Team in \(place.name)")
    }

    private func nothing(in place: ChatTasksPlaces.Place) -> some View {
        VStack(spacing: 10) {
            Text("Nothing on the board for \(place.name) from the last week.").font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
            Button("New Task…") { newTask(place) }.buttonStyle(ChatButtonStyle())
        }
        .frame(maxWidth: .infinity).padding(.vertical, 60)
    }

    // MARK: Live work

    private func cards(_ project: ChatTasksProject, columns: Int) -> some View {
        let hiding = Set(project.place.folders)
        return ChatTasksColumns(items: project.live, columns: columns, gap: 16, weight: weight) { card in
            switch card {
            case .team(let team, let tasks):
                ChatTasksTeamCard(team: team, tasks: tasks, routes: routes, model: model, hiding: hiding) { show(card) }
            case .thread(let thread, let standing):
                ChatTaskActivityCard(thread: thread, standing: standing, hiding: hiding, expanded: false,
                                     details: { show(card) }, open: { model?.open(thread.id) })
            }
        }
    }

    /// A card's rough height, so the columns come out even.
    private func weight(_ card: ChatTasksCard) -> CGFloat {
        switch card {
        case .team(let team, let tasks):
            let unassigned = tasks.filter { $0.owner.isEmpty && $0.status != "completed" }.count
            // The footer is a progress bar and two lines (about 36pt).
            return 156 + CGFloat(team.seats.count) * 26 + (unassigned > 0 ? 30 + CGFloat(min(unassigned, 2)) * 22 : 0)
                + (team.state == .needsApproval ? 110 : 0) + (team.state == .waiting && !team.waitReason.isEmpty ? 20 : 0)
        case .thread(let thread, _):
            return 110 + CGFloat(min(thread.lanes.count, ChatTaskActivityCard.compactLanes)) * 26
                + (thread.lanes.count > ChatTaskActivityCard.compactLanes ? 20 : 0)
        }
    }

    // MARK: To do

    /// The project's tasks that no Team has yet: dragged onto a Team, or given
    /// from the row's menu.
    private func todos(_ project: ChatTasksProject) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("To do · \(project.inbox.count)").chatTasksCaption().padding(.horizontal, 10).padding(.bottom, 2)
            ForEach(project.inbox) { todo($0, in: project) }
        }
    }

    private func todo(_ task: ChatTaskItem, in project: ChatTasksProject) -> some View {
        HStack(spacing: 4) {
            Button { open(task) } label: {
                HStack(spacing: 8) {
                    ChatTasksTaskGlyph(status: task.status).frame(width: 14)
                    Text(task.title).font(.system(size: 12.5)).foregroundStyle(Semantic.ink).lineLimit(1).truncationMode(.tail)
                    ChatTaskMeta(task: task).fixedSize()
                    Spacer(minLength: 8)
                }
                .padding(.leading, 10).frame(minHeight: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(task.title)
            .accessibilityHint("Opens the task. Drag it onto a Team to give it to them, or onto another project to move it.")
            Menu { giveMenu(task, in: project) } label: {
                HStack(spacing: 3) {
                    Text("Give to")
                    Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold))
                }
                .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                .padding(.horizontal, 6).frame(height: 22).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().modifier(ChatHoverFill())
            .padding(.trailing, 6).accessibilityLabel("Give \(task.title) to")
        }
        .modifier(ChatHoverFill())
        .onDrag { ChatTasksDrag.provider(team: nil, task: task.id) }
        .contextMenu {
            Button("Open") { open(task) }
            Menu("Give to") { giveMenu(task, in: project) }
            Menu("Move to") {
                ForEach(places.filter { $0.id != project.id }) { place in Button(place.name) { move(task.id, place) } }
            }
            Divider()
            Button("Delete") { model?.delete(task) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Delete")) { model?.delete(task) }
    }

    /// This project's Teams, then the others, then a worktree of its own.
    @ViewBuilder private func giveMenu(_ task: ChatTaskItem, in project: ChatTasksProject) -> some View {
        let here = Set(project.cards.map(\.chat))
        ForEach(teams.filter { here.contains($0.id) }) { team in Button(team.name) { model?.give(task.id, to: team.id) } }
        let rest = teams.filter { !here.contains($0.id) }
        if !rest.isEmpty {
            Section("Other projects") {
                ForEach(rest) { team in Button(team.name) { model?.give(task.id, to: team.id) } }
            }
        }
        Section { Button("A New Worktree…") { runInWorktree(task) } }
    }

    // MARK: Idle and finished

    private func quiet(_ project: ChatTasksProject, folds: Bool) -> some View {
        let open = !folds || quietOpen(project)
        let all = quietShowsAll.contains(project.id) || project.quiet.count <= Self.quietRows + 1
        return VStack(alignment: .leading, spacing: 2) {
            if folds {
                Button { flipQuiet(project) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 14, height: 14)
                        Text(project.quietSummary).font(.system(size: 11.5)).monospacedDigit()
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Semantic.secondaryInk).padding(.horizontal, 10).frame(minHeight: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain).modifier(ChatHoverFill())
                .accessibilityLabel(project.quietSummary + " in \(project.place.name)").accessibilityValue(open ? "Expanded" : "Collapsed")
            }
            if open {
                ForEach(all ? project.quiet : Array(project.quiet.prefix(Self.quietRows))) { card in
                    ChatTasksQuietRow(card: card, model: model) { show(card) }
                }
                if !all {
                    Button { quietShowsAll.insert(project.id) } label: {
                        Text("Show \(project.quiet.count - Self.quietRows) more").font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk)
                            .padding(.leading, 32).frame(maxWidth: .infinity, minHeight: 26, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).modifier(ChatHoverFill())
                }
            }
        }
    }

    private func quietKey(_ project: ChatTasksProject) -> String { (single == nil ? "board/" : "alone/") + project.id }
    private func quietOpen(_ project: ChatTasksProject) -> Bool { quietFlipped.contains(quietKey(project)) != (single != nil) }
    private func flipQuiet(_ project: ChatTasksProject) {
        let key = quietKey(project)
        if quietFlipped.remove(key) == nil { quietFlipped.insert(key) }
    }

    private var foldedIDs: Set<String> { Set(folded.split(separator: "\n").map(String.init)) }
    private func fold(_ id: String, _ on: Bool) {
        var ids = foldedIDs
        if on { ids.insert(id) } else { ids.remove(id) }
        folded = ids.sorted().joined(separator: "\n")
    }
}

/// Idle or finished work in one line: its state, name, progress and age. It
/// opens as its card would, and a Team here still takes a task dropped on it.
private struct ChatTasksQuietRow: View {
    var card: ChatTasksCard
    var model: ChatTasksModel?
    var show: () -> Void
    @State private var targeted = false

    private var progress: ChatTaskProgress {
        switch card {
        case .team(_, let tasks): return ChatTaskProgress(tasks)
        case .thread(let thread, _): return thread.progress
        }
    }
    private var updated: Date? {
        switch card {
        case .team(let team, _): return team.updated
        case .thread(let thread, _): return ChatTasksModel.date(thread.updated)
        }
    }
    private var team: ChatTasksTeam? { if case .team(let team, _) = card { return team } else { return nil } }

    var body: some View {
        let done = card.phase == .done
        let detail = ["\(progress.done) of \(progress.total)", updated.map { ChatRailTime.short($0) }].compactMap { $0 }.joined(separator: " · ")
        Button(action: show) {
            HStack(spacing: 8) {
                ChatTasksTaskGlyph(status: done ? "completed" : "pending").frame(width: 14)
                Text(card.title).font(.system(size: 12.5)).foregroundStyle(done ? Semantic.secondaryInk : Semantic.ink)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                Text(detail).font(.system(size: 11)).monospacedDigit().foregroundStyle(Semantic.secondaryInk).fixedSize()
            }
            .padding(.horizontal, 10).frame(minHeight: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill())
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).strokeBorder(Semantic.ink.opacity(0.55), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: team == nil ? [] : [.chatTeamTask], isTargeted: $targeted) { providers in
            guard let team else { return false }
            return ChatTasksDrag.receive(providers) { source, task in
                if source.isEmpty { model?.give(task, to: team.id) }
            }
        }
        .contextMenu {
            if let team { ChatTasksTeamMenu(team: team, model: model, expand: show) } else {
                Button("Show Details", action: show)
                Button("Open in Code") { model?.open(card.chat) }
            }
        }
        .accessibilityLabel("\(card.title), \(done ? "finished" : "idle"), \(progress.summary)")
    }
}

struct ChatTaskInspectorLink: View {
    @ObservedObject var model: ChatTasksModel
    let chat: String
    let tabs: HubWindowTabs

    var body: some View {
        if model.snapshot.team(chat) != nil || model.snapshot.activity.contains(where: { $0.id == chat }) {
            Button {
                model.requestedChat = chat
                tabs.select(.tasks)
            } label: {
                Label("View in Tasks", systemImage: "checklist")
            }.buttonStyle(.plain).font(.callout).foregroundStyle(Semantic.accentOnSurface)
            .help("Show this chat’s work in Tasks").padding(.horizontal, 14).padding(.top, 10)
        }
    }
}

/// A chat with tasks or to-dos and no Team of the board's own, drawn as a
/// Team's card is: its mark, name and state; the folders it works in; each
/// lane (a member's tasks, or the chat's to-dos) with the item in hand; then
/// the strip, the line on what happens next, and the way to its thread.
/// Opened out it shows every lane in full.
private struct ChatTaskActivityCard: View {
    let thread: ChatTaskThread
    /// What Code knows of the chat: an approval or a question it waits on.
    var standing: ChatStanding = .idle
    /// Folders the section above already names.
    var hiding: Set<String> = []
    let expanded: Bool
    let details, open: () -> Void
    /// Lanes a board card shows before "N more".
    static let compactLanes = 4

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: HubTheme.Radius.panel, style: .continuous) }
    private var lanes: [ChatTaskThread.Lane] { expanded ? thread.lanes : Array(thread.lanes.prefix(Self.compactLanes)) }
    private var folders: [String] { thread.folders.filter { !$0.isEmpty && !hiding.contains($0) } }
    private var phase: ChatTasksCard.Phase { ChatTasksCard.thread(thread, standing).phase }
    /// The tone of a card that waits on the user: the approval blue for
    /// something to answer, red for a stop.
    private var call: Color? {
        switch phase {
        case .needsYou: return Semantic.approvalManual
        case .failed: return Semantic.approvalYolo
        case .heldUp: return ChatSharedPatchText.removed
        default: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    mark
                    Text(thread.title).font(.system(size: expanded ? 17 : 13, weight: .semibold)).foregroundStyle(Semantic.ink)
                        .lineLimit(1).accessibilityAddTraits(expanded ? .isHeader : [])
                    Spacer(minLength: 6)
                    stateChip
                }
                if expanded || !folders.isEmpty { place }
            }
            VStack(alignment: .leading, spacing: 7) {
                ForEach(lanes) { laneRow($0) }
                if thread.lanes.count > lanes.count {
                    Text("\(thread.lanes.count - lanes.count) more").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                        .padding(.leading, 22)
                }
                if thread.lanes.isEmpty {
                    Text("No tasks yet").font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
                }
            }
            footer
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(Semantic.cardFill))
        .overlay(shape.strokeBorder(call?.opacity(0.45) ?? Semantic.hairline, lineWidth: call == nil ? 0.5 : 1))
        .contentShape(shape)
        .onTapGesture { if !expanded { details() } }
        .contextMenu {
            if !expanded { Button("Show Details", action: details) }
            Button("Open in Code", action: open)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(thread.title)
        .accessibilityAction(named: Text("Show task activity")) { if !expanded { details() } }
    }

    /// A chat's mark: one plate, as a one-seat Team's stack draws it, its
    /// ring in the accent while the chat runs.
    private var mark: some View {
        let size: CGFloat = expanded ? 24 : 20
        return Image(systemName: "text.bubble").font(.system(size: (size * 0.5).rounded(), weight: .medium))
            .foregroundStyle(thread.active ? Semantic.accentOnSurface : Semantic.secondaryInk)
            .frame(width: size, height: size)
            .background(Circle().fill(Semantic.composerFill))
            .overlay(Circle().strokeBorder(thread.active ? Semantic.accentOnSurface : Semantic.composerRim,
                                           lineWidth: thread.active ? 1.2 : 0.5))
            .accessibilityHidden(true)
    }

    /// The chat's one state, in the capsule a Team card uses.
    private var stateChip: ChatSharedStatusChip {
        switch phase {
        case .needsYou: return chip("Needs you", .hand, Semantic.approvalManual)
        case .failed: return chip("Failed", .warning, Semantic.approvalYolo)
        case .heldUp: return chip("Needs attention", .warning, ChatSharedPatchText.removed)
        case .working, .queued: return chip("Working", .spinner, Semantic.accentOnSurface)
        case .done: return chip("Done", .check, ChatSharedPatchText.added, quiet: true)
        case .idle: return chip("Idle", .none, nil, quiet: true)
        }
    }

    private func chip(_ label: String, _ mark: ChatSharedStatusChip.Mark, _ tone: Color?, quiet: Bool = false) -> ChatSharedStatusChip {
        ChatSharedStatusChip(label: label, mark: mark, tone: tone, quiet: quiet, ink: Semantic.ink, secondary: Semantic.secondaryInk)
    }

    /// Where the chat works, then a quiet capsule saying it is a chat rather
    /// than a board Team.
    private var place: some View {
        let shown = expanded ? folders : Array(folders.prefix(2))
        return HStack(spacing: 6) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, folder in
                ChatTasksFolderChip(path: folder, primary: index == 0)
            }
            if folders.count > shown.count {
                Text("+\(folders.count - shown.count)").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
            }
            Spacer(minLength: 6)
            Text("Chat").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).fixedSize()
                .padding(.horizontal, 7).frame(height: 18)
                .overlay(Capsule().strokeBorder(Semantic.hairline, lineWidth: 0.5))
                .help("A Code chat with tasks or to-dos. Its work shows here; it is not a board Team.")
        }
        .lineLimit(1)
    }

    /// The lane's owner, then the item it holds or last finished, then how
    /// far through its list it is.
    private func laneRow(_ lane: ChatTaskThread.Lane) -> some View {
        let working = thread.active && lane.status == "in_progress"
        return HStack(spacing: 8) {
            ChatTasksTaskGlyph(status: lane.status, accent: working ? Semantic.accentOnSurface : nil).frame(width: 14)
            Text(lane.name).font(.system(size: 12, weight: .medium)).foregroundStyle(Semantic.ink)
                .lineLimit(1).frame(width: 58, alignment: .leading)
            Text(lane.title).font(.system(size: 12))
                .foregroundStyle(lane.status == "in_progress" ? Semantic.ink : Semantic.secondaryInk)
                .lineLimit(expanded ? 3 : 1).truncationMode(.tail)
            Spacer(minLength: 4)
            Text("\(lane.done)/\(lane.total)").font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
                .help(lane.progress)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(lane.name), \(ChatTaskStatus.label(lane.status)), \(lane.title), \(lane.progress)")
    }

    private var consequence: String {
        if case .asks(let note) = standing { return note }
        if case .failed(let line) = standing { return line }
        switch thread.state {
        case .running: return "Running in Code · nothing needed from you"
        case .attention: return "Held up · open it to see why"
        case .done: return "Work complete · nothing needed from you"
        case .idle: return "Idle · continue it in Code"
        }
    }

    private var footer: some View {
        let progress = thread.progress
        let date = ChatTasksModel.date(thread.updated)
        let line = date.map { Text(consequence + " · ") + Text($0, style: .relative) + Text(" ago") } ?? Text(consequence)
        return VStack(alignment: .leading, spacing: 6) {
            ChatTasksProgressBar(progress: progress)
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(progress.summary).font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(Semantic.secondaryInk).lineLimit(1).help(progress.legend)
                    line.font(.system(size: 11))
                        .foregroundStyle(call ?? Semantic.secondaryInk).lineLimit(1)
                        .help(date.map { "Last task update or run end: \($0.formatted())" } ?? "")
                }
                Spacer(minLength: 8)
                ChatTasksOpenInCode(name: thread.title, action: open)
            }
        }
    }
}

/// Cards in even columns, each going to the shortest column so far: the
/// board's Teams, and the lanes of a Team opened out.
private struct ChatTasksColumns<Item: Identifiable, Content: View>: View {
    var items: [Item]
    var columns: Int
    var gap: CGFloat
    var weight: (Item) -> CGFloat
    @ViewBuilder var content: (Item) -> Content

    var body: some View {
        HStack(alignment: .top, spacing: gap) {
            ForEach(Array(split().enumerated()), id: \.offset) { _, column in
                VStack(spacing: gap) { ForEach(column) { content($0) } }
                    .frame(maxWidth: .infinity, alignment: .top)
            }
        }
    }

    private func split() -> [[Item]] {
        var out = Array(repeating: [Item](), count: max(1, columns))
        var heights = Array(repeating: CGFloat(0), count: out.count)
        for item in items {
            let index = heights.indices.min { heights[$0] < heights[$1] } ?? 0
            out[index].append(item)
            heights[index] += weight(item)
        }
        return out
    }
}

/// A Team on the board: its marks, name and state; the folders it works in
/// and its approval mode; each member with the task in hand; what is left
/// unassigned; the approval it waits on; and the way to its Code thread.
private struct ChatTasksTeamCard: View {
    var team: ChatTasksTeam
    var tasks: [ChatTaskItem]
    var routes: [ChatRoute]
    var model: ChatTasksModel?
    /// Folders the section above already names.
    var hiding: Set<String> = []
    var expand: () -> Void
    /// A to-do is being dragged over this card.
    @State private var targeted = false

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: HubTheme.Radius.panel, style: .continuous) }
    private var unassigned: [ChatTaskItem] { tasks.filter { $0.owner.isEmpty && $0.status != "completed" } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ChatTasksStack(team: team, routes: routes, size: 20)
                    Text(team.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Semantic.ink).lineLimit(1)
                    Spacer(minLength: 6)
                    if team.needsUser {
                        ChatTasksNeedsYou(state: team.state)
                    }
                    ChatTasksStateChip(team: team, tasks: tasks, routes: routes)
                }
                ChatTasksPlace(team: team, limit: 2, hiding: hiding)
            }
            VStack(alignment: .leading, spacing: 7) {
                ForEach(team.seats) { memberRow($0) }
            }
            if !unassigned.isEmpty { unassignedRows }
            if team.state == .failed, !team.failure.isEmpty, !team.seats.contains(where: { $0.status == "error" && !$0.failure.isEmpty }) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9.5)).foregroundStyle(Semantic.approvalYolo)
                    Text(team.failure).font(.system(size: 12)).foregroundStyle(Semantic.approvalYolo).lineLimit(2)
                }
                .help(team.failure)
            }
            if team.state == .needsApproval, let approval = team.approval {
                Rectangle().fill(Semantic.hairline).frame(height: 1)
                ChatTasksApprovalWell(approval: approval, seat: team.seats.first { $0.id == team.approvalSeat }, routes: routes,
                                      answer: { allow in model?.answer(approval, team: team.id, allow: allow) })
            }
            if team.state == .waiting, !team.waitReason.isEmpty {
                Text(team.waitReason).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .padding(14)
        .background(shape.fill(Semantic.cardFill))
        .overlay(shape.strokeBorder(team.state == .needsApproval ? Semantic.approvalManual.opacity(0.45) : Semantic.hairline,
                                    lineWidth: team.state == .needsApproval ? 1 : 0.5))
        .overlay { if targeted { shape.strokeBorder(Semantic.ink.opacity(0.55), lineWidth: 1.5).allowsHitTesting(false) } }
        .contentShape(shape)
        .onTapGesture(perform: expand)
        // A to-do dropped here is given to this Team, unassigned.
        .onDrop(of: [.chatTeamTask], isTargeted: $targeted) { providers in
            ChatTasksDrag.receive(providers) { source, task in
                if source.isEmpty { model?.give(task, to: team.id) }
            }
        }
        .contextMenu { ChatTasksTeamMenu(team: team, model: model, expand: expand) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(team.name)
        .accessibilityAction(named: Text("Open the Team")) { expand() }
        .accessibilityHint("Drop a to-do here to give it to this Team.")
    }

    /// The member, then the task it holds, or why it stopped, or what it
    /// last finished; then how many more it has queued.
    private func memberRow(_ seat: ChatTasksTeam.Seat) -> some View {
        let route = routes.first { $0.id == seat.choice }
        let held = tasks.filter { $0.owner == seat.id && $0.status != "completed" }
        let current = held.first { $0.status == "in_progress" } ?? held.first { $0.status == "blocked" || $0.status == "paused" } ?? held.first
        let finished = tasks.filter { $0.owner == seat.id && $0.status == "completed" }.max { $0.updated < $1.updated }
        let more = max(0, held.count - 1)
        let working = seat.status == "working"
        return HStack(spacing: 8) {
            ChatProviderIcon(presentation: route?.presentation, size: 14)
            Text(seat.name).font(.system(size: 12, weight: .medium)).foregroundStyle(Semantic.ink)
                .frame(width: 58, alignment: .leading)
            if seat.status == "error", !seat.failure.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9.5)).foregroundStyle(Semantic.approvalYolo)
                    .frame(width: 12, height: 12)
                Text(seat.failure).font(.system(size: 12)).foregroundStyle(Semantic.approvalYolo).help(seat.failure)
            } else if let current {
                ChatTasksTaskGlyph(status: current.status, accent: working ? route?.accent : nil)
                Text(current.title).font(.system(size: 12))
                    .foregroundStyle(current.status == "in_progress" ? Semantic.ink : Semantic.secondaryInk)
            } else if let finished {
                ChatTasksTaskGlyph(status: finished.status)
                Text(finished.title).font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
            } else {
                Text(working ? seat.nextStep : "No task yet").font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
            }
            Spacer(minLength: 4)
            if more > 0 {
                Text("+\(more)").font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
                    .help("\(more) more queued for \(seat.name)")
            }
        }
        .lineLimit(1).truncationMode(.tail)
        .accessibilityElement(children: .combine)
    }

    private var unassignedRows: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Unassigned · \(unassigned.count)").chatTasksCaption()
            ForEach(unassigned.prefix(2)) { task in
                HStack(spacing: 8) {
                    ChatTasksTaskGlyph(status: task.status).frame(width: 14)
                    Text(task.title).font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
                    Spacer(minLength: 0)
                }
                .lineLimit(1).truncationMode(.tail)
            }
            if unassigned.count > 2 {
                Text("\(unassigned.count - 2) more").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).padding(.leading, 22)
            }
        }
        .padding(.top, 2)
    }

    private var footer: some View {
        let progress = ChatTaskProgress(tasks)
        let consequence = ChatTasksConsequence(team: team, progress: progress)
        return VStack(alignment: .leading, spacing: 6) {
            ChatTasksProgressBar(progress: progress)
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(progress.summary).font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(Semantic.secondaryInk).lineLimit(1).help(progress.legend)
                    Text(consequence.text).font(.system(size: 11))
                        .foregroundStyle(consequence.tone ?? Semantic.secondaryInk).lineLimit(1)
                        .help(consequence.help)
                }
                Spacer(minLength: 8)
                ChatTasksOpenInCode(name: team.name) { model?.open(team.id) }
            }
        }
    }
}

// MARK: - One Team opened out

/// One Team opened out: who it is and where it works, then its task board
/// as lanes, Unassigned first and one per member: the cards Code's
/// inspector stacks in one column, side by side where there is room. A task
/// dragged onto another lane is assigned there, as in the inspector.
private struct ChatTasksTeamBoard: View {
    var team: ChatTasksTeam
    var tasks: [ChatTaskItem]
    var routes: [ChatRoute]
    var model: ChatTasksModel?
    /// The Team's own folders beyond its primary, which it can change here.
    var own: [String] = []
    var newTask: () -> Void = {}
    /// Opens a held task in the task sheet.
    var open: (ChatTaskItem) -> Void = { _ in }
    /// The lane ("" for Unassigned) a task is over mid-drag.
    @State private var dropTarget: String?

    private enum Lane: Identifiable {
        case unassigned
        case member(ChatTasksTeam.Seat)
        var id: String {
            switch self {
            case .unassigned: return ""
            case .member(let seat): return seat.id
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let lanes: [Lane] = [.unassigned] + team.seats.map { .member($0) }
            let columns = max(1, min(lanes.count, Int((proxy.size.width - 40 + 12) / (196 + 12))))
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    identity
                    ChatTasksColumns(items: lanes, columns: columns, gap: 12, weight: weight) { lane in
                        Group {
                            switch lane {
                            case .unassigned: unassignedLane
                            case .member(let seat): memberLane(seat)
                            }
                        }
                        .overlay { dropRing(lane.id) }
                        .onDrop(of: [.chatTeamTask], isTargeted: targeting(lane.id)) { providers in
                            ChatTasksDrag.receive(providers) { source, id in
                                guard source == team.id, let task = tasks.first(where: { $0.id == id }) else { return }
                                model?.assign(task, to: lane.id)
                            }
                        }
                    }
                }
                .padding(20)
            }
        }
    }

    private var identity: some View {
        let done = tasks.filter { $0.status == "completed" }.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ChatTasksStack(team: team, routes: routes, size: 24)
                Text(team.name).font(.system(size: 17, weight: .semibold)).foregroundStyle(Semantic.ink).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                ChatTasksStateChip(team: team, tasks: tasks, routes: routes)
                Spacer(minLength: 12)
                ChatTasksOpenInCode(name: team.name) { model?.open(team.id) }
                Menu { ChatTasksTeamMenu(team: team, model: model, expand: nil) } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12, weight: .medium)).foregroundStyle(Semantic.secondaryInk)
                        .frame(width: 24, height: 22).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More for \(team.name)").help("More for this Team")
            }
            if let worktree = team.taskWorktree {
                let base = worktree.baseBranch.isEmpty ? String(worktree.baseCommit.prefix(8)) : worktree.baseBranch
                Label("\(ChatTasksTeam.folderName(worktree.repository)) · \(worktree.branch) from \(base)", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
                    .help("\(worktree.repository) · \(worktree.baseCommit)")
            }
            HStack(spacing: 10) {
                ChatTasksPlace(team: team, limit: nil, own: own,
                               remove: { folder in model?.setFolders(team: team.id, folders: own.filter { $0 != folder }) })
                if team.workspaces.count < 9 { addFolder }
                Text(team.mode == "task" ? "Task mode" : "One contribution each")
                    .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                Spacer(minLength: 8)
                Text("\(done) of \(tasks.count) done").font(.system(size: 11)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
            }
            .lineLimit(1)
            if team.state == .waiting, !team.waitReason.isEmpty {
                Text(team.waitReason).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
            }
        }
    }

    /// A folder for this Team alone (team_folders); a running Team is
    /// refused by the Host until it stops.
    private var addFolder: some View {
        Button {
            let picker = NSOpenPanel(); picker.canChooseDirectories = true; picker.canChooseFiles = false
            picker.allowsMultipleSelection = true; picker.prompt = "Add"
            picker.message = "Folders this Team works in besides " + ChatTasksTeam.folderName(team.workspaces.first ?? "")
            guard picker.runModal() == .OK else { return }
            let added = picker.urls.map(\.path).filter { !team.workspaces.contains($0) }
            guard !added.isEmpty else { return }
            model?.setFolders(team: team.id, folders: Array((own + added).prefix(8)))
        } label: {
            Image(systemName: "plus").font(.system(size: 10, weight: .medium)).foregroundStyle(Semantic.secondaryInk)
                .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill())
        .help("Add a folder this Team works in").accessibilityLabel("Add a folder")
    }

    private func weight(_ lane: Lane) -> CGFloat {
        switch lane {
        case .unassigned: return 90 + CGFloat(tasks.filter { $0.owner.isEmpty }.count) * 60
        case .member(let seat): return 150 + CGFloat(tasks.filter { $0.owner == seat.id }.count) * 50
        }
    }

    private var unassignedLane: some View {
        let rows = tasks.filter { $0.owner.isEmpty && $0.status != "completed" }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Unassigned · \(rows.count)").font(.system(size: 12, weight: .semibold)).foregroundStyle(Semantic.ink)
                Spacer()
                Button(action: newTask) { Label("Task", systemImage: "plus") }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                    .help("Write a task for this Team")
            }
            .frame(minHeight: 20)
            if rows.isEmpty {
                Text("Nothing waiting.").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
            }
            ForEach(rows) { card($0) }
            Text("Members take these as they finish their own. Drag one onto a member to assign it.")
                .font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .chatSharedCard(fill: Semantic.cardFill, rim: Semantic.hairline)
        .accessibilityElement(children: .contain).accessibilityLabel("Unassigned tasks")
        .accessibilityHint("Drop a task here to unassign it.")
    }

    /// The inspector's member card, with its tasks grouped under it as the
    /// inspector groups them when a member's list is opened.
    private func memberLane(_ seat: ChatTasksTeam.Seat) -> some View {
        let route = routes.first { $0.id == seat.choice }
        let accent = route?.accent ?? Semantic.secondaryInk
        let rows = tasks.filter { $0.owner == seat.id }
        let working = seat.status == "working"
        let identity = [route?.label ?? seat.choice, seat.effort.isEmpty ? "" : ChatSharedEffort.title(seat.effort)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 10) {
            ChatSharedMemberRow(name: seat.name, model: identity, status: seat.status, responsibility: seat.responsibility,
                nextStep: seat.nextStep, failure: seat.failure, waitReason: "", pendingLabel: nil, pending: false, removing: false,
                used: seat.usage, limit: seat.context, canControl: true, stoppedByUser: false, needsInput: false,
                accent: accent, fill: Semantic.cardFill, ink: Semantic.ink, secondary: Semantic.secondaryInk,
                warn: Semantic.contextWarn, critical: Semantic.contextCritical, framed: false,
                control: { start in model?.controlMember(team: team.id, member: seat.id, start: start) }) {
                    ChatProviderIcon(presentation: route?.presentation, size: 16)
                }
            Rectangle().fill(Semantic.hairline).frame(height: 1)
            group("In progress", rows.filter { $0.status == "in_progress" }, accent: working ? accent : nil)
            group("Needs attention", rows.filter { $0.status == "blocked" || $0.status == "paused" }, accent: nil)
            group("Queued", rows.filter { $0.status == "pending" }, accent: nil)
            group("Completed", rows.filter { $0.status == "completed" }, accent: nil)
            if rows.isEmpty {
                Text("No tasks yet").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .chatSharedCard(fill: Semantic.cardFill, rim: Semantic.hairline, working: working ? accent : nil)
        .accessibilityElement(children: .contain).accessibilityLabel(seat.name)
        .accessibilityHint("Drop a task here to assign it to \(seat.name).")
    }

    @ViewBuilder private func group(_ title: String, _ rows: [ChatTaskItem], accent: Color?) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).chatTasksCaption()
                ForEach(rows) { card($0, accent: accent) }
            }
        }
    }

    /// A lane's task: dragged to another lane to assign it; a held one opens
    /// in the task sheet and has the board's own menu.
    private func card(_ task: ChatTaskItem, accent: Color? = nil) -> some View {
        ChatTasksTaskCard(task: task, accent: accent)
            .contentShape(Rectangle())
            .onTapGesture { if task.isHeld { open(task) } }
            .onDrag { ChatTasksDrag.provider(team: team.id, task: task.id) }
            .contextMenu {
                if task.isHeld {
                    Button("Edit…") { open(task) }
                    Button("Send now") { model?.sendNow(team: team.id) }
                    Button("Take back to To do") { model?.takeBack(task) }
                    Divider()
                }
                Menu("Assign to") {
                    ForEach(team.seats) { seat in
                        Button(seat.name) { model?.assign(task, to: seat.id) }.disabled(seat.id == task.owner)
                    }
                    Divider()
                    Button("Unassigned") { model?.assign(task, to: "") }.disabled(task.owner.isEmpty)
                }
                if task.isHeld {
                    Divider()
                    Button("Delete") { model?.delete(task) }
                }
            }
    }

    private func targeting(_ lane: String) -> Binding<Bool> {
        Binding(get: { dropTarget == lane }, set: { over in
            if over { dropTarget = lane } else if dropTarget == lane { dropTarget = nil }
        })
    }

    /// Without this a refused drop and a missing feature look the same.
    @ViewBuilder private func dropRing(_ lane: String) -> some View {
        if dropTarget == lane {
            RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Semantic.ink.opacity(0.55), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
    }
}

/// A Team's menu, on its card and beside its name opened out.
private struct ChatTasksTeamMenu: View {
    var team: ChatTasksTeam
    var model: ChatTasksModel?
    /// Opens the Team on the board; nil where it already is.
    var expand: (() -> Void)?

    var body: some View {
        if let expand { Button("Open the Team", action: expand) }
        Button("Open in Code") { model?.open(team.id) }
        if team.held > 0 {
            Button(team.held == 1 ? "Send the waiting task now" : "Send the \(team.held) waiting tasks now") { model?.sendNow(team: team.id) }
        }
        Divider()
        Button("Remove from board") { model?.removeFromBoard(team.id) }
    }
}

/// A task on a lane: its state, title, the start of its description and
/// what goes with it. Blocked and paused tasks take the red rim, as the
/// inspector's chips do. A finished task needs nothing, so it keeps to one
/// quiet line and only its check is green. A task given from the board and
/// not yet posted says that it waits for the Team.
private struct ChatTasksTaskCard: View {
    var task: ChatTaskItem
    var accent: Color?

    var body: some View {
        let done = task.status == "completed"
        let tone = done ? nil : ChatTaskStatus.tone(task.status)
        let shape = RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                ChatTasksTaskGlyph(status: task.status, accent: accent).padding(.top, 1.5)
                Text(task.title).font(.system(size: 12, weight: done ? .regular : .medium))
                    .foregroundStyle(done ? Semantic.secondaryInk : Semantic.ink)
                    .lineLimit(done ? 1 : 3).fixedSize(horizontal: false, vertical: !done)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !done, !task.detail.isEmpty {
                Text(task.detail).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true).padding(.leading, 18)
            }
            if !done, !task.references.isEmpty {
                ChatTaskMeta(task: task, showsAge: false).padding(.leading, 18)
            }
            if task.isHeld {
                Text("Waiting for this Team").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).padding(.leading, 18)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, done ? 5 : 7)
        .background {
            shape.fill(done ? Color.clear : Semantic.raisedSurface)
            if let tone { shape.fill(tone.opacity(0.10)) }
        }
        .overlay(shape.strokeBorder(tone?.opacity(0.55) ?? Semantic.secondaryInk.opacity(done ? 0.12 : 0.2), lineWidth: 0.5))
        .help(ChatTaskStatus.label(task.status) + (task.isHeld ? " · waiting for this Team" : "") + " · drag to reassign")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(task.title + ", " + ChatTaskStatus.label(task.status) + (task.isHeld ? ", waiting for this Team" : ""))
    }
}

/// The board's archive: tasks its Teams finished, newest first, kept by the
/// Host after the chats themselves drop old completions.
private struct ChatTasksArchive: View {
    var rows: [ChatArchivedTask]
    var places: ChatTasksPlaces
    var loading: Bool
    var routes: [ChatRoute]
    var clear: () -> Void
    @State private var confirming = false

    /// The rows by project, in the board's order; one unnamed group from a
    /// Host that does not say where a task was done.
    private var groups: [(name: String?, rows: [ChatArchivedTask])] {
        guard rows.contains(where: { $0.place != nil }) else { return rows.isEmpty ? [] : [(nil, rows)] }
        let found = Dictionary(grouping: rows) { $0.place.map(places.resolve) ?? ChatTasksPlaces.noFolder }
        let listed = Set(places.order.map(\.id))
        var seen = Set<String>()
        let unlisted = rows.map { $0.place.map(places.resolve) ?? ChatTasksPlaces.noFolder }.filter { !listed.contains($0) && seen.insert($0).inserted }
        return places.inOrder(unlisted).compactMap { place in found[place.id].map { (place.name, $0) } }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(rows.isEmpty ? (loading ? "Loading…" : "Nothing finished yet.")
                         : rows.count == 1 ? "1 finished task" : "\(rows.count) finished tasks")
                        .font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
                    Spacer()
                    if !rows.isEmpty {
                        Button("Clear…") { confirming = true }.buttonStyle(ChatButtonStyle())
                            .help("Empty the archive. The Teams' own task boards keep what they have.")
                    }
                }
                ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                    if let name = group.name {
                        HStack(spacing: 8) {
                            Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Semantic.ink)
                            Text("\(group.rows.count)").font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
                        }
                        .lineLimit(1).padding(.top, index == 0 ? 2 : 12)
                        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                    }
                    ForEach(group.rows) { row in
                        HStack(alignment: .top, spacing: 8) {
                            ChatTasksTaskGlyph(status: "completed").padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Semantic.ink)
                                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                                if !row.detail.isEmpty {
                                    Text(row.detail).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                                }
                                Text([row.team, row.ownerName, row.completedAt.map { ChatRailTime.short($0) } ?? ""]
                                        .filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.cardFill))
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(20).frame(maxWidth: .infinity, alignment: .top)
        }
        .confirmationDialog("Clear the archive?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Clear", role: .destructive, action: clear)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Finished tasks leave this list. The Teams and their chats are untouched.")
        }
    }
}

// MARK: - Pieces shared by the board, a Team and the sheets

/// The board's section label: small, tracked capitals in the quiet ink.
extension View {
    func chatTasksCaption() -> some View {
        font(.system(size: 10, weight: .semibold)).tracking(0.7).textCase(.uppercase)
            .foregroundStyle(Semantic.secondaryInk)
    }
}

/// The board's key: each status's glyph with its word, drawn with the same
/// glyphs the cards and rows use, so the shapes read without colour.
private struct ChatTasksKey: View {
    private struct Item: Identifiable {
        var id: String
        var label: String
    }
    private let items = [Item(id: "completed", label: "Done"), Item(id: "in_progress", label: "In progress"),
                         Item(id: "blocked", label: "Blocked or paused"), Item(id: "pending", label: "Waiting")]

    var body: some View {
        HStack(spacing: 14) {
            ForEach(items) { item in
                HStack(spacing: 5) {
                    ChatTasksTaskGlyph(status: item.id, accent: Semantic.approvalManual)
                    Text(item.label)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Key: done, in progress, blocked or paused, waiting")
    }
}

/// How a Team's seats split between writers and reviewers. A seat's
/// responsibility is free text, so a seat counts as a reviewer when its line
/// opens with a review word and as a writer otherwise: a reading, not a setting.
enum ChatTasksRoles {
    private static let reviewWords: Set<String> = ["review", "reviews", "reviewer", "reviewers", "reviewing", "audit", "auditor", "qa", "verify"]

    static func counts(_ seats: [ChatTasksTeam.Seat]) -> (writers: Int, reviewers: Int) {
        var writers = 0, reviewers = 0
        for seat in seats {
            let first = seat.responsibility.lowercased().split(whereSeparator: { !$0.isLetter }).first.map(String.init) ?? ""
            if reviewWords.contains(first) { reviewers += 1 } else { writers += 1 }
        }
        return (writers, reviewers)
    }

    static func label(_ seats: [ChatTasksTeam.Seat]) -> String {
        let (writers, reviewers) = counts(seats)
        return "\(writers) writer\(writers == 1 ? "" : "s") · \(reviewers) reviewer\(reviewers == 1 ? "" : "s")"
    }
}

/// The Team's roles in one quiet capsule, shown when it has more than one seat.
private struct ChatTasksRolesChip: View {
    var seats: [ChatTasksTeam.Seat]

    var body: some View {
        Text(ChatTasksRoles.label(seats)).font(.system(size: 10.5)).monospacedDigit()
            .foregroundStyle(Semantic.secondaryInk).lineLimit(1).fixedSize()
            .padding(.horizontal, 7).frame(height: 18)
            .overlay(Capsule().strokeBorder(Semantic.hairline, lineWidth: 0.5))
            .help("Writers and reviewers, read from each member's responsibility")
            .accessibilityLabel("Roles: " + ChatTasksRoles.label(seats))
    }
}

/// How a Team's tasks stand, as the parts of one whole: finished, in hand,
/// held up, and still waiting to be taken. This is the count behind the
/// card's progress strip, in the board's own status words.
struct ChatTaskProgress: Equatable {
    var done = 0
    var active = 0
    var stuck = 0
    var waiting = 0

    init(_ tasks: [ChatTaskItem]) {
        for task in tasks {
            switch task.status {
            case "completed": done += 1
            case "in_progress": active += 1
            case "blocked", "paused": stuck += 1
            default: waiting += 1
            }
        }
    }

    var total: Int { done + active + stuck + waiting }

    /// The parts that draw, in the order the work moves: done, in hand, held
    /// up, waiting. The order is fixed so every card reads the same way.
    var parts: [(count: Int, tone: Color)] {
        [(done, ChatSharedPatchText.added), (active, Semantic.approvalManual),
         (stuck, ChatSharedPatchText.removed), (waiting, Semantic.secondaryInk.opacity(0.28))]
            .filter { $0.count > 0 }
    }

    /// "3 of 7 done · 1 waiting", then the held tasks the board has not sent.
    var summary: String {
        guard total > 0 else { return "No tasks yet" }
        var words = ["\(done) of \(total) done"]
        if active > 0 { words.append("\(active) in progress") }
        if stuck > 0 { words.append("\(stuck) need\(stuck == 1 ? "s" : "") attention") }
        if waiting > 0 { words.append("\(waiting) waiting") }
        return words.joined(separator: " · ")
    }

    /// What each colour of the strip means, for the summary's tooltip.
    var legend: String {
        // Named parts rather than the drawn ones, so two equal counts still
        // keep their own meanings.
        [(done, "done"), (active, "in progress"), (stuck, "blocked or paused"), (waiting, "waiting")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }
}

extension ChatTaskThread {
    /// The lanes as one strip, in the board's parts: what each lane finished,
    /// the item it holds (in hand or held up), and the rest still waiting.
    var progress: ChatTaskProgress {
        var out = ChatTaskProgress([])
        for lane in lanes {
            let left = max(0, lane.total - lane.done)
            out.done += min(lane.done, lane.total)
            guard left > 0 else { continue }
            switch lane.status {
            case "in_progress": out.active += 1; out.waiting += left - 1
            case "blocked", "paused": out.stuck += 1; out.waiting += left - 1
            default: out.waiting += left
            }
        }
        return out
    }
}

/// The Team's progress as one thin strip: a segment per part, in the order
/// the work moves (done, in hand, held up, waiting). An empty Team draws a
/// quiet track, so every card keeps the same shape.
struct ChatTasksProgressBar: View {
    var progress: ChatTaskProgress

    var body: some View {
        // Each part as a share of the row's width. The last part takes what
        // is left, so rounding never leaves a gap or spills past the track.
        let parts = progress.parts
        let total = max(1, progress.total)
        return GeometryReader { proxy in
            let used = parts.dropLast().reduce(CGFloat(0)) { $0 + (proxy.size.width * CGFloat($1.count) / CGFloat(total)).rounded(.down) }
            HStack(spacing: 0) {
                ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                    Rectangle().fill(part.tone)
                        .frame(width: index == parts.count - 1 ? max(0, proxy.size.width - used)
                                                        : (proxy.size.width * CGFloat(part.count) / CGFloat(total)).rounded(.down))
                }
            }
        }
        .frame(height: 4)
        .background(Semantic.secondaryInk.opacity(0.12))
        .clipShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(progress.summary)
    }
}

/// "Needs you" on a card that waits on the user: the word in the approval
/// blue, so it reads at a glance before the card is opened. It says only that
/// the Team waits on the user; the chip beside it names the state.
private struct ChatTasksNeedsYou: View {
    var state: ChatTasksTeam.State

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "hand.raised.fill").font(.system(size: 8.5))
            Text("Needs you").font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(state == .failed ? Semantic.approvalYolo : Semantic.approvalManual)
        .lineLimit(1).fixedSize().padding(.horizontal, 7).frame(height: 18)
        .background(Capsule().fill((state == .failed ? Semantic.approvalYolo : Semantic.approvalManual).opacity(0.14)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state == .failed ? "Needs you: this Team failed" : "Needs you")
    }
}

/// What happens next for a Team, and whether the user has a part in it: the
/// one line each card ends on. It leads with the state the user must act on,
/// and otherwise says the Team is getting on with it, how long ago it moved,
/// and what it still holds. `tone` is nil for a line that needs no emphasis.
private struct ChatTasksConsequence {
    var team: ChatTasksTeam
    var progress: ChatTaskProgress

    /// Tasks given from the board and not yet posted.
    private var held: String { team.held > 0 ? " · \(team.held) to send" : "" }

    var text: String {
        switch team.state {
        case .needsApproval:
            return "Waiting for your approval" + held
        case .failed:
            return "Stopped. Open it to see why" + held
        case .working:
            return "Nothing needed from you · \(progress.active) in hand" + held
        case .waiting:
            return team.waitReason.isEmpty ? "Starts when a slot frees" : "Queued: " + team.waitReason
        case .idle:
            if progress.total == 0 || progress.done == progress.total { return "Nothing needed from you" }
            return "Ready for its next task · nothing needed from you"
        }
    }

    /// The help that qualifies the line: why a queued Team waits, or where a
    /// held task goes.
    var help: String {
        if team.state == .waiting, !team.waitReason.isEmpty { return team.waitReason }
        if team.held > 0 { return "Given from the board; posted to the Team when its run ends, or now from the menu." }
        return "Last moved " + ChatRailTime.short(team.updated) + " ago"
    }

    /// Red for a Team that stopped on an error, so it is the one line on the
    /// board that reads as urgent; the rest stay quiet.
    var tone: Color? { team.state == .failed ? Semantic.approvalYolo : nil }
}

/// One plate per Team seat in roster order, with an accent rim while it works.
struct ChatTasksStack: View {
    var team: ChatTasksTeam
    var routes: [ChatRoute]
    var size: CGFloat = 20

    var body: some View {
        let seats = team.seats
        ChatSharedRosterStack(count: seats.count, size: size, fill: Semantic.composerFill, rim: Semantic.composerRim,
                              secondary: Semantic.secondaryInk,
                              working: { index in seats[index].status == "working" ? route(seats[index].choice)?.accent : nil }) { index in
            ChatProviderIcon(presentation: route(seats[index].choice)?.presentation, size: (size * 0.65).rounded())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(seats.count == 1 ? "One agent, " + seats[0].name
                            : "\(seats.count) members: " + seats.map(\.name).joined(separator: ", "))
    }

    private func route(_ choice: String) -> ChatRoute? { routes.first { $0.id == choice } }
}

/// The Team's one state, in the capsule the inspector gives a member:
/// working in the first working member's accent, waiting on the user in the
/// approval blue, failed in red, queued and idle quietly.
private struct ChatTasksStateChip: View {
    var team: ChatTasksTeam
    var tasks: [ChatTaskItem]
    var routes: [ChatRoute]

    var body: some View {
        switch team.state {
        case .working:
            let seat = team.seats.first { $0.status == "working" }
            let accent = seat.flatMap { seat in routes.first { $0.id == seat.choice }?.accent }
            chip("Working", .spinner, accent ?? Semantic.secondaryInk)
        case .needsApproval:
            chip("Needs approval", .hand, Semantic.approvalManual)
        case .failed:
            chip("Failed", .warning, Semantic.approvalYolo)
        case .waiting:
            chip("Queued", .none, nil, quiet: true)
                .help(team.waitReason.isEmpty ? "Waiting for a free slot." : team.waitReason)
        case .idle:
            let done = !tasks.isEmpty && tasks.allSatisfy { $0.status == "completed" }
            chip(done ? "Done" : "Idle", done ? .check : .none, done ? ChatSharedPatchText.added : nil, quiet: true)
        }
    }

    private func chip(_ label: String, _ mark: ChatSharedStatusChip.Mark, _ tone: Color?, quiet: Bool = false) -> ChatSharedStatusChip {
        ChatSharedStatusChip(label: label, mark: mark, tone: tone, quiet: quiet, ink: Semantic.ink, secondary: Semantic.secondaryInk)
    }
}

/// Where a Team works and how much it may do unasked: a chip per folder, the
/// primary first, then the approval mode as the composer shows it.
private struct ChatTasksPlace: View {
    var team: ChatTasksTeam
    /// How many folders to show before "+N"; nil shows them all.
    var limit: Int?
    /// The Team's own folders, which `remove` can take away (team_folders).
    var own: [String] = []
    var remove: ((String) -> Void)?
    /// Folders already named above it. A card in a worktree names its branch
    /// instead: the checkout's folder is only the task's id.
    var hiding: Set<String> = []

    var body: some View {
        let branch = limit == nil ? nil : team.taskWorktree?.branch
        let folders = Array(team.workspaces.enumerated()).filter { !hiding.contains($0.element) && (branch == nil || $0.offset > 0) }
        let shown = limit.map { Array(folders.prefix($0)) } ?? folders
        HStack(spacing: 6) {
            if let branch {
                Label(branch, systemImage: "arrow.triangle.branch").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                    .lineLimit(1).truncationMode(.middle).help("Works in its own worktree, on " + branch)
            }
            ForEach(shown, id: \.offset) { index, folder in
                if let remove, index > 0, own.contains(folder) {
                    ChatTasksFolderChip(path: folder, primary: false)
                        .contextMenu { Button("Remove from this Team") { remove(folder) } }
                        .accessibilityAction(named: Text("Remove from this Team")) { remove(folder) }
                } else {
                    ChatTasksFolderChip(path: folder, primary: index == 0)
                }
            }
            if folders.count > shown.count {
                Text("+\(folders.count - shown.count)").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
            }
            if limit != nil, branch != nil || !shown.isEmpty { Spacer(minLength: 6) }
            if team.seats.count > 1 { ChatTasksRolesChip(seats: team.seats) }
            ChatTasksApprovalLabel(mode: team.approvalMode).padding(.leading, limit == nil ? 4 : 0)
        }
    }
}

/// A folder a Team works in.
struct ChatTasksFolderChip: View {
    var path: String
    var primary = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "folder").font(.system(size: 9.5))
            Text(ChatTasksTeam.folderName(path)).font(.system(size: 11)).lineLimit(1)
        }
        .foregroundStyle(Semantic.secondaryInk)
        .padding(.horizontal, 6).frame(height: 20)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Semantic.raisedSurface))
        .help(primary ? path + " · tools start here" : path)
        .accessibilityLabel((primary ? "Primary folder " : "Folder ") + ChatTasksTeam.folderName(path))
    }
}

/// The approval mode as the composer's pill shows it, its colour on the dot.
/// Every card carries one, so the word stays quiet unless it is YOLO.
struct ChatTasksApprovalLabel: View {
    var mode: String
    static let modes = [("manual", "Manual"), ("accept_edits", "Accept Edits"), ("yolo", "YOLO")]

    static func title(_ mode: String) -> String { modes.first { $0.0 == mode }?.1 ?? "Manual" }

    var body: some View {
        let accent = ChatApprovalAccent.color(mode)
        HStack(spacing: 5) {
            Circle().fill(accent).frame(width: 6, height: 6)
            Text(Self.title(mode)).font(.system(size: 11)).foregroundStyle(mode == "yolo" ? accent : Semantic.secondaryInk)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore).accessibilityLabel("Approval mode: " + Self.title(mode))
    }
}

/// A task's state mark. The inspector's glyph, in the member's accent while
/// that member works on it.
private struct ChatTasksTaskGlyph: View {
    var status: String
    var accent: Color?

    var body: some View {
        Image(systemName: ChatTaskStatus.symbol(status)).font(.system(size: 10))
            .foregroundStyle(ChatTaskStatus.tone(status) ?? (status == "in_progress" ? accent : nil) ?? Semantic.secondaryInk)
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)
    }
}

/// The way from the board to the thread where a Team works.
private struct ChatTasksOpenInCode: View {
    var name: String
    var action: () -> Void = {}
    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text("Open in Code")
                Image(systemName: "arrow.up.right").font(.system(size: 8.5, weight: .semibold))
            }
            .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
            .padding(.horizontal, 6).frame(height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill())
        .help("Open \(name)'s thread in Code").accessibilityLabel("Open \(name) in Code")
    }
}

/// The approval a Team waits on, as Code's docked card puts it: who asks
/// and where, the action in a code well, and the same two answers. The card's
/// chip already says an approval is needed, so this says what it is.
private struct ChatTasksApprovalWell: View {
    var approval: ChatApproval
    var seat: ChatTasksTeam.Seat?
    var routes: [ChatRoute]
    /// The same answer Code's docked card sends, for this Team's chat.
    var answer: (Bool) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let seat {
                    ChatProviderIcon(presentation: routes.first { $0.id == seat.choice }?.presentation, size: 13)
                    Text(seat.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(Semantic.ink)
                }
                Text(approval.heading).font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
                Spacer(minLength: 0)
            }
            .lineLimit(1)
            Text(approval.command).font(.system(size: 11, design: .monospaced)).foregroundStyle(Semantic.ink)
                .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.raisedSurface))
                .help(approval.summary)
            HStack(spacing: 8) {
                Spacer(minLength: 8)
                Button("Deny") { answer(false) }.buttonStyle(ChatButtonStyle()).accessibilityLabel("Deny")
                Button("Allow once") { answer(true) }.buttonStyle(ChatButtonStyle(primary: true)).accessibilityLabel("Allow once")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Approval needed: \(approval.summary)")
    }
}

extension ChatApproval {
    /// The summary without the "Team · Name: " the Host puts before a
    /// member's: the card already says whose it is.
    private var said: String {
        guard let memberName, summary.hasPrefix("Team · " + memberName + ": ") else { return summary }
        return String(summary.dropFirst(("Team · " + memberName + ": ").count))
    }

    /// "asks to run in Provider Hub" for a command; the summary's own first
    /// line for anything else.
    var heading: String {
        let first = said.components(separatedBy: "\n")[0]
        if first.hasPrefix("Run in ") { return "asks to run in " + ChatTasksTeam.folderName(workspace) }
        return "asks: " + first.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    }

    /// The action without the "Run in <folder>:" line the heading already says.
    var command: String {
        let lines = said.components(separatedBy: "\n")
        guard lines.count > 1, lines[0].hasPrefix("Run in ") else { return said }
        return lines.dropFirst().joined(separator: "\n")
    }
}
