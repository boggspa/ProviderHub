import Foundation

// The Tasks board over the companion protocol (Tasks plan 15.7): the global
// `tasks` panel, the chat-bound `teamTasks` panel, and the `chat.control`
// commands both companions send. The iOS companion and Provider Hub Remote
// share this model; it stays on Foundation with the macOS 11 floor.
//
// Every value decodes leniently from `RemoteValue`: a missing key reads as its
// default ("" / 0 / false / [] / nil), so a row the Mac shortened to fit its
// frame still decodes. Times are whole epoch seconds. No reference ever
// carries a Mac path.

/// The first `extensionVersion` whose Mac serves the Tasks board.
public let companionTasksExtension = 7
/// The first whose board clears its archive and takes a Team's own folders
/// away for a companion, and whose `remote_create` takes the sent chat's setup.
public let companionBoardEditsExtension = 10

/// A Mac folder as `remote_options` sends it.
public struct RemoteFolder: Equatable, Hashable, Identifiable {
    public var path: String
    public var name: String
    /// One of a board Team's own folders, past its primary (extension 10):
    /// the ones `RemoteTasksCommand.teamFolders` can take away.
    public var own: Bool
    public var id: String { path }
    public init(path: String, name: String, own: Bool = false) { self.path = path; self.name = name; self.own = own }
    /// Nil for `null`, a missing value or an empty path.
    public init?(_ value: RemoteValue) {
        guard !value["path"].text.isEmpty else { return nil }
        path = value["path"].text
        name = value["name"].text.isEmpty ? (value["path"].text as NSString).lastPathComponent : value["name"].text
        own = value["own"].flag
    }
}

/// A screenshot, file or link on a task. Files carry `size`, links `url`.
public struct RemoteTaskReference: Equatable, Hashable, Identifiable {
    public var id: String
    /// `image`, `file` or `link`.
    public var kind: String
    public var name: String
    public var size: Int?
    public var url: String?
    public init(_ value: RemoteValue) {
        id = value["id"].text; kind = value["kind"].text.isEmpty ? "file" : value["kind"].text
        name = value["name"].text; size = value["size"].optionalInt
        url = value["url"].text.isEmpty ? nil : value["url"].text
    }
    public var isLink: Bool { kind == "link" }
}

/// An Inbox task, or a row of a Team's task list (the board's or the
/// inspector's: one shape serves both). Fields a panel does not send keep
/// their defaults: Inbox tasks have no owner or status; board rows have no
/// detail, references, pins or times.
public struct RemoteTaskItem: Equatable, Identifiable {
    public var id: String
    public var title: String
    public var detail: String
    public var references: [RemoteTaskReference]
    /// Inbox only: the folder the task is about.
    public var workspace: RemoteFolder?
    /// Team rows: the member's ID, "" when unassigned.
    public var owner: String
    public var ownerName: String
    /// Team rows: `pending`, `in_progress`, `blocked`, `paused`, `completed`.
    public var status: String
    /// Team rows: `user` (given from the board or added by the user), `member`, or nil.
    public var source: String?
    /// Team rows given from the board: `held` (not yet posted) or `sent`; nil otherwise.
    public var delivery: String?
    /// teamTasks rows: how many pins the task holds.
    public var pins: Int
    /// teamTasks rows: the pins themselves, as room allows (at most 12), so a
    /// companion can unpin one with `RemoteTasksCommand.unpin`.
    public var pinned: [RemoteTaskPin]
    /// Epoch seconds; nil when the Mac did not send one.
    public var updated: Double?
    public var completedAt: Double?

    public init(_ value: RemoteValue) {
        id = value["id"].text; title = value["title"].text; detail = value["detail"].text
        references = value["references"].rows.map(RemoteTaskReference.init)
        workspace = RemoteFolder(value["workspace"])
        owner = value["owner"].text; ownerName = value["ownerName"].text
        status = value["status"].text.isEmpty ? "pending" : value["status"].text
        source = value["source"].text.isEmpty ? nil : value["source"].text
        delivery = value["delivery"].text.isEmpty ? nil : value["delivery"].text
        pins = value["pins"].int
        pinned = value["pinned"].rows.map(RemoteTaskPin.init)
        updated = RemoteTaskItem.seconds(value["updated"]); completedAt = RemoteTaskItem.seconds(value["completedAt"])
    }

