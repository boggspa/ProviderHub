import AppKit
import Combine
import SwiftUI
import PDFKit

struct ChatSummary: Decodable, Identifiable, Equatable {
    var id: String
    var title: String
    var updated: String
    /// When the user last sent this chat a message (a send, a steer, an
    /// answer): the rail's order. Replies, helpers and Team members move
    /// `updated` but never this. A Host before the field sends none.
    var lastUserMessage: String?
    var route: String
    var account: String
    var workspace: String
    var projectID: String?
    var workspaceSelection: String { projectID ?? workspace }
    var effort: String
    /// "fast" or "ultrafast"; absent means Standard.
    var speed: String?
    var approvalMode: String?
    var scope: String?
    /// Messages banked for a set time, and when the next is due: absent while
    /// none are, and no due time while every one has failed or waits on work (chat_schedule.py).
    var scheduledCount: Int?
    var scheduledNext: Double?
    /// How many banked messages wait on work rather than a time (absent when none).
    var scheduledAfter: Int?
    /// A mid-turn solo model switch waiting for the running tool to finish.
    var pendingChange: ChatPendingSoloChange? = nil
    /// Its questions that wait for the user, by ID. A Host before the field sends none.
    var pendingQuestions: [String]?

    /// The chat's place in lists, and the age its row shows: its user's last
    /// message, else `updated`. One time for both keeps ages in list order.
    var listOrder: String { lastUserMessage ?? updated }

    /// Newest message first, ties by id, so a list never reorders while
    /// only replies and helpers are working.
    static func newestFirst(_ lhs: ChatSummary, _ rhs: ChatSummary) -> Bool {
        lhs.listOrder == rhs.listOrder ? lhs.id < rhs.id : lhs.listOrder > rhs.listOrder
    }
}

struct ChatPendingSoloChange: Decodable, Equatable {
    var choice: String
    var route: String
    var account: String
    var label: String
    var effort: String
    var speed: String
}

struct ChatRoute: Decodable, Identifiable {
    var id: String
    var route: String
    var label: String
    var provider: String
    var account: String
    var accountLabel: String
    var source: String?
    var scope: String
    var efforts: [String]
    /// Speeds beyond Standard this model/account may request.
    var speeds: [ChatRouteSpeed]?
    var context: Int?
    var supportsTools: Bool
    var supportsWebSearch: Bool?
    /// False when the model cannot read images; nil when unknown.
    var vision: Bool?
    var presentation: ProviderPresentation?
    var connectionPresentation: ProviderPresentation?
    var accent: Color { presentation?.color ?? .secondary }
    var connectionID: String { connectionPresentation?.runtimeProvider ?? String(route.split(separator: "/").first ?? "") }
    var connectionLabel: String { connectionPresentation?.displayProvider ?? connectionID.capitalized }
    var connectionAccent: Color { connectionPresentation?.color ?? accent }
}

/// One speed beyond Standard offered for a Chat route ("fast", "ultrafast").
struct ChatRouteSpeed: Decodable, Hashable {
    var id: String
    var label: String
    var detail: String
}

struct ChatQuestionRecord: Decodable, Identifiable {
    struct Option: Decodable, Identifiable { var label: String; var description: String; var id: String { label } }
    struct Item: Decodable, Identifiable {
        var id: String; var header: String; var question: String; var options: [Option]; var multiSelect: Bool
    }
    var id: String; var status: String; var mode: String; var asker: String
    var questions: [Item]; var answers: [String: [String]]
}

struct ChatEntry: Decodable, Identifiable {
    var id: String
    var time: Double?
    var kind: String
    var text: String
    /// Provider-published text displayed separately from the assistant reply.
    var reasoningSummary: String?
    var reasoningSeconds: Double?
    var route: String
    var tool: String?
    var summary: String?
    var detail: String?
    /// False while a tool row is still running. A recorded row carries its
    /// result instead, and a row that never ran has no value here.
    var recorded: Bool?
    var isError: Bool
    var changedFiles: [String]
    var attachments: [ChatAttachment]?
    var agentID: String?
    var agentIDs: [String]?
    var workspace: String?
    var memberID: String?
    var memberName: String?
    var contributionID: String?
    /// The host labels completed model rounds. Missing in older chats and partial replies.
    var presentationRole: String?
    var hasReactions: Bool { reactions?.isEmpty == false }
    var clientRequest: String?
    var textOffset: Int?
    var question: ChatQuestionRecord?
    /// `@Name` tags as the worker resolved and routed them, in UTF-16 units.
    var mentions: [ChatMention]?
    /// Emoji left on this message by Team members or the user, one each.
    var reactions: [ChatReaction]?
    /// When a scheduled message was due; `time` is when it arrived.
    var scheduledFor: Double?
    /// The Tasks board tasks this user message carried: the board posted it
    /// on the user's behalf (chat_tasks.py). Set only by the Host.
    var tasks: [String]?
    var fromTasks: Bool { !(tasks ?? []).isEmpty }
    /// A Panel lane: the dispatch this member row works on (chat_team.panel_dispatch).
    var dispatchID: String?
}

/// A message the Chat Host holds until a set time (docs/chat-host.md,
/// "Scheduled messages"). Waiting and failed ones say why in `reason`.
struct ChatScheduledMessage: Decodable, Identifiable {
    var id: String
    var text: String
    var attachments: [ChatAttachment]
    /// The due time; for a message waiting on work, when it was banked until
    /// the work it waits on is done, then that moment.
    var due: Double
    var state: String
    var reason: String
    var after: ChatScheduleCondition?
    /// Whether it still waits on work rather than a time.
    var waitsOnWork: Bool { after != nil && after?.met == nil }
}

/// What a banked message waits on instead of a time, as the Host words it
/// (chat_schedule.public_after): the running turn, a Team member or a task.
struct ChatScheduleCondition: Decodable, Equatable {
    var kind: String
    var id: String?
    var on: [String]?
    var name: String?
    var label: String
    /// A member's route, for its mark.
    var route: String?
    /// When the condition held; the message goes then.
    var met: Double?
}

/// One thing a message can wait on, with the outcomes the Host accepts for it
/// (chat_schedule.condition), best first.
struct ChatScheduleSubject: Identifiable, Equatable {
    struct Outcome: Equatable, Hashable { var title: String; var on: [String] }
    enum Kind: String { case turn, member, task }
    var kind: Kind
    /// The member or task ID; "turn" for the running turn.
    var id: String
    var name: String
    /// Its status now, to tell members and tasks apart in the menu.
    var detail: String
    var route: String?
    var outcomes: [Outcome]

    static let memberOutcomes = [
        Outcome(title: "finishes", on: ["done"]),
        Outcome(title: "stops for any reason", on: ["done", "failed", "limit", "input"]),
        Outcome(title: "is stopped or fails", on: ["failed"]),
        Outcome(title: "hits its limit", on: ["limit"]),
        Outcome(title: "is stopped, fails or hits its limit", on: ["failed", "limit"]),
        Outcome(title: "needs input", on: ["input"]),
    ]
    static let taskOutcomes = [
        Outcome(title: "is completed", on: ["completed"]),
        Outcome(title: "is completed or blocked", on: ["completed", "blocked"]),
        Outcome(title: "is blocked", on: ["blocked"]),
        Outcome(title: "is paused", on: ["paused"]),
        Outcome(title: "is started", on: ["in_progress"]),
    ]
    /// The task statuses each outcome key stands for, to leave out outcomes a
    /// task has already reached (the Host refuses them).
    private static let taskStatus = ["completed": "completed", "blocked": "blocked", "paused": "paused", "in_progress": "in_progress"]

    /// The running turn, the Team's members and the open tasks, in that order.
    static func list(busy: Bool, team: ChatTeamSnapshot?, tasks: [ChatTeamTask]) -> [ChatScheduleSubject] {
        var out: [ChatScheduleSubject] = []
        let teamOn = team?.enabled == true
        if busy {
            out.append(ChatScheduleSubject(kind: .turn, id: "turn", name: teamOn ? "The Team's run" : "This turn",
                                           detail: "Running", outcomes: [Outcome(title: "ends", on: [])]))
        }
        if let team, teamOn {
            for member in team.members {
                out.append(ChatScheduleSubject(kind: .member, id: member.id, name: member.name, detail: member.statusLabel,
                                               route: member.route, outcomes: memberOutcomes))
            }
            let names = Dictionary(team.members.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            for task in tasks where task.status != "completed" {
                let open = taskOutcomes.filter { !$0.on.contains { taskStatus[$0] == task.status } }
                guard !open.isEmpty else { continue }
                let status = task.status.replacingOccurrences(of: "_", with: " ")
                out.append(ChatScheduleSubject(kind: .task, id: task.id, name: task.title,
                                               detail: status.prefix(1).uppercased() + status.dropFirst() + " · " + (names[task.owner] ?? "Unassigned"),
                                               outcomes: open))
            }
        }
        return out
    }

    /// Who to offer first: a member at work, then one about to be, else the
    /// running turn, else the first member or task.
    static func preferred(_ subjects: [ChatScheduleSubject], team: ChatTeamSnapshot?) -> ChatScheduleSubject? {
        let members = team?.members ?? []
        for statuses in [["working"], ["continuing", "waiting", "queued"]] {
            let ids = Set(members.filter { statuses.contains($0.status) }.map(\.id))
            if let found = subjects.first(where: { $0.kind == .member && ids.contains($0.id) }) { return found }
        }
        return subjects.first
    }

    func wire(_ outcome: Outcome) -> [String: Any] {
        kind == .turn ? ["kind": "turn"] : ["kind": kind.rawValue, "id": id, "on": outcome.on]
    }
}

struct ChatScheduleState {
    /// The bank in delivery order, as the Host last sent it.
    var messages: [ChatScheduledMessage] = []
    /// The latest command and its refusal, if any.
    var request: String?
    var notice: String?
}

/// One emoji a Team member or the user left on a message, iMessage tapback
/// style. `author` is the member ID, or "user".
struct ChatReaction: Decodable, Identifiable {
    var emoji: String
    var author: String
    var authorName: String
    var route: String?
    var time: String?
    var id: String { author }
}

struct ChatAttachment: Decodable, Identifiable {
    var id: String
    var name: String
    var path: String
    var kind: String
    var size: Int
    var extractedText: String?
    var request: [String: Any] {
        var value: [String: Any] = ["path": path]
        if let extractedText { value["extractedText"] = extractedText }
        return value
    }
}

struct ChatApproval: Decodable, Identifiable {
    var id: String
    var summary: String
    var workspace: String
    var detail: String?
    var chat: String?
    /// The Team member whose action it is; nil for the chat's own.
    var memberID: String? = nil
    var memberName: String? = nil
}
struct ChatGitStatus: Decodable, Equatable {
    var files: Int
    var added: Int
    var deleted: Int
    var ahead: Int
    var behind: Int?
    var upstream: String?
    var branch: String
    var filesPartial: Bool?
    var statsUnavailable: Bool?
}

/// One local worker owns Chat's transcripts and execution loops. Its transport
/// contains no provider credentials; the existing authenticated gateway owns them.
private struct ChatSessionState {
    var entries: [ChatEntry] = []
    var transcriptToken: String?
    var transcriptVersion: UInt64 = 0
    var lastDeltaEntryID: String?
    var lastDeltaVersion: UInt64 = 0
    var hasEarlierEntries = false
    var loadingEarlierEntries = false
    var totalEntriesCount = 0
    var draft = ""
    var attachments: [ChatAttachment] = []
    var busy = false
    var interrupting = false
    var turnStartedAt: TimeInterval?
    var notice = ""
    var approval: ChatApproval?
    var status = "Ready"
    var tokenUsage: Int?
    var contextLimit: Int?
    var gitStatus: ChatGitStatus?
    var gitChanges: ChatChanges?
    var gitChangesLoading = false
    var gitOverview = ChatGitOverviewState()
    var changesRequest: String?
    var changesRefreshPending = false
    let changesActivity = ChangesLiveClock()
    var branches: ChatBranchesSnapshot?
    var branchesLoading = false
    var branchesRequest: String?
    var branchesRefreshPending = false
    var branchRequest: String?
    var branchBusy = false
    var inspectorNotice = ""
    var branchNotice = ""
    var agents: [ChatAgent] = []
    var team: ChatTeamSnapshot?
    var teamNotice = ""
    var teamRequest: String?
    var todos: ChatTodoSnapshot?
    var todosNotice = ""
    var teamTasks: [ChatTeamTask] = []
    var teamTasksNotice = ""
    var inspectedAgentID: String?
    var sideChat: ChatSide?
    var sideDraft = ""
    var sideNotice = ""
    var sideOpening = false
    var pendingSideText: String?
    // Background processes deliberately stay out of `active`: a dev server
    // must not block quitting or updates, and the worker stops them at quit.
    var processes: [ChatProcess] = []
    var processesNotice = ""
    var pendingSend: (chat: String, request: String, text: String, attachments: [ChatAttachment])?
    var schedule = ChatScheduleState()
    /// A draft being banked: cleared from the composer like a send, and put
    /// back if the Host refuses it.
    var pendingSchedule: (request: String, text: String, attachments: [ChatAttachment])?
    /// A draft on its way to the Team's task board, put back the same way.
    var pendingTask: (request: String, title: String, text: String, attachments: [ChatAttachment])?
    /// The newest reply or error as one line, kept for chats in no pane too,
    /// so a notification can say how a turn ended.
    var lastLine = ""
    /// Questions asked and not yet answered, by id, kept for chats in no pane
    /// too: their rows are not, and Lanes' rail lists who is waiting.
    var openQuestions: Set<String> = []
    /// How the last turn ended, or what it last stopped for.
    var lastMoment: ChatAttention.Kind?
    var active: Bool {
        busy || approval != nil || branchBusy || teamRequest != nil || sideOpening || sideChat?.busy == true || agents.contains(where: \.busy)
    }
    var unsent: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty ||
        !sideDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pendingSend != nil || pendingSideText != nil || pendingSchedule != nil || pendingTask != nil
    }
}

/// Keeps a menu or popover the user is working from being rebuilt by activity
/// behind it. SwiftUI rebuilds a view when its model publishes, and a menu or
/// popover hosted by a rebuilt view is closed and its choice lost. A running
/// turn publishes constantly, so the model hands its publications to this gate:
///
/// - while any menu is tracking (a Menu, a context menu, a picker), every
///   publication waits;
/// - while a popover is on screen, only the activity behind it waits
///   (streamed transcript text and task churn), so a picker's own answer
///   (a Team change, a refusal) still lands in the picker.
///
/// Nothing is dropped: the data is already in the model, only the "it
/// changed" signal is held, and one signal per model goes out a moment after
/// the menu or popover closes, so the view then draws everything at once.
@MainActor
final class ChatInvalidationGate {
    static let shared = ChatInvalidationGate()

    /// How much of the activity a held signal stands for. A weaker signal
    /// is held by more things; `state` is held only by menus.
    enum Kind: Int, Comparable {
        case textDelta
        case stream
        /// A task or sidebar snapshot changes underneath the open control.
        case background
        /// Anything a menu or popover may itself be waiting on.
        case state
        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// A menu stuck without its end notification must not freeze the window.
    static let menuLimit: TimeInterval = 120
    /// Between asking a popover to show and `isShown` turning true.
    private static let popoverGrace: TimeInterval = 0.4
    private static let poll: TimeInterval = 0.15

    private struct Held { let kind: Kind; weak var model: ChatModel? }
    private var held: [ObjectIdentifier: Held] = [:]
    private var queue: [(kind: Kind, run: () -> Void)] = []
    private let menus = NSHashTable<NSMenu>.weakObjects()
    private var menuBegan = Date.distantPast
    private let resizeSources = NSHashTable<NSObject>.weakObjects()
    private var resizeBegan = Date.distantPast
    private let popovers = NSHashTable<NSPopover>.weakObjects()
    private var popoverRequested = Date.distantPast
    private var polling = false

