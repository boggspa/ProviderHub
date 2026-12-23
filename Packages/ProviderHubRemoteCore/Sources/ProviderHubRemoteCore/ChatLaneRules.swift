import Foundation

// Lanes: the rules every client of a chat shares.
//
// A lane is one Team or Panel member, a helper, or a solo chat's one model,
// and what it says is read from records the chat already keeps. The Mac app
// (Source/ChatLanes.swift) and the iPhone and iPad companion
// (CompanionLanes.swift) hold those records in types of their own, so this
// file takes only what a rule needs and answers what it decides: how an agent
// stands, the task it has in hand, the rows it is read from, and the order of
// the list. Nothing here invents a status. The Mac app compiles it through the
// Source/ChatLaneRules.swift symlink.

/// How an agent stands.
public enum ChatLaneState: Equatable {
    /// Stopped on a question or an approval.
    case asks
    case working
    /// Parked until another member, a process or a file is ready.
    case waiting
    /// Has work, not yet started.
    case queued
    case failed, stopped, done
    /// On the roster with nothing to do yet.
    case ready

    public var active: Bool { [.asks, .working, .waiting, .queued].contains(self) }
}

/// The task a lane shows under its name.
public struct ChatLaneTask: Equatable {
    /// The Team board's row, when there is one to reassign.
    public var id: String?
    public var title: String
    public var status: String
    /// The Panel lead that dispatched it.
    public var from: String
    public init(id: String? = nil, title: String, status: String, from: String = "") {
        self.id = id; self.title = title; self.status = status; self.from = from
    }
}

/// What places a lane in its list.
public protocol ChatLanePlaced: Identifiable where ID == String {
    /// The lane a helper works for.
    var parent: String? { get }
    var rank: ChatPanelRank { get }
    var state: ChatLaneState { get }
    var task: ChatLaneTask? { get }
}

public extension ChatLanePlaced {
    /// Its message and its work are worth rows of their own; everything else
    /// keeps to one.
    var full: Bool { parent == nil && (state == .working || state == .asks) }
}

/// One speaker's newest rows in the current run.
public struct ChatLaneReading<Item: ChatTranscriptItem> {
    /// The last thing it said.
    public var message: Item?
    /// The tools and thoughts beside that message: the transcript's collapsed row.
    public var fold: [Item] = []
    /// Its first row in the run, and its last.
    public var first: Double?
    public var newest: Item?
}

/// Where a reading's rows are. A row is long and most are only looked at, so
/// one is copied when it is known to be shown.
private struct ChatLaneRows {
    var message: Int?
    /// Newest first.
    var fold: [Int] = []
    var first: Double?
    var newest: Int
    /// An older message than the fold's: nothing before it is shown.
    var closed = false
}

/// The lanes as they are listed.
public struct ChatLaneListing<Lane: ChatLanePlaced> {
    public var shown: [Lane] = []
    /// Folded into a line each.
    public var waiting: [Lane] = []
    public var finished: [Lane] = []
    public init() {}
}

/// What a run that is over took and changed, for its answer.
public struct ChatLaneRun: Equatable {
    /// It was stopped, so its last reply is not an answer.
    public var stopped: Bool
    public var seconds: Double?
    public var files: Int
    public var added: Int
    public var removed: Int
    public init(stopped: Bool = false, seconds: Double? = nil, files: Int = 0, added: Int = 0, removed: Int = 0) {
        self.stopped = stopped; self.seconds = seconds; self.files = files; self.added = added; self.removed = removed
    }

    /// The last run's rows: everything since the user's last message.
    public static func last<Item: ChatTranscriptItem>(_ rows: [Item], stopped: Bool = false) -> ChatLaneRun {
        let start = rows.lastIndex { $0.kind == "user" }
        let run = rows[(start.map { $0 + 1 } ?? 0)...]
        let changes = ChatTurnChanges.collect(run.filter { !$0.changedFiles.isEmpty })
        let began = start.flatMap { rows[$0].time }, ended = run.last?.time
        return ChatLaneRun(stopped: stopped, seconds: began.flatMap { began in ended.map { max(0, $0 - began) } },
                           files: changes.files.count, added: changes.added, removed: changes.removed)
    }
}