    static func seconds(_ value: RemoteValue) -> Double? {
        if case .number(let number) = value, number.isFinite { return number }
        return nil
    }

    /// Given from the board and not yet posted: it can still be edited, taken back or deleted.
    public var isHeld: Bool { delivery == "held" }
    public var isSent: Bool { delivery == "sent" }
    public var isOpen: Bool { status != "completed" }
    /// `expectedUpdated` for `task_update`: the whole seconds the panel sent.
    public var expectedUpdated: Int? { updated.map { Int($0) } }
}

/// A pin on a Team task (chat_todos): a link to a to-do, Blackboard post or
/// file, or a transcript entry, with the label it had when pinned.
public struct RemoteTaskPin: Equatable, Identifiable {
    public var id: String
    /// `todo`, `post`, `file` or `entry`.
    public var kind: String
    public var label: String
    public init(_ value: RemoteValue) { id = value["id"].text; kind = value["kind"].text; label = value["label"].text }
}

/// A Team member as the board shows it.
public struct RemoteBoardSeat: Equatable, Identifiable {
    public var id: String
    public var name: String
    /// `route|account`, the catalogue row's ID.
    public var choice: String
    public var route: String
    /// chat_team's member status (`ready`, `working`, `error`, …).
    public var status: String
    /// Why the member failed; "" otherwise (the inspector panel sends none).
    public var failure: String
    /// The start of the member's responsibility, which the card's writers and
    /// reviewers are read from; nil from a Mac before extension 10.
    public var responsibility: String?
    public init(_ value: RemoteValue) {
        id = value["id"].text; name = value["name"].text; choice = value["choice"].text
        route = value["route"].text; status = value["status"].text; failure = value["failure"].text
        if case .string(let text) = value["responsibility"] { responsibility = text }
    }
    public var isWorking: Bool { ["working", "continuing", "waiting"].contains(status) }
}

/// A Team's pending approval, answered with `RemoteTasksCommand.approve`.
public struct RemoteBoardApproval: Equatable, Identifiable {
    public var id: String
    public var summary: String
    public var detail: String
    /// The member who asked, "" when the chat itself asked.
    public var member: String
    public init?(_ value: RemoteValue) {
        guard !value["id"].text.isEmpty else { return nil }
        id = value["id"].text; summary = value["summary"].text; detail = value["detail"].text; member = value["member"].text
    }
}

/// A Team's state on the board, in the board's precedence.
public enum RemoteBoardState: String, CaseIterable {
    case needsApproval, failed, working, queued, idle
    /// Sort order of the board list: needs approval, failed, working, queued, idle.
    public var rank: Int { RemoteBoardState.allCases.firstIndex(of: self) ?? 4 }
    public var label: String {
        switch self {
        case .needsApproval: return "Needs approval"
        case .failed: return "Failed"
        case .working: return "Working"
        case .queued: return "Queued"
        case .idle: return "Idle"
        }
    }
}

/// One Team on the board: a Code chat with a roster.
public struct RemoteBoardTeam: Equatable, Identifiable {
    /// The Team's Code chat ID; `team` in every command.
    public var chat: String
    public var title: String
    public var state: RemoteBoardState
    /// Why a queued Team has not started, word for word from the Mac; "" otherwise.
    public var waitReason: String
    /// Why a failed Team failed; "" otherwise.
    public var failure: String
    /// `manual`, `accept_edits` or `yolo`.
    public var approvalMode: String
    /// The Team's execution mode (`task` or `contribution`).
    public var mode: String
    public var enabled: Bool
    public var busy: Bool
    /// Board tasks given and not yet posted.
    public var held: Int
    /// Primary first.
    public var folders: [RemoteFolder]
    public var members: [RemoteBoardSeat]
    public var approval: RemoteBoardApproval?
    /// `pending`, `in_progress`, `blocked`, `paused`, `completed`, `unassigned`.
    public var counts: [String: Int]
    public var tasks: [RemoteTaskItem]
    public var updated: Double?
    /// The Mac cut this Team's lists to fit its frame; `counts` stays whole.
    public var truncated: Bool
    public var id: String { chat }