    private init() {
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ body: @escaping @MainActor (ChatInvalidationGate, Notification) -> Void) {
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { body(ChatInvalidationGate.shared, note) }
            }
        }
        observe(NSMenu.didBeginTrackingNotification) { gate, note in
            if let menu = note.object as? NSMenu { gate.menus.add(menu); gate.menuBegan = Date() }
        }
        observe(NSMenu.didEndTrackingNotification) { gate, note in
            if let menu = note.object as? NSMenu { gate.menus.remove(menu) }
            gate.flushSoon()
        }
        observe(NSPopover.willShowNotification) { gate, note in
            if let popover = note.object as? NSPopover { gate.popovers.add(popover); gate.popoverRequested = Date() }
        }
        observe(NSPopover.didCloseNotification) { gate, note in
            if let popover = note.object as? NSPopover { gate.popovers.remove(popover) }
            gate.flushSoon()
        }
        for name in [NSWindow.willStartLiveResizeNotification, Notification.Name("ProviderHub.chatDividerDidBeginTracking")] {
            observe(name) { gate, note in
                guard let source = note.object as? NSObject else { return }
                gate.resizeSources.add(source)
                gate.resizeBegan = Date()
            }
        }
        for name in [NSWindow.didEndLiveResizeNotification, NSWindow.willCloseNotification, Notification.Name("ProviderHub.chatDividerDidEndTracking")] {
            observe(name) { gate, note in
                guard let source = note.object as? NSObject, gate.resizeSources.contains(source) else { return }
                gate.resizeSources.remove(source)
                gate.finishResize()
            }
        }
        observe(NSApplication.didResignActiveNotification) { gate, _ in
            gate.resizeSources.removeAllObjects()
            gate.finishResize()
        }
    }

    private func finishResize() {
        guard !held.isEmpty, !resizing else { return }
        DispatchQueue.main.async { self.flush() }
    }

    private var resizing: Bool {
        Date().timeIntervalSince(resizeBegan) < Self.menuLimit && resizeSources.anyObject != nil
    }

    var menuTracking: Bool {
        !menus.allObjects.isEmpty && Date().timeIntervalSince(menuBegan) < Self.menuLimit
    }
    var popoverOpen: Bool {
        popovers.allObjects.contains { $0.isShown }
            || (!popovers.allObjects.isEmpty && Date().timeIntervalSince(popoverRequested) < Self.popoverGrace)
    }
    func holds(_ kind: Kind) -> Bool { menuTracking || (kind != .state && popoverOpen) }
    /// Signals and work still waiting.
    var waiting: Int { held.count + queue.count }

    /// Tell `model`'s views it changed, now or once nothing holds `kind`.
    func publish(_ model: ChatModel, kind: Kind) {
        let id = ObjectIdentifier(model)
        let pending = max(kind, held[id]?.kind ?? kind)
        if !resizing && !holds(pending) {
            held[id] = nil
            send(model, kind: pending)
            return
        }
        held[id] = Held(kind: pending, model: model)
        flushSoon(after: Self.poll)
    }

    private func send(_ model: ChatModel, kind: Kind) {
        if kind == .textDelta { model.transcriptTextUpdates.objectWillChange.send() }
        else { model.objectWillChange.send() }
    }

    /// Run `work` now, or, while `kind` is held, after everything already
    /// waiting. For events whose handler publishes through property wrappers,
    /// which cannot be held one signal at a time.
    func run(_ kind: Kind, _ work: @escaping () -> Void) {
        if queue.isEmpty && !holds(kind) { work(); return }
        queue.append((kind, work))
        flushSoon(after: Self.poll)
    }

    /// Release whatever nothing holds any more.
    func flush() {
        for (id, entry) in held where !resizing && !holds(entry.kind) {
            held[id] = nil
            if let model = entry.model { send(model, kind: entry.kind) }
        }
        while let first = queue.first, !holds(first.kind) {
            queue.removeFirst()
            first.run()
        }
        if waiting > 0 { flushSoon(after: Self.poll) }
    }

    /// A delay of 0.1s lets a chosen item's action finish before held signals go out.
    private func flushSoon(after delay: TimeInterval = 0.1) {
        guard !polling else { return }
        polling = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.polling = false
                self.flush()
            }
        }
    }
}

@MainActor
private final class ChatSessionStorage {
    var sessions: [String: ChatSessionState] = [:]
    var unselected = ChatSessionState()
    var sideRequests: [String: String] = [:]
    var cachedTranscriptOrder: [String] = []
}

/// What a chat is doing, for a list that cannot see its transcript.
enum ChatStanding: Equatable {
    /// Held up on the user: what it wants, in a few words.
    case asks(String)
    case working(String)
    /// Its last turn failed and the user has not looked since.
    case failed(String)
    case idle
}

/// A request to show one transcript row, from the activity strip; the token
/// makes a repeated click on the same row a new request. Declared here, not
/// with the strip, because the model compiles alone in its test target.
struct ChatJumpRequest: Equatable {
    var id: String
    var token: Int
}

struct ChatSearchResult: Decodable, Identifiable {
    var chat: String; var entry: String; var title: String; var excerpt: String
    var id: String { chat + ":" + entry }
}

/// A moment a chat wants its user: a turn ran to its end or failed, or the
/// chat stopped to ask for approval or an answer.
struct ChatAttention: Equatable {
    enum Kind: Equatable { case finished, approval, question, failed }
    var kind: Kind
    var chat: String
    var title: String
    /// One line: how the reply opens, the action awaiting approval, the
    /// question, or what failed.
    var detail: String
    /// The user could not see it happen, so it is worth a notification.
    var notify: Bool

    /// What a moment means for a user who may be elsewhere. `front` is Chat
    /// in front of them, `focused` the chat in the focused pane, `onScreen`
    /// whether any pane shows this chat. A chat they are not reading becomes
    /// unread; one they cannot see at all is also worth a notification.
    static func reach(chat: String, front: Bool, focused: String?, onScreen: Bool) -> (unread: Bool, notify: Bool) {
        (unread: !(front && focused == chat), notify: !(front && onScreen))
    }

    /// The first line that says something, without Markdown marks, in at most
    /// 120 characters. Headings and code fences say nothing on their own, and
    /// a line that only introduces the next ("Run in ~/x:") takes that one
    /// with it.
    static func line(_ text: String) -> String {
        let marks = CharacterSet(charactersIn: ">*-_` \t")
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in !line.hasPrefix("```") && !line.hasPrefix("Sources: [") && !line.drop(while: { $0 == "#" }).hasPrefix(" ") }
            .map { $0.trimmingCharacters(in: marks).replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "") }
            .filter { !$0.isEmpty }
        guard var line = lines.first else { return "" }
        if line.hasSuffix(":"), lines.count > 1 { line += " " + lines[1] }
        return line.count > 120 ? line.prefix(119).trimmingCharacters(in: .whitespaces) + "…" : line
    }
}

@MainActor
final class ChatModel: ObservableObject {
    final class TranscriptTextUpdates: ObservableObject {
        let objectWillChange = ObservableObjectPublisher()
    }
    let transcriptTextUpdates = TranscriptTextUpdates()
    let transcriptDisclosures = ChatTranscriptDisclosures()
    private var chatSummaries: [ChatSummary] = []
    /// Thread summaries can change when a streamed turn completes. Hold their
    /// view invalidation while a menu or popover is being used, just like task
    /// list churn, so the sidebar's Split View menu stays attached.
    var chats: [ChatSummary] {
        get { chatSummaries }
        set {
            guard chatSummaries != newValue else { return }
            chatSummaries = newValue
            ChatInvalidationGate.shared.publish(self, kind: .background)
        }
    }
    @Published var selectedID: String? {
        didSet {
            for pane in paneModels.values { pane.objectWillChange.send() }
            if let selectedID { markRead(selectedID) }
        }
    }
    @Published private(set) var pendingSelection: String?
    private var pendingSelectionRequest: String?
    private var paneFocusManaged = false
    private var focusedViewChatID: String?
    @Published var models: [ChatRoute] = []
    @Published var connected = false
    /// A transcript row the activity strip asked the window to show.
    @Published var jumpRequest: ChatJumpRequest?
    @Published private(set) var searchResults: [ChatSearchResult] = []
    @Published private(set) var searchPending = false
    @Published private(set) var searchLimited = false
    private var searchRequest: String?
    private var pendingSearchJump: (chat: String, entry: String)?
    @Published private(set) var webSearchEnabled: Bool
    @Published private(set) var browserUseEnabled = false
    @Published private(set) var pluginStatus: [[String: Any]] = []
    @Published private(set) var pluginNotice = ""
    @Published private(set) var pluginStarting = false
    @Published private(set) var computerUseDependency: [String: Any] = [:]
    @Published private(set) var remoteStatus: [String: Any] = [:]
    @Published private(set) var remoteNotice = ""
    var nativeActionHandler: (([String: Any]) async -> [String: Any])?
    var nativeCancelHandler: ((String, String) -> Void)?
    private var nativeTasks: [String: Task<Void, Never>] = [:]
    /// Chats on the Tasks board, in board order as the Host last published
    /// it (`tasks_board`). Code reads only membership; the board itself lives
    /// in ChatTasksModel, which gets every Tasks event through onTasksEvent.
    @Published private(set) var boardChats: [String] = []
    var onTasksEvent: (([String: Any]) -> Void)?
    /// Board edits sent from Code, by request: a refusal lands as the chat's notice.
    private var boardRequests: [String: String] = [:]
    @Published var recentFolders: [String] = []
    @Published var workspaceEnvironments: [[String: String]] = []
    // Workspaces with attached secondary folders: primary path -> secondary paths.
    @Published var workspaceProjects: [String: [String]] = [:]
    @Published private(set) var namedProjects: [ChatProject] = []
    @Published private var inspectorPreferred = false
    @Published private var inspectorSelection: ChatInspectorTab = .changes
    /// The report open in each chat's Checks tab, by `checkReportKey`.
    @Published var checkReports: [String: URL] = [:]
    var inspectorVisible: Bool {
        get { paneOwner?.inspectorVisible ?? inspectorPreferred }
        set {
            if let paneOwner { paneOwner.inspectorVisible = newValue }
            else { inspectorPreferred = newValue; for pane in paneModels.values { pane.objectWillChange.send() } }
        }
    }
    var inspectorTab: ChatInspectorTab {
        get { paneOwner?.inspectorTab ?? inspectorSelection }
        set {
            if let paneOwner { paneOwner.inspectorTab = newValue }
            else { inspectorSelection = newValue; for pane in paneModels.values { pane.objectWillChange.send() } }
        }
    }
    // Pane facades share session state and the single worker, but retain their
    // own selection. A layout change can never retarget a pane's composer.
    private var storage = ChatSessionStorage()
    private weak var paneOwner: ChatModel?
    var rootModel: ChatModel { paneOwner ?? self }
    private var paneModels: [String: ChatModel] = [:]
    private var observedChats: Set<String> = []
    private var desktopSubscribed: Set<String> = []
    private var sessions: [String: ChatSessionState] {
        get { storage.sessions } set { storage.sessions = newValue }
    }
    private var unselected: ChatSessionState {
        get { storage.unselected } set { storage.unselected = newValue }
    }
    private var routedChatID: String?
    var stateChatID: String? { routedChatID ?? selectedID }
    private func value<T>(_ key: KeyPath<ChatSessionState, T>) -> T {
        let state = stateChatID.map { sessions[$0] ?? ChatSessionState() } ?? unselected
        return state[keyPath: key]
    }
    private func update<T>(_ key: WritableKeyPath<ChatSessionState, T>, _ value: T, background: Bool = false) {
        let wasActive = hasActiveWork
        let previous = stateChatID.map { sessions[$0] ?? ChatSessionState() } ?? unselected
        var state = previous; state[keyPath: key] = value
        if key == \ChatSessionState.entries { state.transcriptVersion &+= 1 }
        let rowChanged = previous.busy != state.busy || previous.active != state.active || previous.approval?.id != state.approval?.id
        let owner = paneOwner ?? self
        // Most transcript snapshots repeat their status, usage, busy and
        // approval fields alongside the changed transcript. Treat those as
        // part of the stream while they leave the visible row state alone;
        // otherwise a snapshot can redraw the window after the text delta was
        // correctly kept local to its pane.
        let kind: ChatInvalidationGate.Kind
        if rowChanged { kind = .state }
        else if key == \ChatSessionState.entries { kind = previous.entries.count == state.entries.count ? .stream : .state }
        else if key == \ChatSessionState.turnStartedAt || key == \ChatSessionState.tokenUsage
                    || key == \ChatSessionState.contextLimit || key == \ChatSessionState.status
                    || key == \ChatSessionState.interrupting || key == \ChatSessionState.busy
                    || key == \ChatSessionState.approval { kind = .stream }
        else if key == \ChatSessionState.teamTasks { kind = .background }
        else { kind = .state }
        // The sidebar can show a schedule for any chat, including one with no pane.
        owner.invalidateSession(stateChatID, rowChanged: (background && rowChanged) || key == \ChatSessionState.schedule, kind: kind)
        if let id = stateChatID {
            sessions[id] = state
        } else { unselected = state }
        if hasActiveWork != wasActive { owner.onActivity?(hasActiveWork) }
    }
    /// A scalar scroll invalidation signal, independent of history/text size.
    var transcriptVersion: UInt64 { value(\.transcriptVersion) }
    /// The entry mutated by the latest pure text delta, for O(1) outline updates.
    var lastDeltaEntryID: String? { value(\.lastDeltaEntryID) }
    var lastDeltaVersion: UInt64 { value(\.lastDeltaVersion) }
    var hasEarlierEntries: Bool { value(\.hasEarlierEntries) }
    var loadingEarlierEntries: Bool { value(\.loadingEarlierEntries) }
    var totalEntriesCount: Int { value(\.totalEntriesCount) }
    static let initialPageLimit = 250
    var entries: [ChatEntry] { get { value(\.entries) } set { update(\.entries, newValue) } }
    var draft: String {
        get { value(\.draft) }
        set { setDraft(newValue, fromEditor: false) }
    }

    /// Updates the composer draft while the user types in AppKit's NSTextView.
    /// Only empty <-> non-empty transitions affect SwiftUI controls (Send/Interrupt/
    /// Schedule/unsent-draft gates), so middle keystrokes avoid rebuilding the
    /// transcript or window view trees.
    func setTypedDraft(_ newValue: String) {
        setDraft(newValue, fromEditor: true)
    }

