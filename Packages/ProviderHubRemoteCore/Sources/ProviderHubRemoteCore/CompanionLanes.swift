import Foundation

// The selected chat's lanes on a companion: who is at work, on what, what each
// last said, and what waits on the user (docs/chat-lanes.md). They are read
// from the panels and rows the Mac already sends, by the rules the Mac's own
// Lanes follow (ChatLaneRules). A Mac sends a chat's newest rows and pages in
// the rest, so a member that last spoke before them has its state and its task
// here but no words until they are loaded.

/// One agent on the selected chat.
public struct CompanionLane: ChatLanePlaced, Equatable {
    public var id: String
    /// The Team member it is; nil for a solo chat's model and for a helper.
    public var memberID: String?
    /// The lane this helper works for.
    public var parent: String?
    public var name: String
    public var model: String
    public var effort = ""
    public var route: String
    public var rank = ChatPanelRank.member
    public var state: ChatLaneState
    public var task: ChatLaneTask?
    /// Tasks it holds besides the one in hand.
    public var queued = 0
    public var started: Double?
    public var ended: Double?
    /// The last thing it said in this run, of the rows this device holds.
    public var message: RemoteEntry?
    /// That message is still arriving.
    public var speaking = false
    /// The tools beside that message.
    public var fold: [RemoteEntry] = []
    public var todos: [ChatTodoItem] = []
    /// The Mac's counts, which cover a list that arrived shortened.
    public var todosDone = 0
    public var todosTotal = 0
    /// What it asks for, or why it waits, failed or stopped.
    public var reason = ""
    /// It asks to run something: the reason is the command.
    public var asksCode = false

    public init(id: String, memberID: String? = nil, parent: String? = nil, name: String, model: String = "", route: String = "", state: ChatLaneState) {
        self.id = id; self.memberID = memberID; self.parent = parent; self.name = name; self.model = model; self.route = route; self.state = state
    }