    public init(_ value: RemoteValue) {
        chat = value["chat"].text; title = value["title"].text
        state = RemoteBoardState(rawValue: value["state"].text) ?? .idle
        waitReason = value["waitReason"].text; failure = value["failure"].text
        approvalMode = value["approvalMode"].text.isEmpty ? "manual" : value["approvalMode"].text
        mode = value["mode"].text.isEmpty ? "task" : value["mode"].text
        enabled = value["enabled"].flag; busy = value["busy"].flag; held = value["held"].int
        folders = value["folders"].rows.compactMap { RemoteFolder($0) }
        members = value["members"].rows.map(RemoteBoardSeat.init)
        approval = RemoteBoardApproval(value["approval"])
        counts = value["counts"].object.mapValues(\.int)
        tasks = value["tasks"].rows.map(RemoteTaskItem.init)
        updated = RemoteTaskItem.seconds(value["updated"]); truncated = value["truncated"].flag
    }

    /// Open tasks nobody holds yet.
    public var unassigned: [RemoteTaskItem] { tasks.filter { $0.owner.isEmpty && $0.isOpen } }
    /// A member's tasks, open first.
    public func tasks(of member: String) -> [RemoteTaskItem] {
        tasks.filter { $0.owner == member }.sorted { $0.isOpen && !$1.isOpen }
    }
    /// The task a member has in hand: in progress first, then the first open one.
    public func current(of member: String) -> RemoteTaskItem? {
        let mine = tasks.filter { $0.owner == member && $0.isOpen }
        return mine.first { $0.status == "in_progress" } ?? mine.first
    }
    public var heldTasks: [RemoteTaskItem] { tasks.filter(\.isHeld) }
}

/// Read-only work in a chat outside the board's scheduled Teams.
public struct RemoteChatActivity: Equatable, Identifiable {
    public struct Lane: Equatable, Identifiable {
        public enum Kind: String { case tasks, todos }
        public let owner, name, title, status: String
        public let kind: Kind
        public let done, total: Int
        public let updated: Double?
        public var id: String { kind.rawValue + ":" + owner }
        public var progress: String {
            let noun = kind == .tasks ? "task" : "to-do"
            return "\(done) of \(total) \(noun)\(total == 1 ? "" : "s") done"
        }

        init?(_ value: RemoteValue) {
            guard let kind = Kind(rawValue: value["kind"].text) else { return nil }
            self.kind = kind
            owner = value["owner"].text; name = value["name"].text; title = value["title"].text
            status = value["status"].text; done = value["done"].int; total = value["total"].int
            updated = RemoteTaskItem.seconds(value["updated"])
        }
    }

    public let chat, title: String
    public let active, truncated: Bool
    public let updated: Double?
    public let folders: [RemoteFolder]
    public let lanes: [Lane]
    public var id: String { chat }
    public var needsAttention: Bool {
        lanes.contains { $0.done < $0.total && ["paused", "blocked"].contains($0.status) }
    }
    public var stateLabel: String {
        if active { return "Running" }
        if needsAttention { return "Needs attention" }
        return !truncated && lanes.allSatisfy { $0.done >= $0.total } ? "Work complete" : "Idle"
    }

    init?(_ value: RemoteValue) {
        chat = value["chat"].text
        lanes = value["lanes"].rows.compactMap(Lane.init)
        guard !chat.isEmpty, !lanes.isEmpty else { return nil }
        title = value["title"].text; active = value["active"].flag; truncated = value["truncated"].flag
        updated = RemoteTaskItem.seconds(value["updated"])
        folders = value["folders"].rows.compactMap(RemoteFolder.init)
    }
}