    private func setDraft(_ newValue: String, fromEditor: Bool) {
        let previous = stateChatID.map { sessions[$0] ?? ChatSessionState() } ?? unselected
        guard previous.draft != newValue else { return }
        let wasEmpty = previous.draft.isEmpty
        let isEmpty = newValue.isEmpty
        let wasTrimEmpty = previous.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isTrimEmpty = newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let boundaryChanged = (wasEmpty != isEmpty) || (wasTrimEmpty != isTrimEmpty)
        let owner = paneOwner ?? self
        let pane = stateChatID.flatMap { owner.paneModels[$0] }
        if !fromEditor || boundaryChanged {
            let gate = ChatInvalidationGate.shared
            if wasTrimEmpty != isTrimEmpty || pane == nil {
                gate.publish(owner, kind: .state)
            }
            if let pane {
                gate.publish(pane, kind: .state)
            }
        }
        var state = previous
        state.draft = newValue
        if let id = stateChatID {
            sessions[id] = state
        } else {
            unselected = state
        }
    }
    var attachments: [ChatAttachment] { get { value(\.attachments) } set { update(\.attachments, newValue) } }
    var busy: Bool { get { value(\.busy) } set { update(\.busy, newValue, background: true) } }
    var interrupting: Bool { get { value(\.interrupting) } set { update(\.interrupting, newValue) } }
    private(set) var turnStartedAt: TimeInterval? { get { value(\.turnStartedAt) } set { update(\.turnStartedAt, newValue) } }
    var notice: String { get { value(\.notice) } set { update(\.notice, newValue) } }
    var approval: ChatApproval? { get { value(\.approval) } set { update(\.approval, newValue, background: true) } }
    var status: String { get { value(\.status) } set { update(\.status, newValue) } }
    var tokenUsage: Int? { get { value(\.tokenUsage) } set { update(\.tokenUsage, newValue) } }
    var contextLimit: Int? { get { value(\.contextLimit) } set { update(\.contextLimit, newValue) } }
    var gitStatus: ChatGitStatus? { get { value(\.gitStatus) } set { update(\.gitStatus, newValue) } }
    var gitChanges: ChatChanges? { get { value(\.gitChanges) } set { update(\.gitChanges, newValue) } }
    var gitChangesLoading: Bool { get { value(\.gitChangesLoading) } set { update(\.gitChangesLoading, newValue) } }
    var gitOverview: ChatGitOverviewState { get { value(\.gitOverview) } set { update(\.gitOverview, newValue) } }
    var changesRequest: String? { get { value(\.changesRequest) } set { update(\.changesRequest, newValue) } }
    var changesActivity: ChangesLiveClock { value(\.changesActivity) }
    var changesRefreshPending: Bool { get { value(\.changesRefreshPending) } set { update(\.changesRefreshPending, newValue) } }
    var branches: ChatBranchesSnapshot? { get { value(\.branches) } set { update(\.branches, newValue) } }
    var branchesLoading: Bool { get { value(\.branchesLoading) } set { update(\.branchesLoading, newValue) } }
    var branchesRequest: String? { get { value(\.branchesRequest) } set { update(\.branchesRequest, newValue) } }
    var branchesRefreshPending: Bool { get { value(\.branchesRefreshPending) } set { update(\.branchesRefreshPending, newValue) } }
    var branchRequest: String? { get { value(\.branchRequest) } set { update(\.branchRequest, newValue) } }
    var branchBusy: Bool { get { value(\.branchBusy) } set { update(\.branchBusy, newValue, background: true) } }
    var inspectorNotice: String { get { value(\.inspectorNotice) } set { update(\.inspectorNotice, newValue) } }
    var branchNotice: String { get { value(\.branchNotice) } set { update(\.branchNotice, newValue) } }
    var agents: [ChatAgent] { get { value(\.agents) } set { update(\.agents, newValue, background: true) } }
    var team: ChatTeamSnapshot? { get { value(\.team) } set { update(\.team, newValue) } }
    var teamNotice: String { get { value(\.teamNotice) } set { update(\.teamNotice, newValue) } }
    var teamRequest: String? { get { value(\.teamRequest) } set { update(\.teamRequest, newValue, background: true) } }
    var todos: ChatTodoSnapshot? { get { value(\.todos) } set { update(\.todos, newValue) } }
    var todosNotice: String { get { value(\.todosNotice) } set { update(\.todosNotice, newValue) } }
    var teamTasks: [ChatTeamTask] { get { value(\.teamTasks) } set { update(\.teamTasks, newValue) } }
    var teamTasksNotice: String { get { value(\.teamTasksNotice) } set { update(\.teamTasksNotice, newValue) } }
    var inspectedAgentID: String? { get { value(\.inspectedAgentID) } set { update(\.inspectedAgentID, newValue) } }
    var sideChat: ChatSide? { get { value(\.sideChat) } set { update(\.sideChat, newValue, background: true) } }
    var sideDraft: String { get { value(\.sideDraft) } set { update(\.sideDraft, newValue) } }
    var sideNotice: String { get { value(\.sideNotice) } set { update(\.sideNotice, newValue) } }
    var sideOpening: Bool { get { value(\.sideOpening) } set { update(\.sideOpening, newValue, background: true) } }
    var pendingSideText: String? { get { value(\.pendingSideText) } set { update(\.pendingSideText, newValue) } }
    var processes: [ChatProcess] { get { value(\.processes) } set { update(\.processes, newValue, background: true) } }
    var processesNotice: String { get { value(\.processesNotice) } set { update(\.processesNotice, newValue) } }
    private var pendingSend: (chat: String, request: String, text: String, attachments: [ChatAttachment])? { get { value(\.pendingSend) } set { update(\.pendingSend, newValue) } }
    var scheduled: [ChatScheduledMessage] { scheduleState.messages }
    private var scheduleState: ChatScheduleState { get { value(\.schedule) } set { update(\.schedule, newValue) } }
    private var pendingSchedule: (request: String, text: String, attachments: [ChatAttachment])? { get { value(\.pendingSchedule) } set { update(\.pendingSchedule, newValue) } }
    var sideRequests: [String: String] {
        get { storage.sideRequests } set { storage.sideRequests = newValue }
    }
    /// Per-chat Team Blackboard (ChatBlackboardModel.swift).
    private let ownedBlackboard = ChatBlackboardModel()
    var blackboard: ChatBlackboardModel { paneOwner?.blackboard ?? ownedBlackboard }
    var onActivity: ((Bool) -> Void)?
    var onSurfaceChange: (() -> Void)?
    private weak var bridge: BridgeModel?
    private var process: Process?
    private var hostReadHandle: FileHandle?
    private var connectionToken: UUID?
    private(set) var attachedToPersistentHost = false
    private var intentionalDetach = false
    private(set) var hostGeneration: String?
    private(set) var hostPID: Int?
    private(set) var hostBuild: (version: String, build: String?)?
    private(set) var hostBuildMismatch = false
    private var hostBuildMismatchNotice = ""
    var expectedAppBuildOverride: (version: String, build: String)?
    private var attemptedMismatchRetire = false
    private(set) var lastHostSeq: Int?
    private(set) var lastHostResumed = false
    private var resumeHostCursor: (generation: String, afterSeq: Int)?
    private var input: ChatOutboundWriter?
    private var output: Pipe?
    private var framer = ChatLineFramer()
    /// The worker line being consumed, for `payload`.
    private(set) var eventLine = Data()
    private var preparedFields: [String: Any] = [:]
    private var commandSink: (([String: Any]) -> Bool)?
    private var projectRequests: [String: (String?, String?) -> Void] = [:]
    private var starting = false
    @Published private var workerFailure = ""
    var connectionError: String { paneOwner?.connectionError ?? workerFailure }
    private var startupTimeout: Task<Void, Never>?
    private var startupTimeoutSeconds: TimeInterval = 30
    private let preferences: UserDefaults
    private var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    init(bridge: BridgeModel, startupTimeoutSeconds: TimeInterval = 30) {
        self.bridge = bridge
        self.startupTimeoutSeconds = startupTimeoutSeconds
        preferences = .standard
        webSearchEnabled = preferences.object(forKey: "chatAllowWebSearch") as? Bool ?? true
    }
    /// A local transport seam for exercising real UI state transitions without
    /// a gateway process or a provider account.
    init(sendCommand: @escaping ([String: Any]) -> Bool, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, preferences: UserDefaults = .standard) {
        commandSink = sendCommand; self.uptime = uptime
        self.preferences = preferences
        webSearchEnabled = preferences.object(forKey: "chatAllowWebSearch") as? Bool ?? true
    }

    func paneModel(for chat: String) -> ChatModel {
        if let paneOwner { return paneOwner.paneModel(for: chat) }
        if let existing = paneModels[chat] { return existing }
        let pane = ChatModel(sendCommand: { [weak self] in self?.write($0) ?? false }, uptime: uptime, preferences: preferences)
        pane.storage = storage; pane.paneOwner = self; pane.selectedID = chat
        paneModels[chat] = pane
        synchronizePaneMetadata()
        return pane
    }
    var hasPaneFocus: Bool {
        guard let owner = paneOwner else { return true }
        return owner.focusedChatID == selectedID
    }
    /// Lanes is in front: it shows the selected chat and no other, whichever
    /// of Code's panes last had the focus.
    var lanesInFront = false {
        didSet { if lanesInFront != oldValue { for pane in paneModels.values { pane.objectWillChange.send() } } }
    }
    /// Home is in front of the chats, in Code and Lanes alike. The chat behind
    /// it stays selected but is not on screen: its keys rest and it can become
    /// unread. Kept on the window's own model, as the selection is.
    @Published private(set) var atHome = false {
        didSet { if atHome != oldValue { for pane in paneModels.values { pane.objectWillChange.send() } } }
    }
    /// A new chat has been asked for and the Host has not opened it yet. Its
    /// pane waits quietly rather than offering the chats to open instead.
    @Published private(set) var startingChat = false
    func goHome() { if let paneOwner { paneOwner.goHome() } else if !atHome { atHome = true } }
    /// Back to the chats: one was opened, here or on its way from the Host.
    func leaveHome() {
        if let paneOwner { paneOwner.leaveHome(); return }
        guard atHome else { return }
        atHome = false
        markFrontChatRead()
    }
    func setPaneFocus(_ chat: String?) {
        paneFocusManaged = true; focusedViewChatID = chat
        for pane in paneModels.values { pane.objectWillChange.send() }
        if let chat { markRead(chat) }
    }

    // Attention: what happened in a chat while its user was looking elsewhere.

    /// Chats that finished, failed or stopped to ask and have not been looked
    /// at since. Kept on the window's own model, the one the rail is given;
    /// never saved.
    @Published private(set) var unreadChats: Set<String> = []
    /// Every such moment, seen or not; `notify` says which were out of sight.
    var onAttention: ((ChatAttention) -> Void)?
    /// Whether Chat is in front of its user. The app narrows this to its
    /// window being visible on the Code half.
    var isFrontmost: () -> Bool = { NSApp?.isActive ?? false }

    private var focusedChatID: String? { atHome ? nil : paneFocusManaged && !lanesInFront ? focusedViewChatID : selectedID }
    private func markRead(_ chat: String) { if unreadChats.contains(chat) { unreadChats.remove(chat) } }
    /// The user is back in front of Chat: the focused pane's chat is seen.
    func markFrontChatRead() {
        if isFrontmost(), let focusedChatID { markRead(focusedChatID) }
    }
    private func raise(_ kind: ChatAttention.Kind, _ detail: String) {
        guard let chat = stateChatID else { return }
        storage.sessions[chat]?.lastMoment = kind
        let reach = ChatAttention.reach(chat: chat, front: isFrontmost(), focused: focusedChatID,
                                        onScreen: !atHome && (lanesInFront ? chat == selectedID : isObserved(chat)))
        if reach.unread, !unreadChats.contains(chat) { unreadChats.insert(chat) }
        onAttention?(ChatAttention(kind: kind, chat: chat, title: chats.first { $0.id == chat }?.title ?? "",
                                   detail: ChatAttention.line(detail), notify: reach.notify))
    }
    /// A turn that ran to its end, or failed. A stop is the user's own doing,
    /// here or on a paired device, and asks for no one's attention. A Team that
    /// ends waiting for an answer or for a new allowance has not finished: it
    /// says what it waits for, not "Finished" with some member's last line.
    private func turnEnded(_ status: String) {
        guard !["Stopped", "Team stopped"].contains(status) else { return }
        let snapshot = value(\.team)
        let team = snapshot?.enabled == true ? snapshot : nil
        if status == "Team needs your input" {
            let asker = team?.members.first(where: { $0.status == "needs_input" })
            let question = (asker?.nextStep ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = asker.map { $0.name + " needs your reply" } ?? ""
            raise(.question, question.isEmpty ? fallback : question)
            return
        }
        if let team, team.status == "limit_reached" {
            raise(.question, team.limitAdvice ?? status)
            return
        }
        raise(["Request failed", "Team needs attention"].contains(status) ? .failed : .finished, value(\.lastLine))
    }
    /// A new approval, not the same one sent again in a state refresh.
    private func approvalArrived(since previous: String?) {
        if let approval, approval.id != previous { raise(.approval, approval.summary) }
    }

    func observe(chats: Set<String>) {
        if let paneOwner { paneOwner.observe(chats: chats); return }
        let valid = chats.intersection(Set(self.chats.map(\.id)))
        let hadObserved = observedChats
        observedChats = valid
        let needed = (valid.count == 1 && valid.first == selectedID) ? Set<String>() : valid
        if needed != desktopSubscribed {
            desktopSubscribed = needed
            if connected {
                var alreadyLoaded = hadObserved.intersection(needed)
                if let selectedID, needed.contains(selectedID), !(sessions[selectedID]?.entries.isEmpty ?? true) {
                    alreadyLoaded.insert(selectedID)
                }
                var command: [String: Any] = ["command": "subscribe", "client": "desktop", "chats": needed.sorted(), "pageLimit": Self.initialPageLimit]
                if !alreadyLoaded.isEmpty { command["known"] = alreadyLoaded.sorted() }
                write(command)
            }
        }
        // Lanes draws the selected chat from its pane model, in a pane or not.
        for id in Array(paneModels.keys) where !valid.contains(id) && id != selectedID { paneModels[id] = nil }
        trimTranscriptCache()
    }

    private static let transcriptCacheCountLimit = 8
    private static let transcriptCacheUTF8Limit = 48 * 1024 * 1024

    private func noteTranscriptAccess(_ id: String) {
        storage.cachedTranscriptOrder.removeAll { $0 == id }
        storage.cachedTranscriptOrder.append(id)
    }

    private func trimTranscriptCache() {
        let owner = paneOwner ?? self
        let pinned = owner.observedChats.union(owner.selectedID.map { [$0] } ?? [])
        for id in Array(sessions.keys) where !pinned.contains(id) {
            if sessions[id]?.transcriptToken == nil || isActive(id) {
                sessions[id]?.entries = []
                sessions[id]?.transcriptToken = nil
            }
        }
        storage.cachedTranscriptOrder.removeAll { sessions[$0]?.entries.isEmpty ?? true }
        func utf8Cost(_ id: String) -> Int {
            var total = 0
            for row in sessions[id]?.entries ?? [] {
                total += row.text.utf8.count
                total += row.detail?.utf8.count ?? 0
                total += row.summary?.utf8.count ?? 0
                total += 128
            }
            return total
        }
        var unpinnedKept = storage.cachedTranscriptOrder.filter { !pinned.contains($0) }
        var unpinnedBytes = unpinnedKept.reduce(0) { $0 + utf8Cost($1) }
        while unpinnedKept.count > Self.transcriptCacheCountLimit || (unpinnedKept.count > 1 && unpinnedBytes > Self.transcriptCacheUTF8Limit) {
            let victim = unpinnedKept.removeFirst()
            unpinnedBytes = max(0, unpinnedBytes - utf8Cost(victim))
            sessions[victim]?.entries = []
            sessions[victim]?.transcriptToken = nil
            storage.cachedTranscriptOrder.removeAll { $0 == victim }
        }
    }

    func isObserved(_ chat: String?) -> Bool {
        guard let chat else { return false }
        let owner = paneOwner ?? self
        return chat == owner.selectedID || owner.observedChats.contains(chat)
    }

    /// A turn's streamed text changes a row the transcript pane already draws
    /// from its own model; nothing at the window level (sidebar, pane headers,
    /// inspector) reads it. Telling the window anyway rebuilt every menu and
    /// popover it hosts, many times a second, for as long as a turn ran.
    private func invalidateSession(_ chat: String?, rowChanged: Bool, kind: ChatInvalidationGate.Kind = .state) {
        let gate = ChatInvalidationGate.shared
        let pane = chat.flatMap { paneModels[$0] }
        let windowReads = kind > .stream || pane == nil || chats.isEmpty
        if rowChanged || (chat == selectedID && windowReads) { gate.publish(self, kind: rowChanged ? .state : kind) }
        if let pane { gate.publish(pane, kind: kind) }
    }

    private func synchronizePaneMetadata() {
        for pane in paneModels.values {
            pane.chats = chats
            pane.models = models; pane.connected = connected
            pane.recentFolders = recentFolders; pane.workspaceProjects = workspaceProjects
            pane.namedProjects = namedProjects
            pane.workspaceEnvironments = workspaceEnvironments
            pane.webSearchEnabled = webSearchEnabled
            pane.browserUseEnabled = browserUseEnabled; pane.pluginStatus = pluginStatus
            pane.pluginNotice = pluginNotice; pane.pluginStarting = pluginStarting
            pane.computerUseDependency = computerUseDependency
            pane.remoteStatus = remoteStatus; pane.remoteNotice = remoteNotice
            pane.boardChats = boardChats
            pane.onSurfaceChange = onSurfaceChange
        }
    }
    var turnElapsed: TimeInterval { turnStartedAt.map { max(0, uptime() - $0) } ?? 0 }
    var turnTimecode: String {
        let seconds = Int(min(turnElapsed, Double(Int.max / 2)))
        return seconds < 3600 ? String(format: "%02d:%02d", seconds / 60, seconds % 60)
            : String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }
    var selected: ChatSummary? { chats.first { $0.id == stateChatID } }
    var selectedRoute: ChatRoute? {
        guard let selected else { return nil }
        return models.first { row in
            guard row.route == selected.route else { return false }
            if row.account == selected.account { return true }
            return row.route.hasPrefix("mistral/") && !selected.account.contains(":") &&
                row.account.split(separator: ":", omittingEmptySubsequences: false).last.map(String.init) == selected.account &&
                row.scope == selected.scope
        }
    }
    var activeAccent: Color { selectedRoute?.accent ?? .secondary }
    var hasActiveWork: Bool { unselected.active || sessions.values.contains(where: \.active) }
    /// The providers working chats run on: their own model's, and those of
    /// their Team, helpers and side chat. nil when a working chat's is unknown.
    var workingProviders: Set<String>? {
        guard !unselected.active else { return nil }
        var routes: [String] = []
        for (id, state) in sessions where state.active {
            guard let chat = chats.first(where: { $0.id == id }) else { return nil }
            routes.append(chat.route)
            routes += state.team?.members.map(\.route) ?? []
            routes += state.agents.filter(\.busy).map(\.route)
            if let side = state.sideChat { routes.append(side.route) }
        }
        return Set(routes.map { String($0.prefix { $0 != "/" }) })
    }
    /// Includes active turns, approvals, pending user questions, and running background
    /// processes so quit prompts and update restarts never orphan or overwrite live Host work.
    var hasBackgroundDaemonWork: Bool {
        hasActiveWork
            || unselected.processes.contains { $0.status == "running" }
            || sessions.values.contains { $0.processes.contains { $0.status == "running" } }
            || sessions.values.contains { !$0.openQuestions.isEmpty }
    }
    var hasUnsentDrafts: Bool { unselected.unsent || sessions.values.contains(where: \.unsent) }

    private func expectedAppBuild() -> (version: String, build: String)? {
        if let override = expectedAppBuildOverride { return override }
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !build.isEmpty else { return nil }
        return (version, build)
    }
    func isBusy(_ chatID: String) -> Bool { sessions[chatID]?.busy == true }
    func needsApproval(_ chatID: String) -> Bool { sessions[chatID]?.approval != nil }
    func isActive(_ chatID: String) -> Bool { sessions[chatID]?.active == true }
    /// Questions waiting for the user in a chat, whether or not a pane shows it.
    func openQuestions(in chatID: String) -> Int { sessions[chatID]?.openQuestions.count ?? 0 }
    /// What a chat is up to, whether or not a pane shows it (Lanes' rail).
    func standing(of chatID: String) -> ChatStanding {
        guard let state = sessions[chatID] else { return .idle }
        let team = state.team?.enabled == true ? state.team : nil
        func name(_ member: String?) -> String { team?.members.first { $0.id == member }?.name ?? "" }
        if let approval = state.approval {
            let who = approval.memberName ?? name(approval.memberID)
            return .asks(who.isEmpty ? "Needs your approval" : who + " needs your approval")
        }
        if !state.openQuestions.isEmpty {
            return .asks(state.openQuestions.count == 1 ? "Has a question" : "Has \(state.openQuestions.count) questions")
        }
        if let asker = team?.members.first(where: { $0.status == "needs_input" }) { return .asks(asker.name + " needs your reply") }
        if state.busy {
            guard let team, team.members.count > 1 else { return .working("Working") }
            let working = team.members.filter { ["working", "continuing"].contains($0.status) }.count
            let waiting = team.members.filter { ["waiting", "queued"].contains($0.status) }.count
            let parts = [(working, "working"), (waiting, "waiting")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
            return .working(parts.isEmpty ? "Working" : parts.joined(separator: " · "))
        }
        return state.lastMoment == .failed && rootModel.unreadChats.contains(chatID) ? .failed(state.lastLine.isEmpty ? "Failed" : state.lastLine) : .idle
    }
    /// A question asked or settled in any chat. One in no pane redraws only
    /// the rail, which is the only place it shows.
    private func noteQuestion(_ entry: ChatEntry) {
        guard entry.kind == "question", let question = entry.question, let id = stateChatID else { return }
        let before = storage.sessions[id]?.openQuestions ?? []
        var open = before
        if question.status == "pending" { open.insert(question.id) } else { open.remove(question.id) }
        guard open != before else { return }
        storage.sessions[id, default: ChatSessionState()].openQuestions = open
        (paneOwner ?? self).invalidateSession(id, rowChanged: true)
    }
    /// Code and Lanes each have a composer on the same draft. Typing in one
    /// deliberately publishes nothing, so the other catches up as it shows.
    func resyncComposers() {
        let root = rootModel
        root.objectWillChange.send()
        for pane in root.paneModels.values { pane.objectWillChange.send() }
    }
    var approvalMode: String { selected?.approvalMode ?? "manual" }
    /// Permissions can be adjusted mid-turn and take effect immediately or before the next tool action.
    var canEditApprovalMode: Bool { connected && stateChatID != nil && !interrupting && !branchBusy }
    var canSend: Bool { connected && !busy && !branchBusy && teamRequest == nil && selectedRoute != nil && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) }
    /// A draft sent during a run joins it as an update; the run's work keeps going.
    var canSteer: Bool { connected && busy && !interrupting && pendingSend == nil && selectedRoute != nil && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) }
    func accent(for route: String) -> Color { models.first { $0.route == route }?.accent ?? .secondary }

