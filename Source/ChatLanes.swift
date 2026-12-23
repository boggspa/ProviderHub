import Foundation

// Lanes: what each agent on a thread has in hand, without the transcript.
//
// A lane is one Team or Panel member, or a solo chat's one model. It is read
// from the records Code and Tasks already draw: the transcript's rows for
// what it said and did, the roster for its state, the Team task board for
// its task, its own to-dos for how far through it is. Nothing here runs or
// saves anything, and nothing invents a status. The views are in
// ChatLanesView.swift (lanes), ChatLanesNeeds.swift (what waits on the user)
// and ChatLanesPart.swift (the window's part).

struct ChatLane: Identifiable {
    enum State: Equatable {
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
    }
    struct Task: Equatable {
        /// The Team board's row, when there is one to reassign.
        var id: String?
        var title: String
        var status: String
        /// The Panel lead that dispatched it.
        var from = ""
    }

    var id: String
    /// The Team member it is; nil for a solo chat and for a helper.
    var memberID: String?
    /// The lane this helper works for.
    var parent: String?
    var name: String
    var model: String
    var effort: String
    var route: String
    /// The catalogue row its mark and accent come from.
    var choice: String
    var rank = ChatPanelRank.member
    var state: State
    var task: Task?
    /// Tasks it holds besides the one in hand.
    var queued = 0
    var started: Double?
    var ended: Double?
    /// The last thing it said in this run.
    var message: ChatEntry?
    /// That message is still arriving.
    var speaking = false
    /// What it is doing now, in the words of the strip above Code's composer.
    var activity: ChatActivity?
    /// The tools and thoughts around that message: Code's collapsed row.
    var fold: [ChatEntry] = []
    var foldLive = false
    var todos: [ChatTodoSnapshot.Item] = []
    /// What it asks for, or why it waits, failed or stopped.
    var reason = ""
    /// It asks to run something: the reason is the command.
    var asksCode = false

    /// That, on one line: a question's words, or the whole of an action, so a
    /// patch names its file.
    var asks: String { asksCode ? ChatLanes.oneLine(reason) : ChatLanes.preview(reason) }

    /// Three rows: name, message, work. Everything else keeps to one.
    var full: Bool { parent == nil && (state == .working || state == .asks) }
    var active: Bool { [.asks, .working, .waiting, .queued].contains(state) }
    var identity: String {
        [model == name ? "" : model, effort.isEmpty ? "" : ChatSharedEffort.title(effort)].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    var todoProgress: (done: Int, total: Int) { (todos.filter { $0.status == "completed" }.count, todos.count) }

    /// The run's clock as the composer writes it: 04:07, then 01:04:07.
    static func clock(_ seconds: Double) -> String {
        let total = Int(max(0, min(seconds, 359_999)))
        return total < 3600 ? String(format: "%02d:%02d", total / 60, total % 60)
            : String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }
    /// "4m", "1h 12m": how long something took.
    static func span(_ seconds: Double) -> String {
        let total = Int(max(0, min(seconds, 359_999)))
        if total < 60 { return "\(total)s" }
        return total < 3600 ? "\(total / 60)m" : "\(total / 3600)h \((total / 60) % 60)m"
    }
}

/// Everything a thread's lanes are read from, as plain values.
struct ChatLaneSource {
    var entries: [ChatEntry] = []
    var team: ChatTeamSnapshot?
    var tasks: [ChatTeamTask] = []
    var todos: ChatTodoSnapshot?
    var agents: [ChatAgent] = []
    var busy = false
    /// Stop is in flight: what every working lane says instead.
    var stopping = false
    /// The last run did not finish: the user stopped it, or Chat closed.
    var stopped = false
    var live: Set<String> = []
    /// What each member that has stopped to ask is asking; "" for a solo chat.
    var asking: [String: Ask] = [:]
    struct Ask { var text: String; /** A command to allow, not a question. */ var code = false }
    /// When this run started, for a chat that is running.
    var turnStarted: Double?
    /// The solo chat's own model.
    var solo = (name: "", effort: "", route: "", choice: "")
    var label: (String) -> String = { $0 }
}

enum ChatLanes {
    /// A solo chat's one lane.
    static let soloID = "solo"
    /// How long a message holds its lane's middle row once it has stopped
    /// arriving. After that the row says what the agent is doing instead.
    static let messageHold: TimeInterval = 20
    /// Waiting or finished lanes each column shows one by one before they all
    /// fold into a line.
    static let foldAbove = 2