/// The global `tasks` panel.
public struct RemoteTasksBoard: Equatable {
    public var version: Int
    /// The optional board limit (1-16); nil is no limit.
    public var limit: Int?
    /// The highest limit the Mac offers.
    public var ceiling: Int
    /// Board Teams running now, as the limit counts them.
    public var running: Int
    /// Finished tasks in the archive.
    public var archived: Int
    /// Newest first.
    public var inbox: [RemoteTaskItem]
    /// The user's board order.
    public var teams: [RemoteBoardTeam]
    public var activity: [RemoteChatActivity]
    /// On a command's answer: its request ID and what it made.
    public var request: String?
    public var created: String?
    /// The Mac cut the Inbox or a Team's lists to fit its frame.
    public var truncated: Bool

    /// Nil for a panel that is not there yet.
    public init?(_ value: RemoteValue) {
        guard case .object = value else { return nil }
        version = value["version"].int; limit = value["limit"].optionalInt
        ceiling = value["ceiling"].optionalInt ?? 16; running = value["running"].int; archived = value["archived"].int
        inbox = value["inbox"].rows.map(RemoteTaskItem.init)
        teams = value["teams"].rows.map(RemoteBoardTeam.init)
        activity = value["activity"].rows.compactMap(RemoteChatActivity.init)
        request = value["request"].text.isEmpty ? nil : value["request"].text
        created = value["created"].text.isEmpty ? nil : value["created"].text
        truncated = value["truncated"].flag
    }

    /// The board list's order: needs approval, failed, working, queued, idle;
    /// the user's order within each.
    public var orderedTeams: [RemoteBoardTeam] {
        teams.enumerated().sorted { ($0.element.state.rank, $0.offset) < ($1.element.state.rank, $1.offset) }.map(\.element)
    }
    public enum Card: Identifiable {
        case team(RemoteBoardTeam), chat(RemoteChatActivity)
        public var id: String {
            switch self { case .team(let team): return team.chat; case .chat(let chat): return chat.id }
        }
        fileprivate var rank: Int {
            switch self {
            case .team(let team): return team.state.rank
            case .chat(let chat):
                if chat.active { return RemoteBoardState.working.rank }
                if chat.needsAttention { return RemoteBoardState.failed.rank }
                return chat.stateLabel == "Work complete" ? 5 : RemoteBoardState.idle.rank
            }
        }
        public var folders: [RemoteFolder] {
            switch self { case .team(let team): return team.folders; case .chat(let chat): return chat.folders }
        }
    }

    public var orderedCards: [Card] {
        let teamIDs = Set(teams.map(\.chat))
        let cards = teams.map(Card.team) + activity.filter { !teamIDs.contains($0.chat) }.map(Card.chat)
        return cards.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element)
    }
    public func team(_ chat: String) -> RemoteBoardTeam? { teams.first { $0.chat == chat } }
    public func thread(_ chat: String) -> RemoteChatActivity? { activity.first { $0.chat == chat } }
    public func contains(chat: String) -> Bool { team(chat) != nil || thread(chat) != nil }
    public var held: Int { teams.reduce(0) { $0 + $1.held } }
    public var queued: Int { teams.filter { $0.state == .queued }.count }
    /// Board Teams waiting on the user.
    public var approvals: [RemoteBoardTeam] { teams.filter { $0.approval != nil } }
    /// Limits the menu offers: nil (No limit), then 1 to `ceiling`.
    public var limitChoices: [Int?] { [nil] + (1...max(1, min(ceiling, 16))).map { Optional($0) } }
}

/// The chat-bound `teamTasks` panel: the selected chat's Team task board, as
/// the inspector shows it.
public struct RemoteTeamTasks: Equatable {
    public var version: Int
    public var enabled: Bool
    /// The chat is a Team on the Tasks board.
    public var onBoard: Bool
    public var held: Int
    public var counts: [String: Int]
    public var members: [RemoteBoardSeat]
    public var tasks: [RemoteTaskItem]
    public var truncated: Bool