    func start() async {
        if let paneOwner { await paneOwner.start(); return }
        guard !starting else { return }
        starting = true; defer { starting = false }
        let retryingFailure = !workerFailure.isEmpty
        clearConnectionFailure()
        guard let bridge, let python = bridge.python else {
            connectionFailed("A supported Python runtime is needed."); return
        }
        do {
            // Launch the gateway concurrently with the Chat worker so cold start
            // overlaps Python boot and saved-chat loading with loopback bind.
            let gatewayStart = Task { @MainActor [weak self, weak bridge] in
                do { try await bridge?.startGateway() }
                catch { self?.notice = "Saved chats remain available. " + error.localizedDescription }
            }
            _ = gatewayStart
            let hasLiveConnection = (process?.isRunning == true || hostReadHandle != nil)
            if hasLiveConnection || process != nil {
                if hasLiveConnection, !retryingFailure, input?.accepting == true { refresh(); return }
                closeActiveConnection(terminateProcess: true)
                // A retry can overtake the old termination callback, including
                // when shutdown was draining a blocked pipe. Settle that
                // attachment's unacknowledged drafts before starting another.
                disconnected("Reconnecting to Chat.")
                clearConnectionFailure()
            }
            connected = false
            intentionalDetach = false
            var childEnv = bridge.workerEnvironment
            if childEnv["PROVIDER_HUB_WAIT_GATEWAY"] == nil { childEnv["PROVIDER_HUB_WAIT_GATEWAY"] = "1" }
            childEnv["PROVIDER_HUB_PAGE_LIMIT"] = "\(Self.initialPageLimit)"
            let workerDir = bridge.helper.deletingLastPathComponent()
            let hostScript = workerDir.appendingPathComponent("chat_host.py")
            let stateDir = childEnv["MISTRAL_BRIDGE_STATE_DIR"] ?? ""
            let sockPath = stateDir.isEmpty ? "" : (stateDir as NSString).appendingPathComponent("host/host.sock")
            let usePersistentHost = FileManager.default.fileExists(atPath: hostScript.path)
                && childEnv["PROVIDER_HUB_STDIO_WORKER"] != "1"
                && !stateDir.isEmpty
                && sockPath.utf8.count <= 103
            let token = UUID()
            connectionToken = token
            let reader = ChatEventReader()
            if usePersistentHost {
                let clientName = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                    ?? "Provider Hub"
                let resume = resumeHostCursor
                resumeHostCursor = nil
                let pair = try await ChatHostSocket.connectOrLaunch(
                    python: python,
                    script: hostScript.path,
                    stateDir: stateDir,
                    environment: childEnv,
                    clientName: "Provider Hub \(clientName)",
                    resume: resume
                )
                guard connectionToken == token else {
                    try? pair.readHandle.close()
                    try? pair.writeHandle.close()
                    return
                }
                attachedToPersistentHost = true
                framer = ChatLineFramer()
                hostReadHandle = pair.readHandle
                pair.readHandle.readabilityHandler = { [weak self] handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                        reader.finish { [weak self] in
                            guard let owner = self, owner.connectionToken == token else { return }
                            let wasIntentional = owner.intentionalDetach
                            owner.closeActiveConnection(terminateProcess: false)
                            if !wasIntentional {
                                owner.connectionFailed("Chat Host disconnected. Saved chats are kept. Retry the connection.")
                            }
                        }
                        return
                    }
                    guard let owner = self else { return }
                    reader.consume(data) { parsed in
                        guard owner.connectionToken == token else { return }
                        owner.apply(parsed)
                    }
                }
                input = try ChatOutboundWriter(handle: pair.writeHandle) { [weak self] in
                    reader.finish { [weak self] in
                        guard let self, self.connectionToken == token else { return }
                        let wasIntentional = self.intentionalDetach
                        self.closeActiveConnection(terminateProcess: false)
                        if !wasIntentional {
                            self.connectionFailed("Chat Host disconnected while sending. Your saved transcript is kept. Retry the connection.")
                        }
                    }
                }
                armStartupTimeout(token: token, child: nil)
                return
            }

            let child = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
            child.executableURL = URL(fileURLWithPath: python)
            child.arguments = [workerDir.appendingPathComponent("chat_runtime.py").path]
            child.environment = childEnv
            child.standardInput = stdin; child.standardOutput = stdout; child.standardError = stderr
            let diagnostics = ChatWorkerDiagnostics()
            stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil; return }
                guard let owner = self else { return }
                reader.consume(data) { parsed in
                    guard owner.connectionToken == token, owner.process === child else { return }
                    owner.apply(parsed)
                }
            }
            stderr.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                else { diagnostics.append(data) }
            }
            child.terminationHandler = { [weak self] _ in
                // Deliver the final JSON error before reporting process exit.
                reader.finish { [weak self] in
                    guard let owner = self else { return }
                    guard owner.connectionToken == token, owner.process === child else { return }
                    owner.closeActiveConnection(terminateProcess: false)
                    let detail = diagnostics.text
                    let reason = owner.workerFailure.isEmpty
                        ? "Chat worker exited (\(child.terminationReason == .uncaughtSignal ? "signal" : "status") \(child.terminationStatus))." + (detail.isEmpty ? "" : "\n" + detail)
                        : owner.workerFailure
                    owner.connectionFailed(reason + "\nSaved chats are kept. Retry the connection.")
                }
            }
            // A listener lives in the worker that opened it; a replacement
            // starts without one, even if the old one's exit is still queued.
            remoteStatus = [:]
            attachedToPersistentHost = false
            framer = ChatLineFramer(); output = stdout; process = child
            input = try ChatOutboundWriter(handle: stdin.fileHandleForWriting) { [weak self, weak child] in
                // Apply already framed acknowledgements before restoring any
                // remaining drafts. A previous connection cannot fail this one.
                reader.finish { [weak self, weak child] in
                    guard let self, let child, self.connectionToken == token, self.process === child else { return }
                    self.input?.cancel(); self.input = nil
                    self.connectionFailed("Chat disconnected while sending. Your saved transcript is kept. Retry the connection.")
                    if child.isRunning { child.terminate() }
                }
            }
            try child.run()
            armStartupTimeout(token: token, child: child)
        } catch {
            closeActiveConnection(terminateProcess: false)
            connectionFailed("Could not start Chat: " + error.localizedDescription)
        }
    }

    private func armStartupTimeout(token: UUID, child: Process?) {
        startupTimeout?.cancel()
        let deadline = startupTimeoutSeconds
        startupTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000)) } catch { return }
            guard let self, self.connectionToken == token, !self.connected else { return }
            self.closeActiveConnection(terminateProcess: child != nil)
            self.connectionFailed("Chat worker did not become ready within \(deadline.formatted()) seconds. Saved chats are kept. Retry the connection.")
        }
    }

    private func closeActiveConnection(terminateProcess: Bool) {
        startupTimeout?.cancel(); startupTimeout = nil
        connectionToken = nil
        input?.cancel(); input = nil
        hostReadHandle?.readabilityHandler = nil
        try? hostReadHandle?.close()
        hostReadHandle = nil
        output?.fileHandleForReading.readabilityHandler = nil; output = nil
        if let previous = process {
            process = nil
            if terminateProcess && previous.isRunning { previous.terminate() }
        }
        attachedToPersistentHost = false
    }

    private func connectionFailed(_ message: String) {
        workerFailure = message
        disconnected(message)
    }

    private func clearConnectionFailure() {
        guard !workerFailure.isEmpty else { return }
        for id in Array(sessions.keys) {
            withChat(id) { if notice == workerFailure { notice = "" } }
        }
        if unselected.notice == workerFailure { unselected.notice = "" }
        workerFailure = ""
    }

    func detach() {
        guard attachedToPersistentHost else { shutdown(); return }
        intentionalDetach = true
        write(["command": "detach"])
        input?.finish()
        hostReadHandle?.readabilityHandler = nil
        try? hostReadHandle?.close()
        hostReadHandle = nil
        connectionToken = nil
        connected = false
    }

    func shutdown() {
        intentionalDetach = true
        write(["command": "shutdown"])
        input?.finish()
    }
    func refresh() { write(["command": "refresh"]) }
    func refreshPlugins() { write(["command": "plugins"]) }
    func refreshDevices() { write(["command": "remote_status"]) }
    /// The addresses remote access listens on, in the order a pairing lists
    /// them. Before it could listen on several, the Mac saved its one address
    /// as `chatRemoteHost`; that reads as a choice of one until the next choice.
    var remoteHosts: [String] {
        get {
            if let hosts = preferences.stringArray(forKey: "chatRemoteHosts") { return hosts }
            let saved = preferences.string(forKey: "chatRemoteHost")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return saved.isEmpty ? [] : [saved]
        }
        set {
            objectWillChange.send()
            preferences.set(newValue, forKey: "chatRemoteHosts")
            preferences.removeObject(forKey: "chatRemoteHost")
        }
    }
    func startRemote(hosts: [String]) {
        preferences.set(false, forKey: "chatRemoteDisabled")
        remoteHosts = hosts
        write(["command": "remote_start", "hosts": hosts, "port": 8765])
    }
    func stopRemote() {
        preferences.set(true, forKey: "chatRemoteDisabled")
        write(["command": "remote_stop"])
    }
    func autoStartRemoteIfConfigured() {
        // Before ready the worker has not read a command yet; its ready event
        // calls this again, and a second remote_start is refused as "already
        // listening".
        guard connected, !preferences.bool(forKey: "chatRemoteDisabled") else {
            return
        }
        let listening = remoteStatus["listening"] as? Bool ?? false
        guard !listening else { return }
        let hosts = remoteHosts
        guard !hosts.isEmpty else { return }
        write(["command": "remote_start", "hosts": hosts, "port": 8765])
    }
    func confirmDevice(identity: String, code: String, allow: Bool) {
        write(["command": "remote_confirm", "identity": identity, "code": code, "allow": allow])
    }
    func revokeDevice(identity: String) { write(["command": "remote_revoke", "identity": identity]) }
    func setBrowserUseEnabled(_ enabled: Bool) { write(["command": "browser_enable", "enabled": enabled]) }
    func configureComputerUse(_ executable: String) { write(["command": "plugin_configure", "executable": executable]) }
    func setComputerUseEnabled(_ enabled: Bool) { write(["command": "plugin_enable", "plugin": "peekaboo", "enabled": enabled]) }
    func startComputerUse() { write(["command": "plugin_start", "plugin": "peekaboo"]) }
    func setWebSearchEnabled(_ enabled: Bool) {
        if let paneOwner { paneOwner.setWebSearchEnabled(enabled); return }
        webSearchEnabled = enabled
        preferences.set(enabled, forKey: "chatAllowWebSearch")
        if connected { write(["command": "preferences", "webSearch": enabled]) }
        synchronizePaneMetadata()
    }
    func refreshGitStatus() {
        if connected, let stateChatID { write(["command": "git_status", "id": stateChatID, "chat": stateChatID]) }
    }
    func newChat() {
        newChat(in: selected?.workspaceSelection ?? recentFolders.first ?? NSHomeDirectory())
    }
    func newChat(in workspace: String) {
        if let paneOwner { paneOwner.newChat(in: workspace); return }
        pendingSelection = nil
        pendingSelectionRequest = nil
        let choice = selectedRoute ?? models.first
        guard let choice else { notice = "Configure a provider and refresh its models in Provider Hub."; return }
        startingChat = write(["command": "create", "choice": choice.id, "workspace": workspace])
    }
    func select(_ id: String) {
        if let paneOwner { paneOwner.select(id); return }
        if pendingSearchJump?.chat != id { pendingSearchJump = nil }
        startingChat = false
        pendingSelection = id
        let request = UUID().uuidString
        pendingSelectionRequest = request
        var command: [String: Any] = ["command": "select", "id": id, "chat": id, "request": request, "pageLimit": Self.initialPageLimit]
        if let cached = sessions[id], !cached.entries.isEmpty, let token = cached.transcriptToken {
            command["knownTranscript"] = token
        }
        if !write(command) {
            pendingSelection = nil; pendingSelectionRequest = nil
        }
    }

    /// Requests an older slice of transcript entries from the worker ahead of the
    /// earliest currently loaded row. `target` fetches back through that entry so
    /// a jump lands in one round-trip; `all` loads every remaining older row (Cmd+F).
    func loadEarlierEntries(all: Bool = false, target: String? = nil) {
        guard connected, let id = stateChatID, hasEarlierEntries else { return }
        if !all && target == nil && loadingEarlierEntries { return }
        if var state = sessions[id] {
            state.loadingEarlierEntries = true
            sessions[id] = state
        }
        var command: [String: Any] = ["command": "history_page", "id": id, "chat": id, "limit": Self.initialPageLimit]
        if let firstID = entries.first?.id { command["before"] = firstID }
        if all { command["all"] = true }
        if let target { command["target"] = target }
        if !write(command) {
            if var state = sessions[id] {
                state.loadingEarlierEntries = false
                sessions[id] = state
            }
        }
    }
    func searchTranscripts(_ query: String) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchResults = []; searchLimited = false
        guard connected else { searchRequest = nil; searchPending = false; return }
        if query.isEmpty {
            searchRequest = nil; searchPending = false
            write(["command": "search_transcripts", "query": "", "request": UUID().uuidString])
            return
        }
        let request = UUID().uuidString
        searchRequest = request; searchPending = true
        if !write(["command": "search_transcripts", "query": String(query.prefix(256)), "request": request]) {
            searchRequest = nil; searchPending = false
        }
    }
    func openSearchResult(_ result: ChatSearchResult) {
        guard !result.entry.isEmpty else { select(result.chat); return }
        if result.chat == selectedID {
            leaveHome()
            let pane = paneModel(for: result.chat)
            pane.jumpRequest = ChatJumpRequest(id: result.entry, token: (pane.jumpRequest?.token ?? 0) + 1)
        } else {
            pendingSearchJump = (result.chat, result.entry)
            select(result.chat)
        }
    }
    /// `thenStartFresh` (⌘Return) keeps the sent thread running and moves the
    /// pane to a new thread with the same model, settings, folder and Team.
    func send(thenStartFresh: Bool = false) {
        guard canSend || canSteer, let selectedID else { return }
        let command = busy ? "steer" : "send"
        let text = draft; draft = ""; notice = ""
        let files = attachments; attachments = []
        let request = UUID().uuidString
        pendingSend = (selectedID, request, text, files)
        // An update joins the running turn without stopping it, so the pane
        // stays as it is: approvals, controls and the turn clock carry on.
        setBusy(true)
        status = command == "steer" ? "Sending your update…" : "Connecting…"
        // Every chip the composer drew is the routing record; the worker
        // refuses chips drawn from a roster it no longer has.
        let mentions = ChatMentions.resolve(text, members: mentionTargets).map(\.wire)
        if !write(["command": command, "commandId": request, "id": selectedID, "chat": selectedID, "request": request, "text": text,
                   "attachments": files.map(\.request), "mentions": mentions]) {
            restorePendingSend(); if command == "send" { setBusy(false) }
        } else if thenStartFresh, command == "send" {
            startNextThread()
        }
    }

    /// The next thread, set up as the sent one was. The sent thread's session
    /// keeps its turn; the runtime creates the new one as the view.
    private func startNextThread() {
        guard let summary = selected, let route = selectedRoute else { return }
        var command: [String: Any] = ["command": "create", "choice": route.id, "workspace": summary.workspaceSelection,
                                      "effort": summary.effort, "approvalMode": summary.approvalMode ?? "manual"]
        if let speed = summary.speed, !speed.isEmpty { command["speed"] = speed }
        if let team, team.enabled {
            command["team"] = ["enabled": true, "members": team.members.map { member -> [String: Any] in
                var spec: [String: Any] = ["choice": member.choice, "name": member.name,
                                           "effort": member.effort, "responsibility": member.responsibility]
                if let speed = member.speed, !speed.isEmpty { spec["speed"] = speed }
                return spec
            }]
        }
        pendingSelection = nil; pendingSelectionRequest = nil
        write(command)
    }
    func stop() {
        guard busy, let stateChatID else { return }
        if write(["command": "stop", "id": stateChatID, "chat": stateChatID]) { interrupting = true; status = "Stopping…" }
    }
    func retry() {
        guard !busy, !branchBusy, let selectedID else { return }
        notice = ""; setBusy(true)
        if !write(["command": "retry", "id": selectedID, "chat": selectedID]) { setBusy(false) }
    }

    // Scheduled messages: the Host banks a draft and sends it at its time
    // exactly as Send would then (docs/chat-host.md, "Scheduled messages").

    /// Banks the draft as Send would take it, for the Host to send at `due`.
    /// The composer clears as after a send; a refusal puts the draft back.
    func schedule(at due: Date) { bankDraft(["due": due.timeIntervalSince1970]) }
    /// Banks the draft to go when the work it names is done (chat_schedule.condition).
    func schedule(after subject: ChatScheduleSubject, _ outcome: ChatScheduleSubject.Outcome) {
        bankDraft(["after": subject.wire(outcome)])
    }
    /// What a message in `chat` (nil: the selected one) can wait on.
    func scheduleSubjects(in chat: String?) -> [ChatScheduleSubject] {
        guard let chat, chat != stateChatID else { return ChatScheduleSubject.list(busy: busy, team: team, tasks: teamTasks) }
        let state = sessions[chat] ?? ChatSessionState()
        return ChatScheduleSubject.list(busy: state.busy, team: state.team, tasks: state.teamTasks)
    }
    func scheduleTeam(in chat: String?) -> ChatTeamSnapshot? {
        guard let chat, chat != stateChatID else { return team }
        return sessions[chat]?.team
    }
    private func bankDraft(_ timing: [String: Any]) {
        guard connected, let selectedID, pendingSchedule == nil,
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return }
        let text = draft, files = attachments, request = UUID().uuidString
        draft = ""; attachments = []; notice = ""
        pendingSchedule = (request, text, files); scheduleState.request = request
        let mentions = ChatMentions.resolve(text, members: mentionTargets).map(\.wire)
        var command: [String: Any] = ["command": "schedule", "id": selectedID, "chat": selectedID, "request": request, "text": text,
                                      "attachments": files.map(\.request), "mentions": mentions]
        command.merge(timing) { _, new in new }
        if !write(command) {
            restorePendingSchedule(); scheduleState.request = nil
        }
    }
    func scheduleState(in chat: String?) -> ChatScheduleState {
        guard let chat else { return scheduleState }
        return sessions[chat]?.schedule ?? ChatScheduleState()
    }
    func canEditScheduled(in chat: String?) -> Bool {
        guard let chat else { return draft.isEmpty && attachments.isEmpty }
        let state = sessions[chat] ?? ChatSessionState()
        return state.draft.isEmpty && state.attachments.isEmpty
    }
    func refreshSchedule(in chat: String) { scheduleCommand("schedule_list", in: chat) }
    func reschedule(_ item: ChatScheduledMessage, at due: Date, in chat: String? = nil) {
        scheduleCommand("schedule_edit", in: chat, item: item, due: due)
    }
    /// Makes a banked message wait on work instead of its time or its earlier condition.
    func reschedule(_ item: ChatScheduledMessage, after subject: ChatScheduleSubject, _ outcome: ChatScheduleSubject.Outcome, in chat: String? = nil) {
        scheduleCommand("schedule_edit", in: chat, item: item, after: subject.wire(outcome))
    }
    func cancelScheduled(_ item: ChatScheduledMessage, in chat: String? = nil) {
        scheduleCommand("schedule_cancel", in: chat, item: item)
    }
    /// Sends a banked message now, as an ordinary Send.
    func sendScheduledNow(_ item: ChatScheduledMessage, in chat: String? = nil) {
        scheduleCommand("schedule_send", in: chat, item: item)
    }
    /// Puts a banked message back in the empty composer and cancels it. The
    /// cancel deletes the Host's copies of its files, so the composer attaches
    /// copies of its own first.
    @discardableResult
    func editScheduled(_ item: ChatScheduledMessage, in chat: String? = nil) -> Bool {
        guard connected, let owner = chat ?? stateChatID, canEditScheduled(in: owner) else { return false }
        return withChat(owner) { restoreScheduledDraft(item) }
    }
    private func restoreScheduledDraft(_ item: ChatScheduledMessage) -> Bool {
        var copies: [URL] = []
        do {
            for file in item.attachments {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderHub-scheduled/" + file.id, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let copy = folder.appendingPathComponent(file.name)
                try? FileManager.default.removeItem(at: copy)
                try FileManager.default.copyItem(at: URL(fileURLWithPath: file.path), to: copy)
                copies.append(copy)
            }
        } catch {
            let refusal = "Could not keep this message's attachments: " + error.localizedDescription
            scheduleState.notice = refusal; notice = refusal
            return false
        }
        guard scheduleCommand("schedule_cancel", item: item) else { return false }
        draft = item.text
        addAttachments(copies)
        return true
    }
    @discardableResult
    private func scheduleCommand(_ command: String, in chat: String? = nil, item: ChatScheduledMessage? = nil, due: Date? = nil,
                                 after: [String: Any]? = nil) -> Bool {
        guard connected, let owner = chat ?? stateChatID else { return false }
        let request = UUID().uuidString
        withChat(owner) {
            var state = scheduleState
            state.request = request; state.notice = nil
            scheduleState = state
            if item != nil { notice = "" }
        }
        var message: [String: Any] = ["command": command, "id": owner, "chat": owner, "request": request]
        if let item { message["scheduled"] = item.id }
        if let due { message["due"] = due.timeIntervalSince1970 }
        if let after { message["after"] = after }
        guard !write(message) else { return true }
        withChat(owner) {
            var state = scheduleState
            state.request = nil; state.notice = "Could not reach Chat."
            scheduleState = state
        }
        return false
    }
    private func restorePendingSchedule() {
        guard let pendingSchedule else { return }
        draft = draft.isEmpty ? pendingSchedule.text : pendingSchedule.text + "\n\n" + draft
        attachments = pendingSchedule.attachments + attachments
        self.pendingSchedule = nil
    }
    func setRoute(_ choiceID: String) {
        guard !interrupting, !branchBusy, teamRequest == nil, team?.enabled != true, let choice = models.first(where: { $0.id == choiceID }) else { return }
        configure(["choice": choice.id])
    }
    func setSelection(_ choiceID: String, effort: String, speed: String? = nil) {
        guard !interrupting, !branchBusy, teamRequest == nil, team?.enabled != true, let choice = models.first(where: { $0.id == choiceID }) else { return }
        var fields: [String: Any] = ["choice": choice.id, "effort": effort]
        if let speed { fields["speed"] = speed }
        configure(fields)
    }
    private func configure(_ fields: [String: Any]) {
        var command = fields; command["command"] = "configure"
        if let stateChatID { command["id"] = stateChatID; command["chat"] = stateChatID }
        write(command)
    }
    func setEffort(_ effort: String, speed: String? = nil) {
        guard !interrupting, !branchBusy, teamRequest == nil, team?.enabled != true else { return }
        var fields: [String: Any] = ["effort": effort]
        if let speed { fields["speed"] = speed }
        configure(fields)
    }
    func setApprovalMode(_ mode: String, chat: String? = nil, workspace: String? = nil) {
        guard let owner = chat ?? stateChatID else { return }
        withChat(owner) {
            guard workspace == nil || selected?.workspaceSelection == workspace else {
                notice = "The chat's workspace changed. Choose its approval mode again."
                return
            }
            if !interrupting && !branchBusy {
                var fields: [String: Any] = ["approvalMode": mode]
                if let workspace { fields["expectedWorkspace"] = workspace }
                configure(fields)
            }
        }
    }
    func setFolder(_ path: String) { guard !busy, !branchBusy, selected?.workspaceSelection != path else { return }; configure(["workspace": path]) }
    func project(_ id: String?) -> ChatProject? { namedProjects.first { $0.id == id } }

    func createProject(_ name: String, _ folders: [String], finish: @escaping (String?) -> Void) {
        let owner = selectedID
        let selection = selected?.workspaceSelection
        projectRequest(["command": "create_project", "name": name, "folders": folders]) { [weak self] project, notice in
            if let project, let self, self.selectedID == owner, self.selected?.workspaceSelection == selection {
                self.setFolder(project)
            }
            finish(notice)
        }
    }

    func updateProject(_ group: ChatWorkspaceGroup, name: String, folders: [String], finish: @escaping (String?) -> Void) {
        projectRequest(["command": "update_project", "project": group.id, "expectedFolders": group.folders,
                        "name": name, "folders": folders]) { _, notice in finish(notice) }
    }

    func deleteProject(_ group: ChatWorkspaceGroup, finish: @escaping (String?) -> Void) {
        projectRequest(["command": "delete_project", "project": group.id, "expectedFolders": group.folders,
                        "expectedChats": group.chats.map(\.id)]) { _, notice in finish(notice) }
    }

    private func projectRequest(_ command: [String: Any], finish: @escaping (String?, String?) -> Void) {
        let request = UUID().uuidString
        let root = rootModel
        var message = command
        message["request"] = request
        root.projectRequests[request] = finish
        if !root.write(message) {
            root.projectRequests.removeValue(forKey: request)?(nil, "Chat is disconnected.")
        }
    }
    func environment(for folder: String) -> [String: String]? {
        workspaceEnvironments.filter { row in
            guard let root = row["root"] else { return false }
            return folder == root || folder.hasPrefix(root + "/")
        }.max { ($0["root"] ?? "").count < ($1["root"] ?? "").count }
    }
    var pickerFolders: [String] {
        let root = selected.flatMap { environment(for: $0.workspace) }?["root"]
        return recentFolders.filter { environment(for: $0)?["root"] == root }
    }

    func registerEnvironment(kind: String, name: String, root: String, owner: String?) {
        var command: [String: Any] = ["command": "register_environment", "kind": kind, "name": name, "root": root,
                                      "select": owner == selectedID && !models.isEmpty && !busy && !branchBusy]
        if let owner { command["chat"] = owner }
        write(command)
    }
    func forgetEnvironment(root: String) { write(["command": "forget_environment", "root": root]) }

    func detachFolder(from workspace: String, _ folder: String) {
        guard connected, !branchBusy else { return }
        write(["command": "detach_workspace", "workspace": workspace, "folder": folder])
    }
    func chooseFolder() {
        let owner = selectedID
        let picker = NSOpenPanel(); picker.canChooseDirectories = true; picker.canChooseFiles = false
        picker.allowsMultipleSelection = false; picker.prompt = "Use folder"
        if let path = selected?.workspace, path.hasPrefix("/") { picker.directoryURL = URL(fileURLWithPath: path) }
        if picker.runModal() == .OK, let url = picker.url {
            if let owner { withChat(owner) { setFolder(url.path) } }
            else if selectedID == nil { setFolder(url.path) }
        }
    }
    func decideApproval(allow: Bool, target: ChatApproval? = nil) {
        guard let request = target ?? approval, let owner = request.chat ?? stateChatID else { return }
        withChat(owner) {
            guard approval?.id == request.id else { return }
            if write(["command": "approve", "commandId": "approve:" + request.id, "id": request.id, "chat": owner, "allow": allow]) {
                approval = nil; status = allow ? "Working…" : "Denied"
            }
        }
    }
    func answerQuestion(_ question: ChatQuestionRecord, answers: [String: [String]], dismiss: Bool = false) {
        guard let owner = stateChatID, connected else { return }
        write(["command": "answer_question", "commandId": "answer:" + question.id, "chat": owner, "question_id": question.id,
               "answers": answers, "dismiss": dismiss])
    }
    /// Shelves a running helper: it keeps working in the background and this
    /// chat carries on without waiting for it. The call id names the running
    /// row, so a click that has gone stale is ignored by the worker rather
    /// than shelving whatever happens to be running now. In a Team the
    /// member's id says which member's helper to shelve.
    func backgroundDelegate(_ entry: ChatEntry) {
        guard let owner = stateChatID, connected else { return }
        var command: [String: Any] = ["command": "background_delegate", "id": owner, "chat": owner, "call": entry.id]
        if let memberID = entry.memberID { command["memberID"] = memberID }
        write(command)
    }
    /// Stops one helper only (a Fleet member, docs/chat-fleet.md): the turn
    /// that delegated it, and its other helpers, carry on.
    func stopHelper(_ agentID: String) {
        guard let owner = stateChatID, connected else { return }
        write(["command": "stop_helper", "id": owner, "chat": owner, "agent": agentID])
    }
    func chooseAttachments() {
        let owner = selectedID
        let picker = NSOpenPanel(); picker.canChooseFiles = true; picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true; picker.prompt = "Attach"
        if picker.runModal() == .OK, let owner { withChat(owner) { addAttachments(picker.urls) } }
    }
    func addAttachments(_ urls: [URL]) {
        guard stateChatID != nil else { return }
        for url in urls {
            guard attachments.count < 8 else { notice = "Attach up to eight files per message."; return }
            if attachments.contains(where: { $0.path == url.path }) { continue }
            do {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard values.isRegularFile == true, let size = values.fileSize, size <= 8 * 1024 * 1024 else {
                    notice = "Choose a regular file of up to 8 MiB."; continue
                }
                let ext = url.pathExtension.lowercased()
                let image = ["png", "jpg", "jpeg", "gif", "webp"].contains(ext)
                var text: String?
                if ext == "pdf" {
                    guard let document = PDFDocument(url: url), let content = document.string, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        notice = "This PDF has no extractable text. Attach images of its pages instead."; continue
                    }
                    guard content.count <= 200_000 else { notice = "Choose a PDF with less than 200,000 characters of text."; continue }
                    text = content
                }
                attachments.append(ChatAttachment(id: UUID().uuidString, name: url.lastPathComponent,
                    path: url.path, kind: image ? "image" : "file", size: size, extractedText: text))
                notice = ""
            } catch { notice = "Could not attach \(url.lastPathComponent): \(error.localizedDescription)" }
        }
    }
    func removeAttachment(_ id: String) { attachments.removeAll { $0.id == id } }
    func rename(_ id: String, title: String) { write(["command": "rename", "id": id, "chat": id, "title": title]) }

    // The Tasks board, as far as Code takes part in it: putting a chat on the
    // board and taking it off. The board's own commands go through
    // tasksCommand from ChatTasksModel.

    func isOnBoard(_ chat: String?) -> Bool { chat.map { rootModel.boardChats.contains($0) } ?? false }
    /// "Show on Tasks board" / "Remove from Tasks board". The chat is
    /// untouched either way, except that a chat without a Team on becomes a
    /// one-seat Team when it joins (the Host does that, while it is idle).
    func setOnBoard(_ chat: String, _ on: Bool) {
        if let paneOwner { paneOwner.setOnBoard(chat, on); return }
        let request = UUID().uuidString
        boardRequests[request] = chat
        if !write(["command": on ? "board_add" : "board_remove", "chat": chat, "request": request]) {
            boardRequests[request] = nil
            withChat(chat) { notice = "Chat is disconnected." }
        }
    }
    /// A task for this chat's Team, written in Lanes' composer. A Team on the
    /// Tasks board takes it through the board, which posts it once the Team is
    /// free; any other Team's task list gains the row, as the inspector adds
    /// one. Nobody is interrupted. A refusal puts the draft back.
    func addTeamTask(title: String, detail: String, owner: String) {
        guard connected, team?.enabled == true, let chat = stateChatID, sessions[chat]?.pendingTask == nil else { return }
        let request = UUID().uuidString, board = isOnBoard(chat)
        var command: [String: Any] = ["title": title, "detail": detail, "owner": owner, "request": request]
        let files = board ? attachments : []
        if board {
            command["command"] = "task_create"; command["team"] = chat; command["references"] = files.map(\.request)
            rootModel.boardRequests[request] = chat
        } else {
            command["command"] = "team_task_user"; command["id"] = chat; command["chat"] = chat
        }
        notice = ""; teamTasksNotice = ""
        let text = draft
        guard write(command) else { rootModel.boardRequests[request] = nil; notice = "Chat is disconnected."; return }
        storage.sessions[chat]?.pendingTask = (request, title, text, files)
        draft = ""
        if board { attachments = [] }
    }
    /// The Host took the task, or said why not.
    func settleTask(refused: Bool) {
        guard let chat = stateChatID, let pending = sessions[chat]?.pendingTask else { return }
        guard refused || isOnBoard(chat) || teamTasks.contains(where: { $0.title == pending.title }) else { return }
        storage.sessions[chat]?.pendingTask = nil
        guard refused else { return }
        draft = draft.isEmpty ? pending.text : pending.text + "\n\n" + draft
        attachments = pending.attachments + attachments
    }
    /// One line to the worker for the Tasks board (PLAN section 15.3).
    @discardableResult func tasksCommand(_ command: [String: Any]) -> Bool {
        if let paneOwner { return paneOwner.tasksCommand(command) }
        return write(command)
    }
    private func consumeTasksBoard(_ event: [String: Any]) {
        if let teams = event["teams"] as? [[String: Any]] {
            let members = teams.compactMap { $0["chat"] as? String }
            if members != boardChats { boardChats = members }
        }
        if let request = event["request"] as? String, let chat = boardRequests.removeValue(forKey: request) {
            let refusal = event["notice"] as? String ?? ""
            withChat(chat) {
                if !refusal.isEmpty { notice = refusal }
                if sessions[chat]?.pendingTask?.request == request { settleTask(refused: !refusal.isEmpty) }
            }
        }
    }
    func delete(_ id: String) { guard !isActive(id) else { return }; write(["command": "delete", "id": id, "chat": id]) }

    private func setBusy(_ value: Bool) {
        // An update joins the running turn, which stays busy. Only the
        // idle→working edge starts a new clock.
        if value && !busy {
            turnStartedAt = uptime()
            // The last turn's closing line does not describe this one.
            if let stateChatID { storage.sessions[stateChatID]?.lastLine = ""; storage.sessions[stateChatID]?.lastMoment = nil }
        }
        if !value { turnStartedAt = nil; interrupting = false }
        busy = value
    }
    private func restorePendingSend() {
        guard let pendingSend else { return }
        draft = draft.isEmpty ? pendingSend.text : pendingSend.text + "\n\n" + draft
        attachments = pendingSend.attachments + attachments
        self.pendingSend = nil
    }
    private func withChat<T>(_ id: String, _ operation: () -> T) -> T {
        let previous = routedChatID; routedChatID = id
        defer { routedChatID = previous }
        return operation()
    }
    /// A transport failure settles every owner, including unacknowledged input
    /// in hidden chats. Accepted input has already cleared its pending record.
    func disconnected(_ message: String) {
        connected = false
        let pendingProjects = projectRequests.values
        projectRequests.removeAll()
        for finish in pendingProjects { finish(nil, message) }
        workerFailure = message
        // The remote listener ran inside the worker that just went away.
        remoteStatus = [:]
        pendingSelection = nil; pendingSelectionRequest = nil; startingChat = false
        desktopSubscribed = []
        for task in nativeTasks.values { task.cancel() }
        nativeTasks.removeAll()
        for id in Array(sessions.keys) {
            withChat(id) {
                let orphaned = runningProcessCount > 0
                storage.sessions[id]?.transcriptToken = nil
                restorePendingSend(); restorePendingSchedule(); settleTask(refused: true); setBusy(false); approval = nil
                if scheduleState.request != nil { scheduleState.request = nil }
                resetInspector(clearSessions: true); notice = message
                // Only an orderly worker shutdown is known to end them.
                if orphaned { processesNotice = "Chat disconnected while background processes were running. They may still be running." }
            }
        }
        unselected.notice = message; objectWillChange.send(); synchronizePaneMetadata()
    }
    @discardableResult private func write(_ message: [String: Any]) -> Bool {
        if let commandSink { return commandSink(message) }
        return input?.submit(message) ?? false
    }
    private func decode<T: Decodable>(_ type: T.Type, _ raw: Any?) -> T? {
        guard let raw, JSONSerialization.isValidJSONObject(raw), let data = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
    /// `key` of the event being consumed, decoded from the worker's own bytes.
    /// JSONSerialization drops a string's leading U+FEFF, which would rename a
    /// Team member, so every chip drawn for it was refused, or move a recorded
    /// tag off its text. JSONDecoder keeps every character, so the payloads the
    /// `@Name` contract compares exactly (the roster and transcript) use this.
    func payload<T: Decodable>(_ type: T.Type, _ key: String) throws -> T? {
        if let value = preparedFields[key] as? T { return value }
        let decoder = JSONDecoder()
        decoder.userInfo[ChatEventKey.field] = key
        return try decoder.decode(ChatEventField<T>.self, from: eventLine).value
    }
    private func decodeApproval(_ raw: Any?) -> ChatApproval? {
        guard var approval = decode(ChatApproval.self, raw) else { return nil }
        approval.chat = stateChatID
        return approval
    }
    func consume(_ data: Data) {
        for line in framer.lines(appending: data) {
            if let parsed = ChatParsedEvent(line: line) { apply(parsed) }
        }
    }

    func apply(_ parsed: ChatParsedEvent) {
            let event = parsed.event
            eventLine = parsed.line
            preparedFields = parsed.fields
            defer {
                preparedFields = [:]; eventLine = Data()
                if ["ready", "catalogue", "plugins", "remote", "tasks_board"].contains(event["event"] as? String ?? "") { synchronizePaneMetadata() }
            }
            if let seq = event["seq"] as? Int {
                lastHostSeq = max(lastHostSeq ?? seq, seq)
            }
            switch event["event"] as? String {
            case "host":
                let resumed = event["resumed"] as? Bool ?? false
                lastHostResumed = resumed
                hostGeneration = event["generation"] as? String
                hostPID = event["pid"] as? Int
                if !resumed, let cursor = event["cursor"] as? Int {
                    lastHostSeq = cursor
                }
                let buildObj = event["build"] as? [String: Any]
                let remoteVersion = buildObj?["version"] as? String ?? "unknown"
                let remoteBuild = buildObj?["build"] as? String
                hostBuild = (remoteVersion, remoteBuild)
                if let expected = expectedAppBuild() {
                    let matches = (remoteBuild != nil && remoteVersion == expected.version && remoteBuild == expected.build)
                    hostBuildMismatch = !matches
                    if !matches {
                        let label = remoteBuild.map { "\(remoteVersion) (build \($0))" } ?? remoteVersion
                        hostBuildMismatchNotice = "Connected to an older Chat Host build (\(label)) because it still has active work. Finish or stop that work, then quit and reopen Provider Hub to switch to the current build."
                        if !attemptedMismatchRetire,
                           let bridge, let python = bridge.python {
                            let hostScript = bridge.helper.deletingLastPathComponent().appendingPathComponent("chat_host.py")
                            if FileManager.default.fileExists(atPath: hostScript.path) {
                                attemptedMismatchRetire = true
                                let env = bridge.workerEnvironment
                                resumeHostCursor = nil
                                detach()
                                Task { @MainActor [weak self] in
                                    _ = await ChatHostSocket.stopIfIdle(python: python, script: hostScript.path, environment: env)
                                    await self?.start()
                                }
                                return
                            }
                        }
                        notice = hostBuildMismatchNotice
                    } else {
                        attemptedMismatchRetire = false
                        hostBuildMismatchNotice = ""
                    }
                } else {
                    hostBuildMismatch = false
                    hostBuildMismatchNotice = ""
                }
            case "command_receipt":
                let status = event["status"] as? String ?? ""
                if status == "conflict" || status == "uncertain",
                   let message = (event["message"] as? String) ?? (event["error"] as? String), !message.isEmpty {
                    notice = message
                }
            case "host_detached":
                let reason = event["reason"] as? String ?? "detached"
                let savedGen = hostGeneration
                let savedSeq = lastHostSeq
                closeActiveConnection(terminateProcess: false)
                if reason == "overflow" {
                    if let savedGen, let savedSeq { resumeHostCursor = (savedGen, savedSeq) }
                    disconnected("Reconnecting to Chat…")
                    Task { await self.start() }
                } else if reason == "superseded" {
                    intentionalDetach = true
                    disconnected("Another Provider Hub window attached to Chat.")
                } else if reason != "detached" {
                    connectionFailed("Chat Host stopped (\(reason)). Saved chats are kept. Retry the connection.")
                }
            case "host_rejected":
                let message = event["message"] as? String ?? "The Chat Host refused the connection."
                closeActiveConnection(terminateProcess: false)
                connectionFailed(message)
            case "host_error":
                if let message = event["message"] as? String, !message.isEmpty { notice = message }
            case "ready":
                startupTimeout?.cancel(); startupTimeout = nil; clearConnectionFailure()
                connected = true
                if hostBuildMismatch, !hostBuildMismatchNotice.isEmpty {
                    notice = hostBuildMismatchNotice
                }
                // The Host publishes the board only after a client asks, and
                // Code needs its membership ("Show on Tasks board"), so every
                // worker start asks once.
                write(["command": "tasks_subscribe"])
                write(["command": "preferences", "webSearch": webSearchEnabled])
                let needed = (observedChats.count == 1 && observedChats.first == selectedID) ? Set<String>() : observedChats
                desktopSubscribed = needed
                if !needed.isEmpty {
                    var command: [String: Any] = ["command": "subscribe", "client": "desktop", "chats": needed.sorted(), "pageLimit": Self.initialPageLimit]
                    if let selectedID, needed.contains(selectedID), !(sessions[selectedID]?.entries.isEmpty ?? true) {
                        command["known"] = [selectedID]
                    }
                    write(command)
                }
                autoStartRemoteIfConfigured()
            case "tasks_board", "tasks_archive":
                // Board events carry no `chat` key: Code keeps membership and
                // its own refusals; the board's model gets the rest.
                if event["event"] as? String == "tasks_board" { consumeTasksBoard(event) }
                onTasksEvent?(event)
            case "plugins":
                browserUseEnabled = event["browserUse"] as? Bool ?? false
                pluginStatus = event["plugins"] as? [[String: Any]] ?? []
                pluginNotice = event["notice"] as? String ?? ""
                pluginStarting = event["starting"] as? Bool ?? false
                computerUseDependency = event["computerUseDependency"] as? [String: Any] ?? [:]
            case "remote":
                remoteStatus = event["status"] as? [String: Any] ?? [:]
                remoteNotice = event["notice"] as? String ?? ""
            case "native_action":
                guard let id = event["id"] as? String, let chat = event["chat"] as? String,
                      nativeTasks[id] == nil else { return }
                nativeTasks[id] = Task { [weak self] in
                    guard let self else { return }
                    let result: [String: Any]
                    if let handler = self.nativeActionHandler { result = await handler(event) }
                    else { result = ["content": [["type": "text", "text": "Open the Chat window to use its browser."]],
                                     "is_error": true, "summary": "Browser unavailable", "changed_files": []] }
                    if !Task.isCancelled { self.write(["command": "native_result", "id": id, "chat": chat, "result": result]) }
                    self.nativeTasks[id] = nil
                }
            case "native_cancel":
                guard let id = event["id"] as? String, let chat = event["chat"] as? String else { return }
                nativeTasks[id]?.cancel(); nativeTasks[id] = nil
                nativeCancelHandler?(id, chat)
            case "catalogue":
                models = (try? payload([ChatRoute].self, "models")) ?? []; recentFolders = event["folders"] as? [String] ?? []
                workspaceEnvironments = event["environments"] as? [[String: String]] ?? []
                workspaceProjects = (event["projects"] as? [String: [String]]) ?? [:]
                namedProjects = (try? payload([ChatProject].self, "namedProjects")) ?? []
                contextLimit = selectedRoute?.context; notice = ""
            case "project_created", "project_changed":
                guard let request = event["request"] as? String else { return }
                projectRequests.removeValue(forKey: request)?(event["project"] as? String, event["notice"] as? String)
            case "chats":
                let previous = Dictionary(uniqueKeysWithValues: chats.map { ($0.id, $0.workspace) })
                let listed = (try? payload([ChatSummary].self, "chats")) ?? []
                // Before the rows are drawn. This covers what no entry said: a
                // question asked before this window, or settled as a Host restarted.
                for chat in listed {
                    guard let open = chat.pendingQuestions.map(Set.init), open != storage.sessions[chat.id]?.openQuestions ?? [] else { continue }
                    storage.sessions[chat.id, default: ChatSessionState()].openQuestions = open
                }
                if listed != chats {
                    chats = listed
                    for pane in paneModels.values { pane.chats = listed }
                }
                var contextTargets = observedChats
                if let selectedID { contextTargets.insert(selectedID) }
                for id in contextTargets {
                    withChat(id) {
                        if let limit = selectedRoute?.context, contextLimit != limit { contextLimit = limit }
                    }
                }
                for chat in chats where previous[chat.id] != nil && previous[chat.id] != chat.workspace {
                    withChat(chat.id) {
                        gitStatus = nil; gitChanges = nil; gitChangesLoading = false; gitOverview = ChatGitOverviewState(); branches = nil; branchesLoading = false
                        changesRequest = nil; changesRefreshPending = false; branchesRefreshPending = false
                        if !branchBusy { branchesRequest = nil }
                    }
                }
                let remaining = Set(chats.map(\.id))
                for id in previous.keys where !remaining.contains(id) && !isActive(id) { sessions[id] = nil; sideRequests[id] = nil }
                if !unreadChats.isSubset(of: remaining) { unreadChats.formIntersection(remaining) }
            case "transcript_search":
                guard event["request"] as? String == searchRequest else { return }
                searchResults = (try? payload([ChatSearchResult].self, "results")) ?? []
                searchLimited = event["limited"] as? Bool ?? false
                searchPending = false
            case "snapshot":
                guard let id = event["chat"] as? String, isObserved(id) else { return }
                withChat(id) { applySnapshot(event) }
            case "selection_rejected":
                guard event["id"] as? String == pendingSelection,
                      event["request"] as? String == pendingSelectionRequest else { return }
                pendingSelection = nil; pendingSelectionRequest = nil
                pendingSearchJump = nil
                notice = event["message"] as? String ?? "Could not open that chat."
            case "selected":
                let id = event["id"] as? String
                if let pendingSelection, id != pendingSelection { return }
                let wasUnselected = selectedID == nil
                // The Host also republishes the chat already open, which
                // answers neither request and leaves Home where it is.
                let opened = pendingSelection != nil || startingChat && id != nil && id != selectedID
                pendingSelection = nil; pendingSelectionRequest = nil
                selectedID = id; applySnapshot(event)
                if opened { startingChat = false; leaveHome() }
                // Preserve anything typed or attached during cold startup before
                // the initial chat selection arrived from the worker.
                if wasUnselected, let id {
                    if !storage.unselected.draft.isEmpty, (storage.sessions[id]?.draft.isEmpty ?? true) {
                        var state = storage.sessions[id] ?? ChatSessionState()
                        state.draft = storage.unselected.draft
                        storage.sessions[id] = state
                        storage.unselected.draft = ""
                    }
                    if !storage.unselected.attachments.isEmpty, (storage.sessions[id]?.attachments.isEmpty ?? true) {
                        var state = storage.sessions[id] ?? ChatSessionState()
                        state.attachments = storage.unselected.attachments
                        storage.sessions[id] = state
                        storage.unselected.attachments = []
                    }
                }
                trimTranscriptCache()
                if let pending = pendingSearchJump, pending.chat == id {
                    pendingSearchJump = nil
                    let pane = paneModel(for: pending.chat)
                    pane.jumpRequest = ChatJumpRequest(id: pending.entry, token: (pane.jumpRequest?.token ?? 0) + 1)
                }
            default:
                if let chat = event["chat"] as? String { withChat(chat) { consumeChatEvent(event) } }
                else if ["error", "notice", "rejected"].contains(event["event"] as? String ?? "") {
                    // Transport/catalogue errors have no execution owner. They
                    // must not stop or restore another chat's submitted input.
                    notice = event["message"] as? String ?? "Chat failed."
                    startingChat = false
                    if !connected && event["event"] as? String == "error" { workerFailure = notice }
                }
            }
    }

    private func applySnapshot(_ event: [String: Any]) {
        let unchanged = event["entriesUnchanged"] as? Bool == true
        let incomingToken = event["transcriptToken"] as? String
        if unchanged, let incomingToken, let id = stateChatID,
           sessions[id]?.transcriptToken == incomingToken, !(sessions[id]?.entries.isEmpty ?? true) {
            // Cached entries already match the worker's current transcript.
        } else {
            let decoded = (try? payload([ChatEntry].self, "entries")) ?? []
            entries = decoded
            // The list knows of a question older than these rows.
            if let id = stateChatID {
                storage.sessions[id]?.openQuestions = Set(chats.first { $0.id == id }?.pendingQuestions
                    ?? decoded.compactMap { $0.question?.status == "pending" ? $0.question?.id : nil })
            }
            let total = event["totalEntries"] as? Int ?? decoded.count
            let earlier = event["hasEarlier"] as? Bool ?? false
            if let id = stateChatID {
                storage.sessions[id]?.transcriptToken = incomingToken
                storage.sessions[id]?.hasEarlierEntries = earlier
                storage.sessions[id]?.loadingEarlierEntries = false
                storage.sessions[id]?.totalEntriesCount = total
            }
        }
        if let id = stateChatID, !(sessions[id]?.entries.isEmpty ?? true) { noteTranscriptAccess(id) }
        tokenUsage = event["usage"] as? Int; contextLimit = selectedRoute?.context
        if let current = event["busy"] as? Bool { setBusy(current) }
        if let current = event["interrupting"] as? Bool { interrupting = current }
        if let current = event["status"] as? String { status = current }
        if event.keys.contains("approval") {
            if var decoded = preparedFields["approval"] as? ChatApproval {
                decoded.chat = stateChatID
                approval = decoded
            } else {
                approval = decodeApproval(event["approval"])
            }
        }
        if !busy || interrupting { approval = nil }
        if let pendingSend, entries.contains(where: { $0.kind == "user" && $0.clientRequest == pendingSend.request }) { self.pendingSend = nil }
    }

    private func consumeChatEvent(_ event: [String: Any]) {
        switch event["event"] as? String {
        case "entry":
            guard let entry = try? payload(ChatEntry.self, "entry") else { return }
            if entry.kind == "user", let pendingSend, entry.clientRequest == pendingSend.request { self.pendingSend = nil }
            // Before the pane check: a chat in no pane asks and finishes too.
            // The line is written straight to storage, so it redraws nothing.
            noteQuestion(entry)
            if entry.kind == "question", let question = entry.question, question.status == "pending" {
                raise(.question, question.questions.first?.question ?? "")
            } else if ["assistant", "error"].contains(entry.kind), !entry.text.isEmpty, let stateChatID {
                storage.sessions[stateChatID, default: ChatSessionState()].lastLine = ChatAttention.line(String(entry.text.prefix(600)))
            }
            if let id = stateChatID { storage.sessions[id]?.transcriptToken = nil }
            guard isObserved(stateChatID) else {
                if let id = stateChatID { storage.sessions[id]?.entries = [] }
                return
            }
            if let index = entries.lastIndex(where: { $0.id == entry.id }) { entries[index] = entry } else { entries.append(entry) }
        case "delta":
            guard isObserved(stateChatID), let id = event["id"] as? String else { return }
            applyDelta(id: id, event: event)
        case "history_page":
            guard isObserved(stateChatID), let id = stateChatID else { return }
            let older = (try? payload([ChatEntry].self, "entries")) ?? []
            let currentEntries = entries
            let existingIDs = Set(currentEntries.map(\.id))
            let uniqueOlder = older.filter { !existingIDs.contains($0.id) }
            let total = event["totalEntries"] as? Int ?? (uniqueOlder.count + currentEntries.count)
            let earlier = event["hasEarlier"] as? Bool ?? false
            storage.sessions[id]?.hasEarlierEntries = earlier
            storage.sessions[id]?.loadingEarlierEntries = false
            storage.sessions[id]?.totalEntriesCount = total
            if !uniqueOlder.isEmpty {
                entries = uniqueOlder + currentEntries
            }
            if let target = event["target"] as? String {
                let pane = paneModel(for: id)
                pane.jumpRequest = ChatJumpRequest(id: target, token: (pane.jumpRequest?.token ?? 0) + 1)
            }
        case "approval":
            let previous = approval?.id
            approval = decodeApproval(event["approval"])
            if approval != nil { status = "Needs approval" }
            approvalArrived(since: previous)
        case "state":
            let wasBusy = busy, previous = approval?.id
            setBusy(event["busy"] as? Bool ?? false); status = event["status"] as? String ?? "Ready"
            if busy, !isObserved(stateChatID), let id = stateChatID {
                storage.sessions[id]?.transcriptToken = nil
                storage.sessions[id]?.entries = []
            }
            interrupting = event["interrupting"] as? Bool ?? (busy && interrupting)
            if event.keys.contains("usage") { tokenUsage = event["usage"] as? Int }
            if event.keys.contains("approval") { approval = decodeApproval(event["approval"]) }
            if !busy || (event["interrupting"] as? Bool == true) { approval = nil }
            approvalArrived(since: previous)
            if wasBusy, !busy { turnEnded(status) }
        case "error":
            let message = event["message"] as? String ?? "Chat failed."
            if !connected { workerFailure = message }
            let wasBusy = busy
            restorePendingSend(); notice = message; setBusy(false); approval = nil
            if wasBusy { raise(.failed, message) }
        case "rejected":
            restorePendingSend(); notice = event["message"] as? String ?? "The update was not accepted."
            setBusy(event["busy"] as? Bool ?? false); interrupting = event["interrupting"] as? Bool ?? false
        case "notice": notice = event["message"] as? String ?? ""
        case "scheduled":
            // The chat's whole list replaces this copy. An answer to this
            // window's own command settles it, and a refusal says why.
            var state = scheduleState
            if let rows = try? payload([ChatScheduledMessage].self, "scheduled") { state.messages = rows }
            let request = event["request"] as? String, refusal = event["notice"] as? String
            if let pending = pendingSchedule, pending.request == request {
                if refusal == nil { pendingSchedule = nil } else { restorePendingSchedule() }
            }
            if request != nil, request == state.request {
                state.request = nil; state.notice = refusal
                if let refusal { notice = refusal }
            }
            scheduleState = state
        case "git_status":
            if let workspace = event["workspace"] as? String, workspace != selected?.workspace { return }
            let status = preparedFields["status"] as? ChatGitStatus
            if status != gitStatus { gitStatus = status }
        case "git_overview", "git_pull_requests": consumeGitOverview(event)
        default: consumeInspector(event, changes: preparedFields["changes"] as? ChatChanges)
        }
    }

    private func applyDelta(id: String, event: [String: Any]) {
        guard let chatID = stateChatID, var state = sessions[chatID],
              let index = state.entries.lastIndex(where: { $0.id == id }) else { return }
        let updated = streamedText(state.entries[index].text, event: event, baseOffset: state.entries[index].textOffset ?? 0)
        guard updated != state.entries[index].text else { return }
        state.transcriptToken = nil
        state.entries[index].text = updated
        state.transcriptVersion &+= 1
        state.lastDeltaEntryID = id
        state.lastDeltaVersion = state.transcriptVersion
        let owner = paneOwner ?? self
        owner.invalidateSession(chatID, rowChanged: false, kind: .textDelta)
        sessions[chatID] = state
    }

    /// Offset is the start of the chunk in Python Unicode code points. A
    /// selection snapshot can already contain some or all of a queued chunk.
    func streamedText(_ current: String, event: [String: Any], baseOffset: Int = 0) -> String {
        let delta = event["text"] as? String ?? ""
        guard let offset = event["offset"] as? Int else { return current + delta }
        guard offset >= 0 else { return current }
        let overlap = current.unicodeScalars.count + baseOffset - offset
        guard overlap >= 0 else {
            // Request a fresh snapshot if a stream chunk arrives across a gap.
            if let stateChatID, isObserved(stateChatID) {
                let owner = paneOwner ?? self
                write(["command": "subscribe", "client": "desktop", "chats": owner.observedChats.union([stateChatID]).sorted()])
            }
            return current
        }
        return current + String(String.UnicodeScalarView(delta.unicodeScalars.dropFirst(overlap)))
    }

    @discardableResult func inspectorCommand(_ command: [String: Any]) -> Bool {
        var command = command
        if let owner = command["id"] as? String ?? stateChatID { command["chat"] = owner }
        return write(command)
    }

    /// The user's reaction on a message, or its withdrawal. The worker answers
    /// with the updated entry, which replaces the row like any other entry event.
    func react(_ entry: ChatEntry, emoji: String, remove: Bool = false) {
        guard connected, let owner = stateChatID else { return }
        inspectorCommand(["command": "react", "id": owner, "entry": entry.id, "emoji": emoji, "remove": remove])
    }
}