    /// The lanes in roster order; a solo chat has one, and each helper at
    /// work follows the lane it works for.
    static func build(_ source: ChatLaneSource) -> [ChatLane] {
        let team = source.team?.enabled == true ? source.team : nil
        let dispatches = team?.panel == true ? team?.dispatches ?? [] : []
        // A Panel member's rows are its current dispatch's, not an earlier one's.
        let dispatch = Dictionary(dispatches.filter { !$0.to.isEmpty }.map { ($0.to, $0) }, uniquingKeysWith: { _, newest in newest })
        let readings = read(source, dispatch: dispatch)
        let activity = Dictionary(ChatActivity.current(entries: source.entries, team: source.team, busy: source.busy,
                                                       liveEntryIDs: source.live, transition: source.stopping ? "Stopping…" : nil,
                                                       label: source.label).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var lanes: [ChatLane] = []
        if let team {
            for member in team.members {
                var lane = lane(member, source: source, dispatch: dispatch[member.id])
                lane.activity = activity[member.id]
                apply(readings[member.id], to: &lane, source: source, dispatch: dispatch[member.id])
                lanes.append(lane)
                lanes += helpers(of: member.id, source)
            }
        } else {
            var lane = solo(source)
            lane.activity = activity.values.first
            apply(readings[""], to: &lane, source: source, dispatch: nil)
            lanes.append(lane)
            lanes += helpers(of: nil, source)
        }
        return lanes
    }

    // MARK: Who

    private static func lane(_ member: ChatTeamMember, source: ChatLaneSource, dispatch: ChatPanelDispatch?) -> ChatLane {
        var lane = ChatLane(id: member.id, memberID: member.id, name: member.name, model: member.label, effort: member.effort,
                            route: member.route, choice: member.choice, rank: ChatPanelRank(member.rank ?? ""),
                            state: state(member, asks: source.asking[member.id] != nil, busy: source.busy))
        lane.todos = source.todos?.lanes.first { $0.id == member.id }?.items ?? []
        let mine = source.tasks.filter { $0.owner == member.id }
        let open = mine.filter { $0.status != "completed" }
        let running = dispatch.flatMap { $0.running ? $0 : nil }
        if let running, !running.taskTitle.isEmpty {
            lane.task = .init(id: running.task.isEmpty ? nil : running.task, title: running.taskTitle, status: "in_progress", from: running.fromName)
        } else if let held = open.first(where: { $0.status == "in_progress" }) ?? open.first(where: { ["blocked", "paused"].contains($0.status) })
                    ?? (lane.state == .done ? nil : open.first) {
            lane.task = .init(id: held.id, title: held.title, status: held.status)
        } else if let doing = lane.todos.first(where: { $0.status == "in_progress" }), lane.active {
            lane.task = .init(title: doing.content, status: "in_progress")
        } else if let finished = mine.filter({ $0.status == "completed" }).max(by: { stamp($0) < stamp($1) }) {
            lane.task = .init(id: finished.id, title: finished.title, status: "completed")
        }
        lane.queued = open.filter { $0.id != lane.task?.id }.count
        switch lane.state {
        case .failed: lane.reason = member.failureReason ?? (member.status == "limit_reached" ? source.team?.limitReason ?? "Limit reached" : "")
        // Its task already says who sent it and what it is.
        case .queued where running?.taskTitle.isEmpty == false: break
        case .waiting, .queued: lane.reason = [member.waitReason ?? "", member.nextStep].first { !$0.isEmpty } ?? ""
        case .stopped: lane.reason = member.waitReason ?? ""
        case .asks: lane.reason = source.asking[member.id]?.text ?? member.nextStep; lane.asksCode = source.asking[member.id]?.code == true
        default: break
        }
        return lane
    }

    static func state(_ member: ChatTeamMember, asks: Bool, busy: Bool) -> ChatLane.State {
        if asks || member.status == "needs_input" { return .asks }
        switch member.status {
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

    private static func solo(_ source: ChatLaneSource) -> ChatLane {
        let spoken = source.entries.last { $0.kind != "notice" && !$0.isHiddenReaction }
        let failed = !source.busy && spoken?.kind == "error"
        let state: ChatLane.State = !source.asking.isEmpty ? .asks : source.busy ? .working : failed ? .failed
            : spoken == nil ? .ready : source.stopped ? .stopped : .done
        var lane = ChatLane(id: soloID, name: source.solo.name, model: source.solo.name, effort: source.solo.effort,
                            route: source.solo.route, choice: source.solo.choice, state: state)
        lane.todos = source.todos.flatMap { $0.team ? nil : $0.lanes.first?.items } ?? []
        // A solo chat has no task board: the to-do it is on is its task.
        if let doing = lane.todos.first(where: { $0.status == "in_progress" }) { lane.task = .init(title: doing.content, status: "in_progress") }
        lane.reason = failed ? spoken?.text ?? "" : source.asking.values.first?.text ?? ""
        lane.asksCode = source.asking.values.first?.code == true
        return lane
    }

    /// Helpers still at work, each a row under the lane that sent for it.
    private static func helpers(of member: String?, _ source: ChatLaneSource) -> [ChatLane] {
        source.agents.enumerated().compactMap { index, agent in
            guard agent.busy, agent.memberID == member else { return nil }
            var lane = ChatLane(id: "helper:" + agent.id, parent: member ?? soloID, name: "Helper \(index + 1)", model: agent.label, effort: "",
                                route: agent.route, choice: "", state: .working)
            if !agent.task.isEmpty { lane.task = .init(title: agent.task, status: "in_progress") }
            lane.started = agent.entries.first?.time
            let last = agent.entries.last { !$0.isHiddenReaction }
            lane.activity = ChatActivity(id: agent.id, name: lane.name, route: agent.route, entry: last, streaming: true)
            return lane
        }
    }

    // MARK: What it said and did

    /// One speaker's newest rows in the current run, read backwards.
    private struct Reading {
        var message: ChatEntry?
        var fold: [ChatEntry] = []
        var newest: ChatEntry?
        var first: Double?
        /// An older message than the fold's: nothing before it is shown.
        var closed = false
    }

    /// Each speaker's newest message with the run of work beside it: after
    /// the message once there is any, before it until then, which is where
    /// Code draws its collapsed row. Reads back only to the start of the run.
    private static func read(_ source: ChatLaneSource, dispatch: [String: ChatPanelDispatch]) -> [String: Reading] {
        var out: [String: Reading] = [:]
        for entry in source.entries.reversed() {
            if entry.kind == "user" {
                // An update sent mid-run is not where the run began.
                guard source.busy, let began = source.turnStarted, let time = entry.time, time > began + 5 else { break }
                continue
            }
            guard entry.kind == "assistant" || entry.kind == "tool", !entry.isHiddenReaction else { continue }
            if entry.kind == "tool", ["request_user_input", "request_user_input_async", "wait_for_user_input"].contains(entry.tool ?? "") { continue }
            let speaker = source.team?.enabled == true ? entry.memberID ?? "" : ""
            if let current = dispatch[speaker], current.running, entry.dispatchID != current.id { continue }
            var reading = out[speaker] ?? Reading()
            if reading.newest == nil { reading.newest = entry }
            reading.first = entry.time ?? reading.first
            let says = entry.kind == "assistant" && (entry.hasAttachments || !ChatReplySources.isBlank(entry.text))
            if says {
                if reading.message == nil { reading.message = entry; reading.closed = !reading.fold.isEmpty } else { reading.closed = true }
            } else if !reading.closed, entry.kind == "tool" || entry.reasoningSummary?.isEmpty == false || entry.providerActivityLine != nil {
                reading.fold.append(entry)
            }
            out[speaker] = reading
        }
        for key in out.keys { out[key]!.fold.reverse() }
        return out
    }

    private static func apply(_ reading: Reading?, to lane: inout ChatLane, source: ChatLaneSource, dispatch: ChatPanelDispatch?) {
        lane.started = dispatch?.time ?? reading?.first ?? (lane.state == .working ? source.turnStarted : nil)
        lane.ended = dispatch?.ended ?? (lane.active ? nil : reading?.newest?.time)
        guard let reading else { return }
        lane.message = reading.message
        lane.fold = reading.fold
        lane.speaking = reading.message.map { source.live.contains($0.id) } ?? false
        lane.foldLive = source.busy && reading.fold.contains { source.live.contains($0.id) }
    }

    /// "3 working · 2 waiting", or that nobody is.
    static func summary(_ lanes: [ChatLane]) -> String {
        let mains = lanes.filter { $0.parent == nil }
        func count(_ states: ChatLane.State...) -> Int { mains.filter { states.contains($0.state) }.count }
        let parts = [(count(.working, .asks), "working"), (count(.waiting, .queued), "waiting"), (count(.failed), "failed")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        if !parts.isEmpty { return mains.count == 1 && parts.count == 1 && mains[0].state == .working ? "Working" : parts.joined(separator: " · ") }
        return mains.contains { $0.state == .stopped } ? "Stopped" : "Nobody is working"
    }

    /// A message as a line or two: its words, without fences, headings' marks
    /// or the source list, which only take up room at this size.
    static func preview(_ text: String) -> String {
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

    static func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isNewline).joined(separator: " ") }

    // MARK: Order

    /// The lanes as they are listed: those that need the user first, then
    /// those at work, both in roster order, then the rest. While others work,
    /// more than two waiting (or finished) members to a column fold into one
    /// line; a Panel's leads and a lane's own helpers never do. In columns the
    /// tall lanes come before a failed one, so the rows line up; what failed
    /// is above the composer either way.
    struct Listing {
        var shown: [ChatLane] = []
        var waiting: [ChatLane] = []
        var finished: [ChatLane] = []
    }

    static func listing(_ lanes: [ChatLane], columns: Int = 1, collapsed: Set<String> = []) -> Listing {
        var out = Listing()
        let mains = lanes.filter { $0.parent == nil }
        let busy = mains.contains(where: \.full)
        func gather(_ states: [ChatLane.State]) -> [ChatLane] {
            let rest = mains.filter { states.contains($0.state) && !$0.rank.lead }
            return busy && rest.count > foldAbove * columns ? rest : []
        }
        out.waiting = gather([.waiting, .queued])
        out.finished = gather([.done, .ready, .stopped])
        let folded = Set((out.waiting + out.finished).map(\.id))
        func order(_ lane: ChatLane) -> Int {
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

    private static func stamp(_ task: ChatTeamTask) -> String { task.completedAt ?? task.updated ?? "" }

    // MARK: Columns

    /// How the lanes stand under the composer.
    struct Grid: Equatable {
        var columns = 1
        /// One lane's width, and all of them with their gutters.
        var lane: CGFloat
        var width: CGFloat
        var gap: CGFloat = 8
        /// A task takes a line of its own: in columns, and wherever there is
        /// no room for it beside the name.
        var stacked = false
        /// Every lane keeps that line, with or without a task to put on it,
        /// because some have one: the rows of a grid line up.
        var tasked = false
    }
    static let mostColumns = 3
    /// A lane in columns has room for its task and a message that reads as a
    /// sentence, and stops growing before the grid dwarfs the composer over
    /// it. Before the reading zoom.
    static let narrowest: CGFloat = 470
    static let widest: CGFloat = 560
    /// The pane's edge to the composer, and to a grid of columns.
    static let margin: CGFloat = 20
    static let gridMargin: CGFloat = 40

    /// While they run, the lanes stand two or three across in a pane with the
    /// room, never more than there are of them. A narrower pane, a solo chat
    /// and a Team at rest keep the composer's own column.
    static func grid(_ lanes: [ChatLane], pane: CGFloat, column: CGFloat, zoom: CGFloat = 1) -> Grid {
        let mains = lanes.filter { $0.parent == nil }
        let room = max(0, pane - 2 * gridMargin), gap: CGFloat = 12
        let fit = mains.contains(where: \.active) ? min(mostColumns, mains.count, Int((room + gap) / (narrowest * zoom + gap))) : 1
        guard fit > 1 else {
            let width = min(max(0, pane - 2 * margin), column)
            return Grid(lane: width, width: width, stacked: width < widest * zoom)
        }
        let gutters = gap * CGFloat(fit - 1), lane = min(widest * zoom, ((room - gutters) / CGFloat(fit)).rounded(.down))
        return Grid(columns: fit, lane: lane, width: lane * CGFloat(fit) + gutters, gap: gap, stacked: true,
                    tasked: mains.contains { $0.task != nil })
    }

    /// What the lanes always keep under the composer: the run's line and one lane.
    static let least: CGFloat = 104
    /// A pane shorter than this has half of it for neither a card nor the
    /// lanes, so its composer goes to the foot, as Code's is, and leaves them
    /// the whole of the rest. No window holds a single pane this short.
    static let short: CGFloat = 420
    /// And one shorter than this keeps the folder's line for the lanes.
    static let shortest: CGFloat = 330

    /// Where a pane's three parts stand, down from its top.
    struct Room: Equatable {
        /// The composer's top, and how tall the stack against it may be.
        var composer: CGFloat
        var above: CGFloat
        /// The lanes' top and height.
        var lanes: CGFloat
        var below: CGFloat
    }

    /// The composer is in the middle of the pane, as a new thread's is,
    /// whatever stands above or below it. Only a card too tall for the half
    /// above moves it, and then no further than leaves room for a lane.
    /// Docked, it stays at the foot, and a card takes its room from the lanes.
    static func room(height: CGFloat, above: CGFloat, composer: CGFloat, docked: Bool = false) -> Room {
        let rest = max(0, height - composer)
        if docked {
            let above = min(above, rest)
            return Room(composer: rest, above: above, lanes: 0, below: rest - above)
        }
        let above = min(above, max(rest / 2, rest - least)), top = max(rest / 2, above)
        return Room(composer: top, above: above, lanes: top + composer, below: rest - top)
    }

    /// The lanes down to one row: those put away by hand, and in a docked
    /// pane every lane of several that was not opened by hand.
    static func collapsed(_ lanes: [ChatLane], folded: [String: Bool], docked: Bool) -> Set<String> {
        let mains = lanes.filter { $0.parent == nil }
        return Set(mains.filter { folded[$0.id] ?? (docked && mains.count > 1) }.map(\.id))
    }

    /// It stands more than one row tall, so its chevron takes it to one.
    static func folds(_ lane: ChatLane, in grid: Grid) -> Bool {
        lane.parent == nil && (lane.full || grid.stacked && (grid.tasked || lane.task != nil))
    }

    /// The column each lane stands in: the shortest one when its turn comes.
    /// In columns a working lane is as tall as two at rest, or as three of
    /// one row, with the gutters between them, so the rows line up. Its state
    /// alone decides its height here, not what is open in it or whether it is
    /// down to one row: reading a lane's tools, or putting it away, moves its
    /// own column and sends nobody across the room. Helpers follow theirs.
    static func places(_ lanes: [ChatLane], in grid: Grid) -> [String: Int] {
        var heights = Array(repeating: 0, count: max(1, grid.columns)), out: [String: Int] = [:], column = 0
        for lane in lanes {
            if lane.parent == nil { column = heights.indices.min { heights[$0] < heights[$1] } ?? 0 }
            heights[column] += !folds(lane, in: grid) ? 2 : lane.full ? 6 : 3
            out[lane.id] = column
        }
        return out
    }
}

// MARK: - What waits on the user

/// One thing for the user to see or settle, above the composer.
struct ChatLaneNeed: Identifiable {
    enum Kind {
        case question(ChatPendingQuestion)
        case approval(ChatApproval)
        /// A member asked in its reply; the composer answers it.
        case input(ChatLane)
        case failure(ChatLane)
        /// The run is over: its last reply in full, since no transcript holds it.
        case answer(ChatEntry, ChatLaneRun)
        /// A task finished while the others work on.
        case task(ChatTeamTask, ChatLane?)
    }
    var id: String
    var kind: Kind
    var time: Double?

    /// Opens as a card; a finished task is only ever a line.
    var opens: Bool { if case .task = kind { return false }; return true }
    /// Somebody is held up until it is settled.
    var blocks: Bool {
        switch kind {
        case .question(let question): return !question.isAsync
        case .approval, .input, .failure: return true
        case .answer, .task: return false
        }
    }
}

/// What a run that is over took and changed, for its answer's card.
struct ChatLaneRun: Equatable {
    /// It was stopped, so its last reply is not an answer.
    var stopped = false
    var seconds: Double?
    var files = 0
    var added = 0
    var removed = 0

    /// The last run's rows: everything since the user's last message.
    static func last(_ entries: [ChatEntry], stopped: Bool = false) -> ChatLaneRun {
        let start = entries.lastIndex { $0.kind == "user" }
        let rows = entries[(start.map { $0 + 1 } ?? 0)...]
        let changes = ChatTurnChanges.collect(rows.filter { !$0.changedFiles.isEmpty })
        let began = start.flatMap { entries[$0].time }, ended = rows.last?.time
        return ChatLaneRun(stopped: stopped, seconds: began.flatMap { began in ended.map { max(0, $0 - began) } },
                           files: changes.files.count, added: changes.added, removed: changes.removed)
    }
}

extension ChatLanes {
    /// Everything waiting, most pressing first: questions an agent has
    /// stopped on, an approval, a member that needs a reply, failures, then
    /// questions that can wait and the finished run's answer. Finished tasks
    /// come last, newest first. `dismissed` holds what the user has cleared.
    static func needs(lanes: [ChatLane], questions: [ChatPendingQuestion], approval: ChatApproval?, tasks: [ChatTeamTask],
                      entries: [ChatEntry], busy: Bool, stopped: Bool = false, dismissed: Set<String>) -> [ChatLaneNeed] {
        var out: [ChatLaneNeed] = []
        let times = Dictionary(entries.filter { $0.kind == "question" }.map { ($0.id, $0.time) }, uniquingKeysWith: { first, _ in first })
        func ask(_ question: ChatPendingQuestion) -> ChatLaneNeed {
            ChatLaneNeed(id: "question:" + question.id, kind: .question(question), time: times[question.entryID] ?? nil)
        }
        out += questions.filter { !$0.isAsync }.map(ask)
        if let approval { out.append(ChatLaneNeed(id: "approval:" + approval.id, kind: .approval(approval))) }
        out += lanes.filter { lane in
            lane.state == .asks && !questions.contains { ($0.memberID ?? "") == (lane.memberID ?? "") } && (approval?.memberID ?? "") != (lane.memberID ?? "")
        }.map { ChatLaneNeed(id: "input:" + $0.id, kind: .input($0), time: $0.message?.time) }
        out += lanes.filter { $0.state == .failed && $0.parent == nil }.map { lane in
            // A failure is dismissed for the run it happened in, not for good.
            ChatLaneNeed(id: "failure:" + lane.id + ":" + (lane.message?.id ?? "") + ":" + String(Int(lane.ended ?? 0)), kind: .failure(lane), time: lane.ended)
        }
        out += questions.filter(\.isAsync).map(ask)
        if busy {
            let since = entries.last { $0.kind == "user" }?.time ?? .infinity
            out += tasks.filter { $0.status == "completed" && (moment($0.completedAt) ?? 0) > since }
                .sorted { ($0.completedAt ?? "") > ($1.completedAt ?? "") }
                .map { task in ChatLaneNeed(id: "task:" + task.id + ":" + (task.completedAt ?? ""), kind: .task(task, lanes.first { $0.memberID == task.owner }), time: moment(task.completedAt)) }
        } else if !out.contains(where: \.blocks), let answer = answer(entries, lanes: lanes) {
            out.append(ChatLaneNeed(id: "answer:" + answer.id, kind: .answer(answer, .last(entries, stopped: stopped)), time: answer.time))
        }
        return out.filter { !dismissed.contains($0.id) }
    }

    /// The run's answer: the last reply since the user's message, the Boss's
    /// own when the thread is a Panel's.
    static func answer(_ entries: [ChatEntry], lanes: [ChatLane]) -> ChatEntry? {
        let start = entries.lastIndex { $0.kind == "user" }.map { $0 + 1 } ?? 0
        let replies = entries[start...].filter { $0.kind == "assistant" && !ChatReplySources.isBlank($0.text) }
        let boss = lanes.first { $0.rank == .boss }?.memberID
        return replies.last { boss != nil && $0.memberID == boss } ?? replies.last { $0.presentationRole == "answer" } ?? replies.last
    }

    /// ISO 8601 as the Host writes it, with or without fractions of a second.
    static func moment(_ stamp: String?) -> Double? {
        guard let stamp, !stamp.isEmpty else { return nil }
        let whole = stamp.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return stamps.date(from: whole)?.timeIntervalSince1970
    }
    private static let stamps = ISO8601DateFormatter()
}

// MARK: - A task from the composer

/// A draft as a task: its first line is the title, a longer draft keeps its
/// whole text as the description, and one `@Name` tag says whose it is.
struct ChatLaneDraft: Equatable {
    var title: String
    var detail = ""
    var owner = ""
    /// Well inside the Host's own limit, so a title stays one line.
    static let titleLimit = 160

    init?(_ text: String, members: [ChatMentionTarget]) {
        var text = text
        let tags = ChatMentions.resolve(text, members: members)
        if Set(tags.map(\.target.id)).count == 1, let tag = tags.first {
            owner = tag.target.id
            // A tag that opens the draft addresses it; anywhere else it is part of the sentence.
            if tag.range.location == 0 {
                text = (text as NSString).substring(from: NSMaxRange(tag.range)).trimmingCharacters(in: CharacterSet(charactersIn: ",:").union(.whitespacesAndNewlines))
            }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line = text.split(whereSeparator: \.isNewline).first.map({ $0.trimmingCharacters(in: .whitespaces) }), !line.isEmpty else { return nil }
        title = line.count > Self.titleLimit ? line.prefix(Self.titleLimit - 1).trimmingCharacters(in: .whitespaces) + "…" : line
        if text != title { detail = text }
    }
}

// MARK: - From the chat

extension ChatModel {
    /// The last run ended before it was done, by the user's hand or because
    /// Chat closed under it, in the Host's own words.
    var runStopped: Bool {
        !busy && (["Stopped", "Interrupted", "Team stopped"].contains(status) || team?.enabled == true && ["stopped", "interrupted"].contains(team?.status ?? ""))
    }
    /// What this chat's lanes are read from, as Code and Tasks hold it now.
    var laneSource: ChatLaneSource {
        var asking: [String: ChatLaneSource.Ask] = [:]
        if let approval { asking[approval.memberID ?? ""] = .init(text: approval.command, code: true) }
        for question in pendingQuestions() where !question.isAsync { asking[question.memberID ?? ""] = .init(text: question.record.questions.first?.question ?? "") }
        let route = selectedRoute, labels = Dictionary(models.map { ($0.route, $0.label) }, uniquingKeysWith: { first, _ in first })
        return ChatLaneSource(entries: entries, team: team, tasks: teamTasks, todos: todos, agents: agents, busy: busy, stopping: interrupting, stopped: runStopped,
                              live: streamingEntryIDs(), asking: asking,
                              turnStarted: busy && turnStartedAt != nil ? Date().timeIntervalSince1970 - turnElapsed : nil,
                              solo: (route?.label ?? "Choose a model", selected?.effort ?? "", route?.route ?? "", route?.id ?? ""),
                              label: { labels[$0] ?? $0 })
    }
}