    /// Nil for `null` (a chat with no Team) or a missing panel.
    public init?(_ value: RemoteValue) {
        guard case .object = value else { return nil }
        version = value["version"].int; enabled = value["enabled"].flag; onBoard = value["onBoard"].flag
        held = value["held"].int; counts = value["counts"].object.mapValues(\.int)
        members = value["members"].rows.map(RemoteBoardSeat.init)
        tasks = value["tasks"].rows.map(RemoteTaskItem.init)
        truncated = value["truncated"].flag
    }
    public var unassigned: [RemoteTaskItem] { tasks.filter { $0.owner.isEmpty && $0.isOpen } }
    public func tasks(of member: String) -> [RemoteTaskItem] { tasks.filter { $0.owner == member } }
}

/// A finished task, as `remote_tasks_archive` answers.
public struct RemoteArchivedTask: Equatable, Identifiable {
    public var id: String
    /// The Team's chat ID and its title when the task finished.
    public var chat: String
    public var team: String
    public var title: String
    public var detail: String
    public var owner: String
    public var ownerName: String
    public var source: String?
    public var completedAt: Double?
    public init(_ value: RemoteValue) {
        id = value["id"].text; chat = value["chat"].text; team = value["team"].text; title = value["title"].text
        detail = value["detail"].text; owner = value["owner"].text; ownerName = value["ownerName"].text
        source = value["source"].text.isEmpty ? nil : value["source"].text
        completedAt = RemoteTaskItem.seconds(value["completedAt"])
    }
    /// The rows of a `remote_tasks_archive` result.
    public static func rows(_ result: RemoteValue) -> [RemoteArchivedTask] { result["rows"].rows.map(RemoteArchivedTask.init) }
}

/// A link to attach to a new task.
public struct RemoteTaskLink: Equatable, Hashable {
    public var url: String
    public var name: String?
    public init(url: String, name: String? = nil) { self.url = url; self.name = name }
    var value: RemoteValue {
        var row: [String: RemoteValue] = ["url": .string(url)]
        if let name, !name.isEmpty { row["name"] = .string(name) }
        return .object(row)
    }
}

/// The Tasks board's `chat.control` commands (15.7). All but `teamTaskUser`
/// are global: they name no chat, and a Team is the `team` argument. Each
/// answers with `session.ack` (`result` as documented, or `error` with the
/// Mac's own text), and the `tasks` panel follows.
public enum RemoteTasksCommand {
    /// A `chat.control` command; `chat` only for the selected chat's controls.
    public static func control(_ action: String, _ arguments: [String: RemoteValue] = [:], chat: String? = nil,
                               requestId: String = UUID().uuidString) -> RemoteCommand {
        var command = RemoteCommand(method: "chat.control", requestId: requestId, chat: chat)
        command.action = action; command.arguments = arguments
        return command
    }

    /// Subscribe to the board; the `tasks` panel follows. Result `{"version": 1}`.
    public static func subscribe() -> RemoteCommand { control("remote_tasks") }

    /// Stage a task file (8 MiB each, 8 files and 20 MiB per task), as
    /// `remote_upload_begin` but in the Tasks scope. `upload` is 32 lowercase hex.
    public static func uploadBegin(upload: String, name: String, size: Int, sha256: String) -> RemoteCommand {
        control("task_upload_begin", ["upload": .string(upload), "name": .string(name), "size": .number(Double(size)), "sha256": .string(sha256)])
    }
    /// At most 18 KiB of the file, base64, at `offset`.
    public static func uploadChunk(upload: String, offset: Int, data: String) -> RemoteCommand {
        control("task_upload_chunk", ["upload": .string(upload), "offset": .number(Double(offset)), "data": .string(data)])
    }
    public static func uploadFinish(upload: String) -> RemoteCommand { control("task_upload_finish", ["upload": .string(upload)]) }
    public static func uploadDrop(upload: String) -> RemoteCommand { control("task_upload_drop", ["upload": .string(upload)]) }

    /// An Inbox task, or with `team` one given straight to that Team (and
    /// `owner`, a member ID or "" for unassigned). `uploads` are finished upload
    /// handles. Result `{"task": "<id>"}`.
    public static func create(title: String, detail: String = "", workspace: String? = nil, uploads: [String] = [],
                              links: [RemoteTaskLink] = [], team: String? = nil, owner: String = "") -> RemoteCommand {
        var arguments: [String: RemoteValue] = ["title": .string(title), "detail": .string(detail),
                                                "uploads": .array(uploads.map(RemoteValue.string)), "links": .array(links.map(\.value))]
        if let workspace { arguments["workspace"] = .string(workspace) }
        if let team { arguments["team"] = .string(team); arguments["owner"] = .string(owner) }
        return control("task_create", arguments)
    }