public enum ChatLaneRules {
    /// How long a message holds its lane's middle row once it has stopped
    /// arriving. After that the row says what the agent is doing instead.
    public static let messageHold: TimeInterval = 20
    /// Waiting or finished lanes each column shows one by one before they all
    /// fold into a line.
    public static let foldAbove = 2

    // MARK: How it stands

    /// `status` is the roster's word for the member, and `asks` that a
    /// question or an approval of its own is open.
    public static func state(member status: String, asks: Bool, busy: Bool) -> ChatLaneState {
        if asks || status == "needs_input" { return .asks }
        switch status {
        case "error", "limit_reached": return .failed
        case "done": return .done
        case "stopped", "interrupted": return .stopped
        // The roster is the last word only while the chat runs: a member left
        // on "working" by a run that has ended is not working.
        case "working", "continuing": return busy ? .working : .stopped
        case "waiting": return busy ? .waiting : .stopped
        case "queued": return busy ? .queued : .ready
        default: return .ready
        }
    }

    /// A solo chat's one model. `last` is the kind of the last row that is not
    /// a notice or a reaction, nil while the chat has none.
    public static func state(soloAsks asks: Bool, busy: Bool, last: String?, stopped: Bool) -> ChatLaneState {
        if asks { return .asks }
        if busy { return .working }
        guard let last else { return .ready }
        return last == "error" ? .failed : stopped ? .stopped : .done
    }

    /// What it asks for, or why it waits, failed or stopped. `asks` is the
    /// question or command it has stopped on, `waits` and `next` the roster's
    /// own words, and `limit` the Team's for a plan that ran out.
    public static func reason(_ state: ChatLaneState, status: String, asks: String?, failure: String?, limit: String?,
                              waits: String?, next: String, dispatched: Bool) -> String {
        switch state {
        case .failed: return failure ?? (status == "limit_reached" ? limit ?? "Limit reached" : "")
        // Its task already says who sent it and what it is.
        case .queued where dispatched: return ""
        case .waiting, .queued: return [waits ?? "", next].first { !$0.isEmpty } ?? ""
        case .stopped: return waits ?? ""
        case .asks: return asks ?? next
        case .working, .done, .ready: return ""
        }
    }

    // MARK: Its task

    /// One of its rows on the Team's task board.
    public struct BoardTask {
        public var id: String
        public var title: String
        public var status: String
        /// Orders the finished ones, the last to finish highest.
        public var finished: String
        public init(id: String, title: String, status: String, finished: String) {
            self.id = id; self.title = title; self.status = status; self.finished = finished
        }
    }

    /// What it has in hand: the dispatch it is running; else the board's task
    /// it is on, is stuck on or was given; else the to-do it is on; else the
    /// last it finished. `queued` counts the open ones besides that.
    public static func task(dispatched: ChatLaneTask?, board: [BoardTask], doing: String?, state: ChatLaneState) -> (task: ChatLaneTask?, queued: Int) {
        let open = board.filter { $0.status != "completed" }
        var task = dispatched
        if task == nil {
            if let held = open.first(where: { $0.status == "in_progress" }) ?? open.first(where: { ["blocked", "paused"].contains($0.status) })
                ?? (state == .done ? nil : open.first) {
                task = ChatLaneTask(id: held.id, title: held.title, status: held.status)
            } else if let doing, state.active {
                task = ChatLaneTask(title: doing, status: "in_progress")
            } else if let finished = board.filter({ $0.status == "completed" }).max(by: { $0.finished < $1.finished }) {
                task = ChatLaneTask(id: finished.id, title: finished.title, status: "completed")
            }
        }
        return (task, open.filter { $0.id != task?.id }.count)
    }