/// A complete wire event with its expensive fields already decoded.
struct ChatParsedEvent {
    private static let selectedTag = Data("\"selected\"".utf8)
    private static let snapshotTag = Data("\"snapshot\"".utf8)
    private static let historyPageTag = Data("\"history_page\"".utf8)

    private struct SnapshotEnvelope: Decodable {
        let event: String
        let id: String?
        let chat: String?
        let before: String?
        let target: String?
        let entries: [ChatEntry]?
        let entriesUnchanged: Bool?
        let hasEarlier: Bool?
        let totalEntries: Int?
        let transcriptToken: String?
        let usage: Int?
        let busy: Bool?
        let interrupting: Bool?
        let status: String?
        let hasApproval: Bool
        let approval: ChatApproval?

        private enum CodingKeys: String, CodingKey {
            case event, id, chat, before, target, entries, entriesUnchanged, hasEarlier, totalEntries, transcriptToken, usage, busy, interrupting, status, approval
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            event = try c.decode(String.self, forKey: .event)
            guard event == "selected" || event == "snapshot" || event == "history_page" else {
                throw DecodingError.dataCorruptedError(forKey: .event, in: c, debugDescription: "Not a snapshot")
            }
            id = try? c.decodeIfPresent(String.self, forKey: .id)
            chat = try? c.decodeIfPresent(String.self, forKey: .chat)
            before = try? c.decodeIfPresent(String.self, forKey: .before)
            target = try? c.decodeIfPresent(String.self, forKey: .target)
            entries = try? c.decodeIfPresent([ChatEntry].self, forKey: .entries)
            entriesUnchanged = try? c.decodeIfPresent(Bool.self, forKey: .entriesUnchanged)
            hasEarlier = try? c.decodeIfPresent(Bool.self, forKey: .hasEarlier)
            totalEntries = try? c.decodeIfPresent(Int.self, forKey: .totalEntries)
            transcriptToken = try? c.decodeIfPresent(String.self, forKey: .transcriptToken)
            usage = try? c.decodeIfPresent(Int.self, forKey: .usage)
            busy = try? c.decodeIfPresent(Bool.self, forKey: .busy)
            interrupting = try? c.decodeIfPresent(Bool.self, forKey: .interrupting)
            status = try? c.decodeIfPresent(String.self, forKey: .status)
            hasApproval = c.contains(.approval)
            approval = try? c.decodeIfPresent(ChatApproval.self, forKey: .approval)
        }
    }