    /// Edit an Inbox task, or with `team` a held board task. `expectedUpdated`
    /// is the task's `updated` as the panel sent it; nil fields stay as they
    /// are. References are not edited from a companion. Result `{}`.
    public static func update(task: String, team: String? = nil, expectedUpdated: Int, title: String? = nil,
                              detail: String? = nil, workspace: String? = nil) -> RemoteCommand {
        var arguments: [String: RemoteValue] = ["task": .string(task), "expectedUpdated": .number(Double(expectedUpdated))]
        if let team { arguments["team"] = .string(team) }
        if let title { arguments["title"] = .string(title) }
        if let detail { arguments["detail"] = .string(detail) }
        if let workspace { arguments["workspace"] = .string(workspace) }
        return control("task_update", arguments)
    }

    /// Inbox → a Team, for `owner` (a member ID, "" for unassigned).
    public static func give(task: String, team: String, owner: String = "") -> RemoteCommand {
        control("task_give", ["task": .string(task), "team": .string(team), "owner": .string(owner)])
    }
    /// A held, pending board task back to the Inbox.
    public static func takeBack(task: String, team: String) -> RemoteCommand {
        control("task_take_back", ["task": .string(task), "team": .string(team)])
    }
    /// Delete an Inbox task, or with `team` a held board task.
    public static func delete(task: String, team: String? = nil) -> RemoteCommand {
        var arguments: [String: RemoteValue] = ["task": .string(task)]
        if let team { arguments["team"] = .string(team) }
        return control("task_delete", arguments)
    }
    /// Post every held task of `team` now.
    public static func sendNow(team: String) -> RemoteCommand { control("task_send_now", ["team": .string(team)]) }
    /// Assign a Team task to `owner` ("" unassigns). `expectedOwner` is its owner as shown.
    public static func assign(team: String, task: String, owner: String, expectedOwner: String) -> RemoteCommand {
        control("task_assign", ["team": .string(team), "task": .string(task), "owner": .string(owner), "expectedOwner": .string(expectedOwner)])
    }

    /// A new Team: a Code chat in `folders` (primary first: workspace paths
    /// from `remote_options` or folders the board shows), `approvalMode`
    /// (`manual`, `accept_edits`, `yolo`), and `members` as `configure_team`
    /// takes them (`CompanionRoster.members`). Result `{"chat": "<id>"}`.
    public static func createTeam(name: String, folders: [String], approvalMode: String, members: [RemoteValue],
                                  execution: RemoteValue? = nil) -> RemoteCommand {
        var arguments: [String: RemoteValue] = ["name": .string(name), "folders": .array(folders.map(RemoteValue.string)),
                                                "approvalMode": .string(approvalMode), "members": .array(members)]
        if let execution { arguments["execution"] = execution }
        return control("team_create", arguments)
    }

    /// Put a Code chat on the board (a chat without a Team gets a one-seat Team).
    public static func boardAdd(team: String) -> RemoteCommand { control("board_add", ["team": .string(team)]) }
    /// Take a Team off the board; the chat and its tasks are untouched.
    public static func boardRemove(team: String) -> RemoteCommand { control("board_remove", ["team": .string(team)]) }
    /// The optional limit: nil is no limit, else 1-16.
    public static func boardLimit(_ limit: Int?) -> RemoteCommand {
        control("board_limit", ["limit": limit.map { .number(Double($0)) } ?? .null])
    }
    /// Answer a Team's pending approval from the board. Result `{"allow": bool}`,
    /// with `"duplicate": true` when it was already answered.
    public static func approve(team: String, approval: String, allow: Bool) -> RemoteCommand {
        control("board_approve", ["team": .string(team), "approval": .string(approval), "allow": .bool(allow)])
    }
    /// The archive, newest first. Result `{"rows": [...]}` (`RemoteArchivedTask.rows`).
    public static func archive() -> RemoteCommand { control("remote_tasks_archive") }
    /// Empty the archive (extension 10); the Teams' own task boards keep what they have.
    public static func archiveClear() -> RemoteCommand { control("archive_clear") }
    /// A board Team's own folders past its primary, after one is taken away
    /// (extension 10). The Mac refuses a list that adds a folder, and a running Team.
    public static func teamFolders(team: String, folders: [String]) -> RemoteCommand {
        control("team_folders", ["team": .string(team), "folders": .array(folders.map(RemoteValue.string))])
    }