    // MARK: What it said and did

    /// Each speaker's newest message with the run of work beside it: after
    /// the message once there is any, before it until then, which is where
    /// the transcript draws its collapsed row. Reads back only to the start of
    /// the run. A Team's speakers are keyed by member, a solo chat's by "".
    /// `dispatch` names the dispatch a Panel member is running now: its rows
    /// are that dispatch's, not an earlier one's.
    public static func readings<Item: ChatTranscriptItem>(_ rows: [Item], team: Bool, busy: Bool, turnStarted: Double?,
                                                          dispatch: (String) -> String? = { _ in nil }) -> [String: ChatLaneReading<Item>] {
        var found: [String: ChatLaneRows] = [:]
        for index in rows.indices.reversed() {
            let kind = rows[index].kind
            if kind == "user" {
                // An update sent mid-run is not where the run began.
                guard busy, let began = turnStarted, let time = rows[index].time, time > began + 5 else { break }
                continue
            }
            guard kind == "assistant" || kind == "tool", !rows[index].isHiddenReaction else { continue }
            // A question has a card of its own.
            if kind == "tool", ["request_user_input", "request_user_input_async", "wait_for_user_input"].contains(rows[index].tool ?? "") { continue }
            let speaker = team ? rows[index].memberID ?? "" : ""
            if let current = dispatch(speaker), rows[index].dispatchID != current { continue }
            let said = kind == "assistant" && (rows[index].hasAttachments || !ChatReplySources.isBlank(rows[index].text))
            note(index, time: rows[index].time, said: said, in: &found[speaker, default: ChatLaneRows(newest: index)]) {
                kind == "tool" || rows[index].reasoningSummary?.isEmpty == false || rows[index].providerActivityLine != nil
            }
        }
        return found.mapValues { found in
            ChatLaneReading(message: found.message.map { rows[$0] }, fold: found.fold.reversed().map { rows[$0] }, first: found.first, newest: rows[found.newest])
        }
    }

    /// One row further back in a speaker's reading.
    private static func note(_ index: Int, time: Double?, said: Bool, in reading: inout ChatLaneRows, worked: () -> Bool) {
        reading.first = time ?? reading.first
        if said {
            if reading.message == nil { reading.message = index; reading.closed = !reading.fold.isEmpty } else { reading.closed = true }
        } else if !reading.closed, worked() { reading.fold.append(index) }
    }

    /// When it began and, once it is at rest, when it ended: its dispatch's
    /// own times, else its rows'.
    public static func times<Item>(_ state: ChatLaneState, dispatched: (started: Double?, ended: Double?), reading: ChatLaneReading<Item>?,
                                   turnStarted: Double?) -> (started: Double?, ended: Double?) {
        (dispatched.started ?? reading?.first ?? (state == .working ? turnStarted : nil),
         dispatched.ended ?? (state.active ? nil : reading?.newest?.time))
    }

    /// The run's answer: the last reply since the user's message, the Boss's
    /// own when the thread is a Panel's.
    public static func answer<Item: ChatTranscriptItem>(_ rows: [Item], boss: String?) -> Item? {
        let start = rows.lastIndex { $0.kind == "user" }.map { $0 + 1 } ?? 0
        let replies = rows[start...].filter { $0.kind == "assistant" && !ChatReplySources.isBlank($0.text) }
        return replies.last { boss != nil && $0.memberID == boss } ?? replies.last { $0.presentationRole == "answer" } ?? replies.last
    }

    // MARK: Order