    let line: Data
    let event: [String: Any]
    var fields: [String: Any] = [:]

    fileprivate init(delta: [String: Any]) {
        line = Data()
        event = delta
    }

    init?(line: Data) {
        if line.range(of: Self.selectedTag) != nil || line.range(of: Self.snapshotTag) != nil || line.range(of: Self.historyPageTag) != nil,
           let snapshot = try? JSONDecoder().decode(SnapshotEnvelope.self, from: line) {
            var meta: [String: Any] = ["event": snapshot.event]
            if let id = snapshot.id { meta["id"] = id }
            if let chat = snapshot.chat { meta["chat"] = chat }
            if let before = snapshot.before { meta["before"] = before }
            if let target = snapshot.target { meta["target"] = target }
            if let unchanged = snapshot.entriesUnchanged { meta["entriesUnchanged"] = unchanged }
            if let hasEarlier = snapshot.hasEarlier { meta["hasEarlier"] = hasEarlier }
            if let totalEntries = snapshot.totalEntries { meta["totalEntries"] = totalEntries }
            if let token = snapshot.transcriptToken { meta["transcriptToken"] = token }
            if let usage = snapshot.usage { meta["usage"] = usage }
            if let busy = snapshot.busy { meta["busy"] = busy }
            if let interrupting = snapshot.interrupting { meta["interrupting"] = interrupting }
            if let status = snapshot.status { meta["status"] = status }
            if snapshot.hasApproval { meta["approval"] = NSNull() }
            self.line = Data()
            self.event = meta
            self.fields["entries"] = snapshot.entries ?? []
            if let approval = snapshot.approval { self.fields["approval"] = approval }
            return
        }
        guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        self.line = line; self.event = event
        func field<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
            let decoder = JSONDecoder(); decoder.userInfo[ChatEventKey.field] = key
            return (try? decoder.decode(ChatEventField<T>.self, from: line))?.value
        }
        switch event["event"] as? String {
        case "selected", "snapshot": fields["entries"] = field([ChatEntry].self, "entries") ?? []
        case "entry": fields["entry"] = field(ChatEntry.self, "entry")
        case "catalogue": fields["models"] = field([ChatRoute].self, "models") ?? []
        case "chats": fields["chats"] = field([ChatSummary].self, "chats") ?? []
        case "team": fields["team"] = field(ChatTeamSnapshot.self, "team")
        case "blackboard": fields["blackboard"] = field(ChatBlackboardSnapshot.self, "blackboard")
        case "git_status": fields["status"] = field(ChatGitStatus.self, "status")
        case "git_changes": fields["changes"] = field(ChatChanges.self, "changes")
        default: break
        }
    }
}