    /// The selected chat's inspector control: add a task (`title`, `detail`,
    /// `owner`), or change one (`task` + `expectedOwner` with any of `owner`,
    /// `status`, `pin` ({kind, ref}), `unpin`). Needs `chat` to be selected.
    public static func teamTaskUser(chat: String, _ arguments: [String: RemoteValue]) -> RemoteCommand {
        control("team_task_user", arguments, chat: chat)
    }
    /// Add a task to the selected chat's Team board (never posted to the Team).
    public static func addTeamTask(chat: String, title: String, detail: String = "", owner: String = "") -> RemoteCommand {
        var arguments: [String: RemoteValue] = ["title": .string(title), "owner": .string(owner)]
        if !detail.isEmpty { arguments["detail"] = .string(detail) }
        return teamTaskUser(chat: chat, arguments)
    }
    /// Reassign or set the status of a task on the selected chat's Team board.
    public static func changeTeamTask(chat: String, task: RemoteTaskItem, owner: String? = nil, status: String? = nil) -> RemoteCommand {
        var arguments: [String: RemoteValue] = ["task": .string(task.id), "expectedOwner": .string(task.owner),
                                                "owner": .string(owner ?? task.owner)]
        if let status { arguments["status"] = .string(status) }
        return teamTaskUser(chat: chat, arguments)
    }
    /// Remove a pin from a task on the selected chat's Team board (the user may
    /// remove any pin). The pin's id comes from `RemoteTaskItem.pinned`.
    public static func unpin(chat: String, task: RemoteTaskItem, pin: String) -> RemoteCommand {
        teamTaskUser(chat: chat, ["task": .string(task.id), "expectedOwner": .string(task.owner),
                                  "owner": .string(task.owner), "unpin": .string(pin)])
    }
}

extension CompanionStore {
    /// The Mac serves the Tasks board (extension 7 or later).
    public var tasksAvailable: Bool { (controls["extensionVersion"]?.int ?? 0) >= companionTasksExtension }
    /// The global `tasks` panel; nil until the Mac sends it (after `RemoteTasksCommand.subscribe`).
    public var tasksBoard: RemoteTasksBoard? { controls["tasks"].flatMap(RemoteTasksBoard.init) }
    /// The recent-chat list and Tasks panel have independent byte limits. A
    /// board destination may still have a header when it falls outside recents.
    public func chatForCode(_ id: String?) -> RemoteChat? {
        guard let id else { return nil }
        if let recent = chats.first(where: { $0.id == id }) { return recent }
        guard tasksAvailable, let panel = controls["tasks"],
              let row = panel["activity"].rows.first(where: { $0["chat"].text == id })
                ?? panel["teams"].rows.first(where: { $0["chat"].text == id }) else { return nil }
        let bound = selectedID == id
        var chat = RemoteChat(id: id, title: row["title"].text, status: bound ? selectedStatus : "",
                              busy: (bound ? selectedBusy : nil) ?? row["busy"].flag,
                              pendingApproval: !row["approval"]["id"].text.isEmpty)
        chat.active = row["active"].flag || chat.busy
        chat.updated = RemoteTaskItem.seconds(row["updated"])
        chat.workspace = row["folders"].rows.first?["path"].text
        return chat
    }
    /// The selected chat's Team task board; nil for a chat without a Team or before `remote_inspect`.
    public var teamTasks: RemoteTeamTasks? { controls["teamTasks"].flatMap(RemoteTeamTasks.init) }
}