    /// Those that need the user first, then those at work, both in roster
    /// order, then the rest. While others work, more than two waiting (or
    /// finished) members to a column fold into one line; a Panel's leads and
    /// a lane's own helpers never do. In columns the tall lanes come before a
    /// failed one, so the rows line up; what failed is above the composer
    /// either way.
    public static func listing<Lane: ChatLanePlaced>(_ lanes: [Lane], columns: Int = 1, collapsed: Set<String> = []) -> ChatLaneListing<Lane> {
        var out = ChatLaneListing<Lane>()
        let mains = lanes.filter { $0.parent == nil }
        let busy = mains.contains(where: \.full)
        func gather(_ states: [ChatLaneState]) -> [Lane] {
            let rest = mains.filter { states.contains($0.state) && !$0.rank.lead }
            return busy && rest.count > foldAbove * columns ? rest : []
        }
        out.waiting = gather([.waiting, .queued])
        out.finished = gather([.done, .ready, .stopped])
        let folded = Set((out.waiting + out.finished).map(\.id))
        func order(_ lane: Lane) -> Int {
            switch lane.state {
            case .asks: return 0
            case .failed: return columns > 1 ? 3 : 1
            case .working: return 2
            case .waiting, .queued: return 4
            case .done, .stopped, .ready: return 5
            }
        }
        for lane in mains.enumerated().filter({ !folded.contains($0.element.id) })
            .sorted(by: { (order($0.element), $0.offset) < (order($1.element), $1.offset) }).map(\.element) {
            out.shown.append(lane)
            // One row is the whole of a collapsed lane, its helpers included.
            if !collapsed.contains(lane.id) { out.shown += lanes.filter { $0.parent == lane.id } }
        }
        return out
    }

    /// The column each lane stands in: the shortest one when its turn comes,
    /// going by `height`. Helpers follow the lane they work for.
    public static func places<Lane: ChatLanePlaced>(_ lanes: [Lane], columns: Int, height: (Lane) -> Int) -> [String: Int] {
        var heights = Array(repeating: 0, count: max(1, columns)), out: [String: Int] = [:], column = 0
        for lane in lanes {
            if lane.parent == nil { column = heights.indices.min { heights[$0] < heights[$1] } ?? 0 }
            heights[column] += height(lane)
            out[lane.id] = column
        }
        return out
    }

    // MARK: Words

    /// "3 working · 2 waiting", or that nobody is.
    public static func summary<Lane: ChatLanePlaced>(_ lanes: [Lane]) -> String {
        let mains = lanes.filter { $0.parent == nil }
        func count(_ states: ChatLaneState...) -> Int { mains.filter { states.contains($0.state) }.count }
        let parts = [(count(.working, .asks), "working"), (count(.waiting, .queued), "waiting"), (count(.failed), "failed")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        if !parts.isEmpty { return mains.count == 1 && parts.count == 1 && mains[0].state == .working ? "Working" : parts.joined(separator: " · ") }
        return mains.contains { $0.state == .stopped } ? "Stopped" : "Nobody is working"
    }

    /// A message as a line or two: its words, without fences, headings' marks
    /// or the source list, which only take up room at this size.
    public static func preview(_ text: String) -> String {
        let body = ChatReplySources.split(String(text.prefix(4_000))).body
        var fenced = false, words: [String] = [], length = 0
        for line in body.split(whereSeparator: \.isNewline) {
            var line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { fenced.toggle(); continue }
            if fenced || line.isEmpty || line.allSatisfy({ "-=*_|: ".contains($0) }) { continue }
            while let mark = line.first, mark == "#" || mark == ">" || mark == " " { line.removeFirst() }
            words.append(line); length += line.count
            if length > 420 { break }
        }
        return words.joined(separator: " ")
    }

    public static func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isNewline).joined(separator: " ") }

    /// The run's clock as the composer writes it: 04:07, then 01:04:07.
    public static func clock(_ seconds: Double) -> String {
        let total = Int(max(0, min(seconds, 359_999)))
        return total < 3600 ? String(format: "%02d:%02d", total / 60, total % 60)
            : String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }
    /// "4m", "1h 12m": how long something took.
    public static func span(_ seconds: Double) -> String {
        let total = Int(max(0, min(seconds, 359_999)))
        if total < 60 { return "\(total)s" }
        return total < 3600 ? "\(total / 60)m" : "\(total / 3600)h \((total / 60) % 60)m"
    }
}