/// Newline framing for the worker's JSONL stream. A transcript snapshot is one
/// line that the pipe delivers in 16 KB reads, so each byte is searched once:
/// rescanning the whole buffer on every read took minutes on a 35 MB line.
struct ChatLineFramer {
    private var pending = Data()
    private var searched = 0

    /// Adds one read and returns the lines it completed, without newlines.
    mutating func lines(appending data: Data) -> [Data] {
        pending.append(data)
        var lines: [Data] = [], consumed = 0, cursor = searched
        pending.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            while cursor < bytes.count, let newline = memchr(base + cursor, 10, bytes.count - cursor) {
                let end = base.distance(to: UnsafeRawPointer(newline))
                lines.append(Data(bytes: base + consumed, count: end - consumed))
                consumed = end + 1; cursor = consumed
            }
        }
        // A line that ended in this read leaves only bytes from this read
        // behind it, so dropping the framed prefix copies at most one read.
        if consumed > 0 { pending.removeSubrange(pending.startIndex ..< pending.startIndex + consumed) }
        searched = pending.count
        return lines
    }
}

/// Each worker owns a serial reader. FIFO dispatch onto the main queue keeps
/// snapshots, stream offsets and inspector request acknowledgements ordered.
/// Contiguous text deltas per chat are coalesced to display
/// cadence (30 Hz, stretched up to 4 Hz while the main thread lags) after an
/// immediate first-word flush, while any non-delta event flushes pending
/// deltas ahead of itself to preserve strict order. At most one batch is on
/// the main queue at a time; later events join the next batch.
final class ChatEventReader {
    private let queue = DispatchQueue(label: "ProviderHub.chat.events", qos: .userInitiated)
    private var framer = ChatLineFramer()
    private var pendingDeltas: [DeltaRun] = []
    private var latestRun: [String: Int] = [:]
    private var arrival = 0
    private var flushWork: DispatchWorkItem?
    private var lastDeltaFlush: TimeInterval = 0
    private var applyEvent: (@MainActor (ChatParsedEvent) -> Void)?
    /// Events parsed in arrival order, waiting for the batch in flight.
    private var outbox: [ChatParsedEvent] = []
    private var inFlight = false
    private static let baseDeltaInterval: TimeInterval = 1.0 / 30.0
    private static let maxDeltaInterval: TimeInterval = 0.25
    private var deltaInterval = ChatEventReader.baseDeltaInterval