    /// The reason on one line: a question's words, or the whole of an action.
    public var asks: String { asksCode ? ChatLaneRules.oneLine(reason) : ChatLaneRules.preview(reason) }
    /// "Opus 5.6 · High", or "High effort" when the model is already the lane's name.
    public var identity: String {
        let effort = effort.isEmpty ? "" : ChatSharedEffort.title(effort)
        if model == name { return effort.isEmpty ? "" : effort + " effort" }
        return [model, effort].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// An approval's words, as the Mac's cards read them. The Host's summary is
/// one text: "Team · Name: " for a member's, then "Run in <folder>:" on a line
/// of its own before a command.
public struct CompanionApprovalWords: Equatable {
    /// The member that asks; empty for a solo chat's.
    public var member = ""
    /// "Run in /folder", without its colon; empty when the summary has no such line.
    public var frame = ""
    /// The command or the change it asks to make.
    public var action: String

    public init(_ approval: RemoteApproval, members: [String] = []) {
        self.init(approval.summary, members: members + [approval.memberName ?? ""])
        if let name = approval.memberName { member = name }
    }
    /// `members` are the chat's names: only one of them is taken for a member.
    public init(_ summary: String, members: [String] = []) {
        action = summary
        for name in members where !name.isEmpty && name.count > member.count && summary.hasPrefix("Team · " + name + ": ") {
            member = name
            action = String(summary.dropFirst(("Team · " + name + ": ").count))
        }
        let lines = action.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        if lines.count == 2, lines[0].hasPrefix("Run in "), lines[0].hasSuffix(":") {
            frame = String(lines[0].dropLast()); action = String(lines[1])
        }
    }
}

/// One thing for the user to settle, above the composer.
public struct CompanionNeed: Identifiable, Equatable {
    public enum Kind: Equatable {
        /// An agent has stopped on it, unless its `mode` says it can wait.
        case question(RemoteQuestion)
        case approval(RemoteApproval)
        /// A member asked in its reply; the composer answers it.
        case input(CompanionLane)
        case failure(CompanionLane)
    }
    public var id: String
    public var kind: Kind
    /// The lane it is about, when it is a member's.
    public var lane: String?
    /// Somebody is held up until it is settled.
    public var blocks: Bool {
        if case .question(let question) = kind { return question.mode == "wait" }
        return true
    }
}

/// Everything Lanes says about a chat.
public struct CompanionLanes: Equatable {
    /// A solo chat's one lane.
    public static let soloID = "solo"

    /// What the lanes are read from: the store's selected chat, and what the
    /// model knows about its run.
    public struct Source {
        public var entries: [RemoteEntry]
        /// The chat's panels (`CompanionStore.controls`).
        public var controls: [String: RemoteValue]
        public var approval: RemoteApproval?
        public var busy: Bool
        /// The run's own status words.
        public var status: String
        public var turnStarted: Double?
        /// The rows still being written.
        public var live: Set<String>
        /// The solo chat's model.
        public var solo: (name: String, route: String)
        public init(entries: [RemoteEntry], controls: [String: RemoteValue], approval: RemoteApproval? = nil, busy: Bool, status: String = "",
                    turnStarted: Double? = nil, live: Set<String> = [], solo: (name: String, route: String) = ("Assistant", "")) {
            self.entries = entries; self.controls = controls; self.approval = approval; self.busy = busy; self.status = status
            self.turnStarted = turnStarted; self.live = live; self.solo = solo
        }
    }

    /// In roster order; a solo chat has one. Each helper at work follows the
    /// lane it works for, or stands alone where the Mac does not say.
    public private(set) var lanes: [CompanionLane] = []
    /// Everything waiting, most pressing first.
    public private(set) var needs: [CompanionNeed] = []
    /// The last reply of a run that is over.
    public private(set) var answer: RemoteEntry?
    public private(set) var run = ChatLaneRun()

    public init() {}

    public init(_ source: Source) {
        let team = source.controls["team"] ?? .null, enabled = team["enabled"].flag, members = enabled ? team["members"].rows : []
        let rows = source.entries.map(RemoteTranscriptItem.init), names = members.map { $0["name"].text }
        let stopped = !source.busy && (["Stopped", "Interrupted", "Team stopped"].contains(source.status)
                                       || enabled && ["stopped", "interrupted"].contains(team["status"].text))
        // Whoever has stopped to ask, and what: a solo chat's by "".
        let questions = source.entries.filter { $0.question?.status == "pending" }
        let words = source.approval.map { CompanionApprovalWords($0, members: names) }
        // A Mac before extension 11 names the member in the words alone.
        let approver = source.approval.map { approval in
            approval.memberID ?? members.first { words?.member.isEmpty == false && $0["name"].text == words?.member }?["id"].text ?? ""
        }
        var asking: [String: (text: String, code: Bool)] = [:]
        if let words, let approver { asking[approver] = (words.action, true) }
        for row in questions where row.question?.mode == "wait" { asking[enabled ? row.memberID : ""] = (row.question?.questions.first?.question ?? "", false) }

        // A Panel member's rows are its current dispatch's, not an earlier one's.
        let dispatches = Dictionary(team["dispatches"].rows.filter { !$0["to"].text.isEmpty }.map { ($0["to"].text, $0) }, uniquingKeysWith: { _, newest in newest })
        func running(_ member: String) -> RemoteValue? { dispatches[member].flatMap { ChatTranscriptLanes.running($0["status"].text) ? $0 : nil } }
        let readings = ChatLaneRules.readings(rows, team: enabled, busy: source.busy, turnStarted: source.turnStarted) { running($0)?["id"].text }

        let todos = CompanionTodoLists(source.controls["todos"])
        if members.isEmpty {
            let last = rows.last { $0.kind != "notice" && !$0.isHiddenReaction }
            let state = ChatLaneRules.state(soloAsks: !asking.isEmpty, busy: source.busy, last: last?.kind, stopped: stopped)
            var lane = CompanionLane(id: Self.soloID, name: source.solo.name, model: source.solo.name, route: source.solo.route, state: state)
            lane.effort = source.controls["configuration"]?["effort"].text ?? ""
            if let todos, !todos.team, let list = todos.lanes.first { lane.keep(list) }
            // A solo chat has no task board: the to-do it is on is its task.
            if let doing = lane.todos.first(where: { $0.status == .inProgress }) { lane.task = ChatLaneTask(title: doing.content, status: "in_progress") }
            if state == .failed { lane.reason = last?.text ?? "" } else if let ask = asking.values.first { (lane.reason, lane.asksCode) = ask }
            lane.read(readings[""], source: source, dispatch: nil)
            lanes = [lane] + Self.helpers(source, members: [])
        } else {
            let board = RemoteTeamTasks(source.controls["teamTasks"] ?? .null)
            for member in members {
                let id = member["id"].text, choice = member["choice"].text, dispatch = dispatches[id], held = running(id), ask = asking[id]
                var lane = CompanionLane(id: id, memberID: id, name: member["name"].text, model: member["label"].text,
                                         route: member["route"].text.isEmpty ? String(choice.prefix { $0 != "|" }) : member["route"].text,
                                         state: ChatLaneRules.state(member: member["status"].text, asks: ask != nil, busy: source.busy))
                lane.effort = member["effort"].text; lane.rank = ChatPanelRank(member["rank"].text)
                if let todos, todos.team, let list = todos.lanes.first(where: { $0.id == id }) { lane.keep(list) }
                let sent = held.flatMap { $0["taskTitle"].text.isEmpty ? nil : $0 }
                (lane.task, lane.queued) = ChatLaneRules.task(
                    dispatched: sent.map { ChatLaneTask(id: $0["task"].text.isEmpty ? nil : $0["task"].text, title: $0["taskTitle"].text, status: "in_progress", from: $0["fromName"].text) },
                    board: board?.tasks(of: id).map { .init(id: $0.id, title: $0.title, status: $0.status, finished: Self.stamp($0.completedAt ?? $0.updated)) } ?? [],
                    doing: lane.todos.first { $0.status == .inProgress }?.content, state: lane.state)
                lane.reason = ChatLaneRules.reason(lane.state, status: member["status"].text, asks: ask?.text, failure: Self.said(member["failureReason"]),
                                                   limit: Self.said(team["limitReason"]), waits: member["waitReason"].text, next: member["nextStep"].text, dispatched: sent != nil)
                lane.asksCode = lane.state == .asks && ask?.code == true
                lane.read(readings[id], source: source, dispatch: dispatch)
                lanes.append(lane)
                lanes += Self.helpers(source, members: names, of: id)
            }
            lanes += Self.helpers(source, members: names)
        }

        needs = Self.needs(lanes, questions: questions, approval: source.approval, approver: approver)
        run = ChatLaneRun.last(rows, stopped: stopped)
        if !source.busy { answer = ChatLaneRules.answer(rows, boss: lanes.first { $0.rank == .boss }?.memberID)?.entry }
    }

    /// Questions an agent has stopped on, an approval, a member that asked in
    /// its reply, failures, then questions that can wait: the Mac's own order.
    private static func needs(_ lanes: [CompanionLane], questions: [RemoteEntry], approval: RemoteApproval?, approver: String?) -> [CompanionNeed] {
        func ask(_ row: RemoteEntry) -> CompanionNeed? {
            row.question.map { CompanionNeed(id: "question:" + $0.id, kind: .question($0), lane: row.memberID.isEmpty ? nil : row.memberID) }
        }
        var out = questions.filter { $0.question?.mode == "wait" }.compactMap(ask)
        if let approval { out.append(CompanionNeed(id: "approval:" + approval.id, kind: .approval(approval), lane: approver.flatMap { $0.isEmpty ? nil : $0 })) }
        out += lanes.filter { lane in
            lane.state == .asks && !questions.contains { $0.memberID == lane.memberID ?? "" } && approver != lane.memberID ?? ""
        }.map { CompanionNeed(id: "input:" + $0.id + ":" + ($0.message?.id ?? ""), kind: .input($0), lane: $0.id) }
        out += lanes.filter { $0.state == .failed && $0.parent == nil }.map { lane in
            // A failure is dismissed for the run it happened in, not for good.
            CompanionNeed(id: "failure:" + lane.id + ":" + (lane.message?.id ?? "") + ":" + String(Int(lane.ended ?? 0)), kind: .failure(lane), lane: lane.id)
        }
        return out + questions.filter { $0.question?.mode != "wait" }.compactMap(ask)
    }

    /// Helpers still at work. A Mac before extension 11 does not say which
    /// member sent for one, or what for: a solo chat's are its model's, and a
    /// Team's stand on their own after the members.
    private static func helpers(_ source: Source, members: [String], of member: String? = nil) -> [CompanionLane] {
        (source.controls["agents"]?.rows ?? []).enumerated().compactMap { index, agent in
            guard ["working", "running", "approval"].contains(agent["status"].text) else { return nil }
            let owner = agent["memberID"].text
            guard members.isEmpty || owner == member ?? "" else { return nil }
            var lane = CompanionLane(id: "helper:" + agent["id"].text, parent: members.isEmpty ? soloID : member, name: "Helper \(index + 1)",
                                     model: agent["label"].text, route: agent["route"].text, state: .working)
            let rows = agent["entries"].rows
            if !agent["task"].text.isEmpty { lane.task = ChatLaneTask(title: agent["task"].text, status: "in_progress") }
            if case .number(let time) = rows.first?["time"] ?? .null { lane.started = time }
            return lane
        }
    }

    /// A time as text that orders as the times do.
    private static func stamp(_ time: Double?) -> String { time.map { String(format: "%020.3f", $0) } ?? "" }
    private static func said(_ value: RemoteValue) -> String? { value.text.isEmpty ? nil : value.text }
}

private extension CompanionLane {
    mutating func keep(_ list: CompanionTodoLists.Lane) { todos = list.items; todosDone = list.done; todosTotal = list.total }

    mutating func read(_ reading: ChatLaneReading<RemoteTranscriptItem>?, source: CompanionLanes.Source, dispatch: RemoteValue?) {
        func time(_ key: String) -> Double? { if case .number(let value)? = dispatch?[key] { return value }; return nil }
        (started, ended) = ChatLaneRules.times(state, dispatched: (time("time"), time("ended")), reading: reading, turnStarted: source.turnStarted)
        guard let reading else { return }
        message = reading.message?.entry
        fold = reading.fold.map(\.entry)
        speaking = reading.message.map { source.live.contains($0.id) } ?? false
    }
}