    private struct DeltaRun {
        var event: [String: Any]
        var text: String
        var nextOffset: Int?
        var lastArrival: Int

        var parsed: ChatParsedEvent {
            var merged = event
            merged["text"] = text
            return ChatParsedEvent(delta: merged)
        }
    }

    private func enqueueDelta(_ event: [String: Any]) -> Bool {
        guard let chat = event["chat"] as? String, let entry = event["id"] as? String,
              let text = event["text"] as? String else { return false }
        let offset = event["offset"] as? Int
        var nextOffset: Int?
        if let offset {
            let end = offset.addingReportingOverflow(text.unicodeScalars.count)
            guard offset >= 0, !end.overflow else { return false }
            nextOffset = end.partialValue
        } else if event["offset"] != nil { return false }

        arrival += 1
        if let index = latestRun[chat], pendingDeltas[index].event["id"] as? String == entry,
           pendingDeltas[index].nextOffset == offset {
            pendingDeltas[index].text.append(text)
            pendingDeltas[index].nextOffset = nextOffset
            pendingDeltas[index].lastArrival = arrival
            if let seq = event["seq"] { pendingDeltas[index].event["seq"] = seq }
        } else {
            latestRun[chat] = pendingDeltas.count
            pendingDeltas.append(DeltaRun(event: event, text: text, nextOffset: nextOffset, lastArrival: arrival))
        }
        return true
    }

    private func takeDeltas() -> [ChatParsedEvent] {
        pendingDeltas.sort { $0.lastArrival < $1.lastArrival }
        let events = pendingDeltas.map(\.parsed)
        pendingDeltas.removeAll(keepingCapacity: true)
        latestRun.removeAll(keepingCapacity: true)
        arrival = 0
        lastDeltaFlush = ProcessInfo.processInfo.systemUptime
        return events
    }

    /// Send one ordered batch to the main actor. Only one batch is in flight:
    /// while the main thread is still busy rendering the last update, later
    /// events wait here and leave together, so a busy Team thread cannot queue
    /// more window updates than the main thread can draw. The time the batch
    /// waited for the main thread sets how long text deltas merge next.
    private func send(_ events: [ChatParsedEvent]) {
        guard !events.isEmpty, let apply = applyEvent else { return }
        inFlight = true
        let sent = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async {
            let lag = ProcessInfo.processInfo.systemUptime - sent
            for parsed in events { apply(parsed) }
            self.queue.async {
                self.inFlight = false
                self.adapt(toLag: lag)
                self.pump()
            }
        }
    }

    /// Merge text for twice as long as the main thread is lagging, between
    /// display cadence and a quarter second; ease back once it keeps up.
    private func adapt(toLag lag: TimeInterval) {
        let target = min(Self.maxDeltaInterval, max(Self.baseDeltaInterval, lag * 2))
        deltaInterval = target >= deltaInterval ? target : deltaInterval * 0.7 + target * 0.3
    }

    private func pump() {
        guard !inFlight else { return }
        var batch = outbox
        outbox.removeAll(keepingCapacity: true)
        if !pendingDeltas.isEmpty {
            let elapsed = ProcessInfo.processInfo.systemUptime - lastDeltaFlush
            if elapsed >= deltaInterval {
                flushWork?.cancel(); flushWork = nil
                batch.append(contentsOf: takeDeltas())
            } else if flushWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    self?.flushWork = nil
                    self?.pump()
                }
                flushWork = work
                queue.asyncAfter(deadline: .now() + max(0.001, deltaInterval - elapsed), execute: work)
            }
        }
        send(batch)
    }

    func consume(_ data: Data, apply: @escaping @MainActor (ChatParsedEvent) -> Void) {
        queue.async {
            self.applyEvent = apply
            let batch = self.framer.lines(appending: data).compactMap(ChatParsedEvent.init(line:))
            guard !batch.isEmpty else { return }
            for parsed in batch {
                if parsed.event["event"] as? String == "delta", self.enqueueDelta(parsed.event) { continue }
                if !self.pendingDeltas.isEmpty { self.outbox.append(contentsOf: self.takeDeltas()) }
                self.outbox.append(parsed)
            }
            self.pump()
        }
    }
    func finish(_ completion: @escaping @MainActor () -> Void) {
        queue.async {
            self.flushWork?.cancel(); self.flushWork = nil
            var rest = self.outbox
            self.outbox.removeAll()
            if !self.pendingDeltas.isEmpty { rest.append(contentsOf: self.takeDeltas()) }
            // FIFO on the main queue keeps this after any batch still in flight.
            let apply = self.applyEvent
            DispatchQueue.main.async {
                if let apply { for parsed in rest { apply(parsed) } }
                completion()
            }
        }
    }
}

/// Stderr arrives off the main actor; retain only a bounded diagnostic tail.
final class ChatWorkerDiagnostics {
    private let lock = NSLock()
    private var tail = Data()
    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        tail.append(data)
        if tail.count > 8192 { tail = Data(tail.suffix(8192)) }
    }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: tail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One top-level field of a worker event, decoded from its original bytes.
private struct ChatEventField<T: Decodable>: Decodable {
    var value: T?
    init(from decoder: Decoder) throws {
        let key = ChatEventKey(stringValue: decoder.userInfo[ChatEventKey.field] as? String ?? "")
        value = try decoder.container(keyedBy: ChatEventKey.self).decodeIfPresent(T.self, forKey: key)
    }
}

private struct ChatEventKey: CodingKey {
    static let field = CodingUserInfoKey(rawValue: "ProviderHub.eventField")!
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Local AF_UNIX client and detached launcher for `chat_host.py`.
private enum ChatHostSocket {
    struct HostSocketError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func readCredential(at url: URL) throws -> String {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw HostSocketError(message: "Could not read Chat Host credential.") }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              info.st_uid == Darwin.getuid(),
              (info.st_mode & 0o077) == 0 else {
            throw HostSocketError(message: "The Chat Host credential must be private to this user.")
        }
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = Darwin.read(fd, &buffer, buffer.count)
        guard count > 0 else { throw HostSocketError(message: "The Chat Host credential is empty.") }
        return String(decoding: buffer[0..<count], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func connectUnix(socketPath: String) -> Int32? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(socketPath.utf8)
        guard utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (index, byte) in utf8.enumerated() { raw[index] = byte }
            raw[utf8.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { Darwin.close(fd); return nil }
        return fd
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 { written += n; continue }
                if n < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
    }

    static func tryAttach(socketPath: String, credentialURL: URL, clientName: String,
                          resume: (generation: String, afterSeq: Int)? = nil) -> (readHandle: FileHandle, writeHandle: FileHandle)? {
        guard let credential = try? readCredential(at: credentialURL), !credential.isEmpty,
              let fd = connectUnix(socketPath: socketPath) else { return nil }
        var hello: [String: Any] = [
            "protocol": 1,
            "role": "desktop",
            "client": String(clientName.prefix(128)),
            "credential": credential,
        ]
        if let resume {
            hello["resume"] = ["generation": resume.generation, "afterSeq": resume.afterSeq]
        }
        let helloObj: [String: Any] = ["hello": hello]
        guard let payload = try? JSONSerialization.data(withJSONObject: helloObj),
              writeAll(fd: fd, data: payload + Data([10])) else {
            Darwin.close(fd)
            return nil
        }
        let writeFD = Darwin.dup(fd)
        guard writeFD >= 0 else { Darwin.close(fd); return nil }
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(writeFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        return (
            FileHandle(fileDescriptor: fd, closeOnDealloc: true),
            FileHandle(fileDescriptor: writeFD, closeOnDealloc: true)
        )
    }

    static func launchDetachedHost(python: String, script: String, environment: [String: String], timeout: TimeInterval = 30) throws -> [String: Any] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [script, "serve", "--detach"]
        process.environment = environment
        let stdout = Pipe(), stderr = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let watchdog = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        // chat_host.py redirects stdout to /dev/null immediately after emitting its
        // readiness JSON line, so readDataToEndOfFile() returns right after readiness.
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        watchdog.cancel()
        stdout.fileHandleForReading.closeFile()
        stderr.fileHandleForReading.closeFile()
        let line = data.firstIndex(of: 10).map { Data(data.prefix(upTo: $0)) } ?? data
        if let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
            return reply
        }
        return ["ready": false, "reason": "error", "message": "The Chat Host exited before reporting readiness."]
    }

    static func stopIfIdle(python: String, script: String, environment: [String: String], timeout: TimeInterval = 20) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: python)
                process.arguments = [script, "stop", "--if-idle"]
                process.environment = environment
                let stdout = Pipe(), stderr = Pipe()
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = stdout
                process.standardError = stderr
                do {
                    try process.run()
                    let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
                    let data = stdout.fileHandleForReading.readDataToEndOfFile()
                    _ = stderr.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    watchdog.cancel()
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       obj["ok"] as? Bool == true {
                        continuation.resume(returning: true)
                    } else {
                        continuation.resume(returning: process.terminationStatus == 0)
                    }
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    static func connectOrLaunch(python: String, script: String, stateDir: String, environment: [String: String], clientName: String,
                                resume: (generation: String, afterSeq: Int)? = nil) async throws -> (readHandle: FileHandle, writeHandle: FileHandle, launched: Bool) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let hostDir = (stateDir as NSString).appendingPathComponent("host")
                let sockPath = (hostDir as NSString).appendingPathComponent("host.sock")
                let credURL = URL(fileURLWithPath: (hostDir as NSString).appendingPathComponent("credential"))
                if let pair = tryAttach(socketPath: sockPath, credentialURL: credURL, clientName: clientName, resume: resume) {
                    continuation.resume(returning: (pair.readHandle, pair.writeHandle, false))
                    return
                }
                do {
                    let announcement = try launchDetachedHost(python: python, script: script, environment: environment)
                    let ready = announcement["ready"] as? Bool == true
                    let alreadyRunning = announcement["reason"] as? String == "running"
                    guard ready || alreadyRunning else {
                        let msg = announcement["message"] as? String ?? "Could not start the persistent Chat Host."
                        continuation.resume(throwing: HostSocketError(message: msg))
                        return
                    }
                    let deadline = Date().addingTimeInterval(10)
                    while Date() < deadline {
                        if let pair = tryAttach(socketPath: sockPath, credentialURL: credURL, clientName: clientName, resume: resume) {
                            continuation.resume(returning: (pair.readHandle, pair.writeHandle, ready))
                            return
                        }
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    continuation.resume(throwing: HostSocketError(message: "Could not attach to the Chat Host socket after startup."))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
