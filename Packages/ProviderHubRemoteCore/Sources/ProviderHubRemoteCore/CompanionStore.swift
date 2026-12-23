import Foundation

public struct RemoteChat: Codable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var status: String
    public var busy: Bool
    public var pendingApproval: Bool
    public var modelLabel: String?
    public var providerLabel: String?
    public var accent: String?
    public var approvalMode: String?
    public var route: String?
    /// Busy in the Mac rail's sense: the run, a steer, a branch or a side chat.
    public var active: Bool?
    /// When the chat last changed, in whole epoch seconds (the desktop wire's
    /// field of the same name is ISO text; the companion's is a number).
    public var updated: Double?
    /// When the user last sent the chat a message (a send, a steer, an
    /// answer), in whole epoch seconds: the list's order (`listOrder`).
    /// Replies, helpers and Team members never move it; Hosts before the
    /// field leave it nil.
    public var lastUserMessage: Double?
    /// Messages banked to send later and when the next is due (nil when every
    /// banked one failed); both absent when nothing is banked.
    public var scheduledCount: Int?
    public var scheduledNext: Double?
    /// How many of them wait on work (a turn, a Team member or a task)
    /// rather than a time; absent when none do.
    public var scheduledAfter: Int?
    /// The folder the chat works in, as the Mac's rail groups it. Hosts
    /// before the field leave it nil, and the remote shows no Workspaces.
    public var workspace: String?
    public init(id: String, title: String, status: String, busy: Bool, pendingApproval: Bool) {
        self.id = id
        self.title = title
        self.status = status
        self.busy = busy
        self.pendingApproval = pendingApproval
    }

    /// A row of the Mac's list as JSONSerialization hands it over; nil without
    /// what every Mac sends.
    init?(json row: [String: Any]) {
        guard let id = row["id"] as? String, let title = row["title"] as? String, let status = row["status"] as? String,
              let busy = row["busy"] as? Bool, let pendingApproval = row["pendingApproval"] as? Bool else { return nil }
        self.init(id: id.native, title: title.native, status: status.native, busy: busy, pendingApproval: pendingApproval)
        func text(_ key: String) -> String? { (row[key] as? String)?.native }
        func number(_ key: String) -> NSNumber? { row[key] as? NSNumber }
        modelLabel = text("modelLabel"); providerLabel = text("providerLabel"); accent = text("accent")
        approvalMode = text("approvalMode"); route = text("route"); workspace = text("workspace")
        active = row["active"] as? Bool
        updated = number("updated")?.doubleValue; lastUserMessage = number("lastUserMessage")?.doubleValue
        scheduledCount = number("scheduledCount")?.intValue; scheduledAfter = number("scheduledAfter")?.intValue
        scheduledNext = number("scheduledNext")?.doubleValue
    }
    static func list(json value: Any?) throws -> [RemoteChat] {
        guard let rows = (value ?? []) as? [Any] else { throw RemoteProtocolError.rejected }
        return try rows.map { row in
            guard let row = row as? [String: Any], let chat = RemoteChat(json: row) else { throw RemoteProtocolError.rejected }
            return chat
        }
    }
}

public struct RemoteEntry: Equatable, Identifiable {
    public var id: String
    public var role: String
    public var text: String
    public var summary: String
    public var detail: String
    public var tool: String
    public var memberName: String
    public var isError: Bool
    public var isLive: Bool = false
    public var question: RemoteQuestion? = nil
    public var route: String = ""
    public var memberID: String = ""
    public var agentID: String = ""
    public var time: Double? = nil
    public var changedFiles: [String] = []
    public var contributionID: String = ""
    public var presentationRole: String? = nil
    public var attachments: [RemoteAttachment] = []
    public var mentions: [CompanionMentionChip] = []
    /// When a message the Mac delivered at a set time was due; `time` is when it went.
    public var scheduledFor: Double? = nil
    /// A message the Mac's Tasks board posted; the transcript labels it "From Tasks".
    public var fromTasks = false
    /// A Panel lane's row: the dispatch its member works on (docs/chat-panel.md).
    public var dispatchID = ""
    /// A Fleet stand-in's members (ChatTranscriptFleets.Member.encoded); never on the wire.
    public var fleetMembers: [String] = []

    /// The stand-in a Panel lane's card carries in an outline (ChatTranscriptLanes.gather).
    public static func laneCard(_ dispatchID: String, first: RemoteEntry) -> RemoteEntry {
        var card = RemoteEntry(id: ChatTranscriptLanes.segmentID(dispatchID), role: ChatTranscriptLanes.kind, text: "", summary: "",
                               detail: "", tool: "", memberName: first.memberName, isError: false)
        card.route = first.route; card.memberID = first.memberID; card.time = first.time; card.dispatchID = dispatchID
        return card
    }

    /// The stand-in a Fleet carries in an outline (ChatTranscriptFleets.gather):
    /// its caller is the lanes' lead when known, otherwise the first row's member.
    public static func fleet(_ id: String, first: RemoteEntry, members: [String], lead: String?) -> RemoteEntry {
        var fleet = RemoteEntry(id: id, role: ChatTranscriptFleets.kind, text: "", summary: "", detail: "", tool: "",
                                memberName: lead == nil ? first.memberName : "", isError: false)
        fleet.route = first.route; fleet.memberID = lead ?? first.memberID; fleet.time = first.time
        fleet.fleetMembers = members
        return fleet
    }

    /// A reply known only by its text so far.
    static func streaming(_ id: String, text: String) -> RemoteEntry {
        var row = decode(["role": "assistant", "text": text], fallback: id)
        row.isLive = true
        return row
    }

    static func decode(_ row: [String: Any], fallback: String) -> RemoteEntry {
        func text(_ key: String) -> String { (row[key] as? String)?.native ?? "" }
        let identifier = text("id")
        var decoded = RemoteEntry(id: identifier == "legacy" || identifier == "" ? fallback : identifier, role: row["role"] is String ? text("role") : "note",
                    text: text("text"), summary: text("summary"), detail: text("detail"), tool: text("tool"),
                    memberName: text("memberName"), isError: row["isError"] as? Bool ?? false, isLive: row["isLive"] as? Bool ?? false)
        if let question = row["question"], let data = try? JSONSerialization.data(withJSONObject: question) {
            decoded.question = try? JSONDecoder().decode(RemoteQuestion.self, from: data)
        }
        decoded.route = text("route")
        decoded.memberID = text("memberID")
        decoded.contributionID = text("contributionID")
        decoded.dispatchID = text("dispatchID")
        decoded.presentationRole = (row["presentationRole"] as? String)?.native
        decoded.agentID = text("agentID")
        decoded.time = row["time"] as? Double
        decoded.scheduledFor = row["scheduledFor"] as? Double
        decoded.fromTasks = row["fromTasks"] as? Bool ?? false
        decoded.changedFiles = row["changedFiles"] as? [String] ?? []
        if let raw = row["attachments"], let data = try? JSONSerialization.data(withJSONObject: raw) {
            decoded.attachments = (try? JSONDecoder().decode([RemoteAttachment].self, from: data)) ?? []
        }
        if let raw = row["mentions"] as? [[String: Any]] {
            decoded.mentions = raw.compactMap { chip in
                guard let id = chip["id"] as? String, let name = chip["name"] as? String, let route = chip["route"] as? String,
                      let start = (chip["start"] as? NSNumber)?.intValue, let length = (chip["length"] as? NSNumber)?.intValue,
                      !id.isEmpty, !name.isEmpty, start >= 0, length > 1 else { return nil }
                return CompanionMentionChip(id: id, name: name, route: route, start: start, length: length)
            }
        }
        return decoded
    }
}

public struct RemoteApproval: Codable, Equatable {
    public var chat: String?
    public var id: String
    public var summary: String
    public var detail: String
    /// The Team member that asks (extension 11). An older Mac names it in the
    /// summary alone (`CompanionApprovalWords`).
    public var memberID: String?
    public var memberName: String?
    /// The Mac cut the action's words to fit (extension 11).
    public var truncated: Bool?
    /// Part of the action is not here. An older Mac cut its words at 500
    /// characters, and the details at 2,000, without saying so.
    public var isCut: Bool { truncated ?? (summary.unicodeScalars.count == 500 || detail.unicodeScalars.count == 2000) }
    public init(id: String, summary: String, detail: String) {
        self.id = id
        self.summary = summary
        self.detail = detail
    }
}

public struct RemoteSnapshot: Codable, Equatable {
    public var cursor: Int
    public var chats: [RemoteChat]
    public var approval: RemoteApproval?
    public var selectedID: String?
}

public struct RemoteDelta: Codable, Equatable {
    public var cursor: Int
    public var event: String
    public var message: String?
    public var chats: [RemoteChat]?
    public var approval: RemoteApproval?
}

/// Cursor rules shared with the Mac bridge: contiguous deltas apply once;
/// a hole is not guessed. The phone never holds provider credentials.
public struct CompanionStore: Equatable {
    public private(set) var cursor = 0
    public private(set) var chats: [RemoteChat] = []
    public private(set) var approval: RemoteApproval?
    public private(set) var selectedID: String?
    public private(set) var notices: [String] = []
    /// The event sequence has a hole, and only a whole copy from the Mac mends it.
    public private(set) var needsSnapshot = false
    private var askedForSnapshot = false
    public private(set) var acks: [String: Bool] = [:]
    /// The request the latest acknowledgement answered. A control's
    /// completion runs as its ack is received, so there it names that control.
    public private(set) var lastAcknowledged: String?
    /// Every row held, oldest first: questions still open from before the
    /// others (`ahead`), the pages the user scrolled back to and rows that have
    /// left the newest page, then that page.
    public private(set) var visibleEntries: [RemoteEntry] = [] { didSet { rowChanges &+= 1 } }
    /// Moves on with every change to the rows, for a reader that would
    /// otherwise compare them all to find out.
    public private(set) var rowChanges = 0
    /// How many of them are the newest page, the part a snapshot sends whole.
    private var newest = 0
    /// How many at the front the Mac sent ahead of their page: a question that
    /// still waits for its answer comes however old it is, and rows can be
    /// missing between it and the next.
    private var ahead = 0
    /// The first row of those held without a gap: older pages come before it.
    public var firstInOrder: RemoteEntry? { ahead < visibleEntries.count ? visibleEntries[ahead] : visibleEntries.first }
    static let page = 30
    /// The newest page.
    public var entries: [RemoteEntry] { Array(visibleEntries.suffix(newest)) }
    private var older: Int { visibleEntries.count - newest }
    public private(set) var controls: [String: RemoteValue] = [:]
    /// The last request a panel answered, by panel (the Mac names it on a
    /// Team panel since options version 4), and the notice it came with:
    /// empty when the change was taken, the reason when it was not. Other
    /// updates of the panel leave both as they were; another chat clears them.
    public private(set) var controlRequests: [String: String] = [:]
    public private(set) var controlNotices: [String: String] = [:]
    public private(set) var turnSummaries: [RemoteValue] = []
    public private(set) var hasOlder = false
    /// State events belong to this selected chat; recent-list summaries may
    /// arrive later and must not close a run that is still active.
    public private(set) var selectedBusy: Bool?
    public private(set) var selectedInterrupting = false
    public private(set) var selectedStatus = ""
    /// The host's start time for the selected run, available even with an empty transcript tail.
    public private(set) var selectedTurnStartedAt: Date?
    public var transcript: String { entries.map { "\($0.role): \($0.text)\n\n" }.joined() }

    public init() {}

    /// Panels that belong to no chat and survive a change of selection: the
    /// Mac's own options, the model catalogue and the Tasks board.
    public static let keptControls: Set<String> = ["version", "extensionVersion", "models", "browserEnabled", "options", "tasks"]

    public mutating func receive(_ message: [String: Any]) throws {
        guard let method = message["method"] as? String,
              let params = message["params"] as? [String: Any] else { throw RemoteProtocolError.rejected }
        func decode<T: Decodable>(_ type: T.Type, _ value: Any) throws -> T {
            try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]))
        }
        if method == "session.snapshot" {
            cursor = params["cursor"] as? Int ?? 0
            chats = try RemoteChat.list(json: params["chats"])
            approval = try (params["approval"] as? [String: Any]).map { try decode(RemoteApproval.self, $0) }
            let selected = params["selected"] as? [String: Any]
            if selectedID != selected?["id"] as? String { leaveChat() }
            selectedID = selected?["id"] as? String
            applySelectedRun(selected)
            if older == ahead { hasOlder = selected?["hasMore"] as? Bool ?? false }
            controls = RemoteValue(json: params["controls"] ?? [String: Any]()).object
            setEntries(selected?["entries"])
            if let live = selected?["live"] as? String, !live.isEmpty {
                // An older Mac sends the latest part alone of a reply whose row
                // the copy leaves out. What is held of that one is better.
                let named = selected?["liveID"] as? String
                if let index = row(named ?? "live"), index >= older {
                    visibleEntries[index].text = Self.bounded(live); visibleEntries[index].isLive = true
                } else if named == nil || newest == 0 { append(.streaming(named ?? "live", text: live)) }
            }
            needsSnapshot = false; askedForSnapshot = false
        } else if method == "session.delta" {
            guard let next = params["cursor"] as? Int, next > cursor else { return }
            guard next == cursor + 1 else { needsSnapshot = true; return }
            guard let event = params["event"] as? [String: Any], let kind = event["event"] as? String else { throw RemoteProtocolError.rejected }
            cursor = next
            switch kind {
            case "state":
                if event["chat"] as? String == selectedID {
                    applySelectedRun(event)
                }
            case "history":
                if event["chat"] as? String == selectedID, let first = firstInOrder, event["before"] as? String == first.id {
                    let incoming = (event["entries"] as? [[String: Any]] ?? []).enumerated().map { RemoteEntry.decode($0.element, fallback: "history-\($0.offset)") }
                    // A question that came ahead takes its place in its page.
                    let page = Set(incoming.map(\.id)), held = Set(visibleEntries[ahead...].map(\.id))
                    let waiting = visibleEntries[..<ahead].filter { !page.contains($0.id) }
                    visibleEntries.replaceSubrange(..<ahead, with: waiting + incoming.filter { !held.contains($0.id) })
                    ahead = waiting.count
                    hasOlder = event["hasMore"] as? Bool ?? false
                }
            case "side_delta":
                if event["chat"] as? String == selectedID,
                   case .object(var side) = controls["side"], side["id"]?.text == event["side"] as? String {
                    var rows = side["entries"]?.rows ?? []
                    let id = event["id"] as? String ?? "side-live"
                    let index = rows.firstIndex { $0["id"].text == id } ?? rows.count
                    if index == rows.count { rows.append(.object(["id": .string(id), "role": .string("assistant"), "text": .string("")])) }
                    var row = rows[index].object
                    let current = row["text"]?.text ?? ""
                    let offset = event["offset"] as? Int ?? 0
                    if offset <= current.unicodeScalars.count, offset >= 0 {
                        let addition = (event["text"] as? String ?? "").unicodeScalars.dropFirst(current.unicodeScalars.count - offset)
                        row["text"] = .string(String(String.UnicodeScalarView((current + String(String.UnicodeScalarView(addition))).unicodeScalars.prefix(4000))))
                        rows[index] = .object(row); side["entries"] = .array(Array(rows.suffix(12))); controls["side"] = .object(side)
                    }
                }
            case "control":
                let owner = event["chat"] as? String
                if owner == nil || owner == selectedID, let panel = event["panel"] as? String {
                    let value = RemoteValue(json: event["value"] ?? NSNull())
                    // A panel that comes again unchanged keeps the one held, so
                    // whoever compares it later finds the same storage.
                    if controls[panel] != value { controls[panel] = value }
                    if let request = event["request"] as? String, !request.isEmpty {
                        controlRequests[panel] = request
                        controlNotices[panel] = event["notice"] as? String ?? ""
                    }
                    if let additional = event["alsoPanel"] as? String { controls[additional] = value }
                    if panel == "activity" || panel == "configuration", let value = controls[panel] {
                        let busy = panel == "configuration" ? value["runBusy"] : value["busy"]
                        if case .bool(let running) = busy {
                            selectedBusy = running
                            if panel == "activity" {
                                let activity = event["value"] as? [String: Any]
                                updateSelectedTurnStart(activity?["turnStartedAt"] as? Double)
                            } else if !running {
                                selectedTurnStartedAt = nil
                            }
                        }
                        if case .bool(let interrupting) = value["interrupting"] { selectedInterrupting = interrupting }
                        if case .string(let status) = value["status"] { selectedStatus = status }
                    }
                    if panel == "turnChanges", let value = controls[panel], !value["turnID"].text.isEmpty {
                        turnSummaries.removeAll { $0["turnID"] == value["turnID"] }
                        turnSummaries.append(value)
                        if turnSummaries.count > 32 { turnSummaries.removeFirst(turnSummaries.count - 32) }
                    }
                    if controls["version"] != .number(1) { controls["version"] = .number(1) }
                    // The board's notice answers whichever client refused (the
                    // Mac's own sheets too); a companion's refusals reach it as acks.
                    if panel != "tasks", let notice = event["notice"] as? String, !notice.isEmpty { note(notice) }
                }
            case "chats": chats = try RemoteChat.list(json: event["chats"])
            case "approval":
                var value = event["approval"] as? [String: Any]
                value?["chat"] = event["chat"]
                approval = try value.map { try decode(RemoteApproval.self, $0) }
            case "selected", "snapshot":
                let next = (event["id"] as? String) ?? (event["chat"] as? String)
                if next != selectedID {
                    controls = controls.filter { CompanionStore.keptControls.contains($0.key) }
                    leaveChat()
                }
                selectedID = next
                applySelectedRun(event)
                if older == ahead { hasOlder = event["hasMore"] as? Bool ?? false }
                setEntries(event["entries"])
            // "older_delta" is a piece of a row that has left the newest page,
            // which clients before it could only answer with a request.
            case "delta", "older_delta":
                if event["chat"] as? String == selectedID { write(event) }
            case "entry":
                if event["chat"] as? String == selectedID, let entry = event["entry"] as? [String: Any] {
                    place(RemoteEntry.decode(entry, fallback: "legacy-" + UUID().uuidString))
                }
            default:
                if let text = event["message"] as? String { note(text) }
            }
        } else if method == "session.ack", let id = params["requestId"] as? String {
            acks[id] = params["ok"] as? Bool ?? false
            lastAcknowledged = id
            if let error = params["error"] as? String { note(error) }
        }
    }

    /// Notices belong to what the person is doing now, as the Mac's do: a
    /// new send or another chat clears them, so one old error does not sit
    /// above every composer for the rest of the session.
    public mutating func clearNotices() { notices = [] }
    private mutating func note(_ text: String) {
        notices.append(text)
        if notices.count > 20 { notices.removeFirst(notices.count - 20) }
    }

    private mutating func applySelectedRun(_ state: [String: Any]?) {
        selectedBusy = state?["busy"] as? Bool
        selectedInterrupting = state?["interrupting"] as? Bool ?? false
        selectedStatus = state?["status"] as? String ?? ""
        updateSelectedTurnStart(state?["turnStartedAt"] as? Double)
    }

    private mutating func updateSelectedTurnStart(_ timestamp: Double?) {
        if selectedBusy == true, let timestamp, (0..<10_000_000_000).contains(timestamp) {
            selectedTurnStartedAt = Date(timeIntervalSince1970: timestamp)
        } else {
            selectedTurnStartedAt = nil
        }
    }

    private mutating func leaveChat() {
        visibleEntries = []; newest = 0; ahead = 0
        turnSummaries = []; controlRequests = [:]; controlNotices = [:]
    }

    private mutating func setEntries(_ value: Any?) {
        var incoming = (value as? [[String: Any]] ?? []).enumerated().map { RemoteEntry.decode($0.element, fallback: "snapshot-\($0.offset)") }
        for index in incoming.indices { incoming[index].text = Self.bounded(incoming[index].text) }
        // Questions from before the page come first. One that opens the page
        // itself counts as such too, which only asks for a row held already.
        let open = incoming.prefix { $0.question?.status == "pending" }.count
        let page = incoming.dropFirst(open < incoming.count ? open : 0)
        // A fresh tail snapshot can advance while the user reads history.
        // Retain the overlapping prefix, but never bridge an unknown gap.
        var history = visibleEntries[ahead..<older]
        if let first = page.first, let overlap = visibleEntries[older...].firstIndex(where: { $0.id == first.id }) {
            history = visibleEntries[ahead..<overlap]
        } else if !page.isEmpty && newest > 0 && !history.isEmpty {
            history = []
            hasOlder = true
        }
        // Nor keep a question that was settled while this device was away: the
        // copy names every one still open.
        let named = Set(incoming.map(\.id))
        if history.contains(where: { $0.question?.status == "pending" && !named.contains($0.id) }) {
            history = []
            hasOlder = true
        }
        let fresh = Set(page.map(\.id))
        var kept = history.filter { !fresh.contains($0.id) }, waiting: [RemoteEntry] = []
        for question in incoming.prefix(incoming.count - page.count) {
            if let index = kept.firstIndex(where: { $0.id == question.id }) { kept[index] = question } else { waiting.append(question) }
        }
        visibleEntries = waiting + kept + page
        ahead = waiting.count
        newest = min(page.count, Self.page)
    }

    /// A row by id, wherever it is held; the newest are the likeliest.
    private func row(_ id: String) -> Int? { visibleEntries.lastIndex { $0.id == id } }

    private mutating func append(_ row: RemoteEntry) {
        visibleEntries.append(row)
        visibleEntries[visibleEntries.count - 1].text = Self.bounded(row.text)
        newest = min(newest + 1, Self.page)
    }

    /// A piece of a reply goes to its row wherever that is held: in a Team one
    /// member can still be writing after the others have added a page of rows.
    /// Text from the middle of a row not held here, or that does not follow on
    /// from what is, is left out. The finished row comes whole, so neither is
    /// worth a request, and a copy taken then would not mend it.
    private mutating func write(_ event: [String: Any]) {
        let addition = event["text"] as? String ?? "", offset = event["offset"] as? Int
        let id = event["id"] as? String ?? "live"
        guard let index = row(id) else {
            // The start of a reply makes its row, if nothing announced it.
            if (offset ?? 0) == 0, event["event"] as? String == "delta" { append(.streaming(id, text: addition)) }
            return
        }
        if let offset {
            let overlap = Self.scalars(visibleEntries[index].text) - offset
            guard overlap >= 0 else { return }
            if overlap == 0 { visibleEntries[index].text += addition }
            else { visibleEntries[index].text.unicodeScalars.append(contentsOf: addition.unicodeScalars.dropFirst(overlap)) }
        } else { visibleEntries[index].text += addition }
        visibleEntries[index].text = Self.bounded(visibleEntries[index].text)
        visibleEntries[index].isLive = true
    }

    /// A row that is new, or one held here as it now stands. One older than
    /// every row held, while the Mac has more before them, is history: it
    /// comes with its page rather than out of order at the end.
    private mutating func place(_ incoming: RemoteEntry) {
        if let index = row(incoming.id) ?? (incoming.role == "assistant" ? row("live") : nil) {
            visibleEntries[index] = incoming
            visibleEntries[index].text = Self.bounded(incoming.text)
        } else if hasOlder, let time = incoming.time, let first = firstInOrder?.time, time < first {
            return
        } else { append(incoming) }
    }

    /// The Mac sends at most this much of one row's text, in Unicode scalars.
    private static let textLimit = 8000
    private static func bounded(_ text: String) -> String {
        guard text.utf8.count > textLimit, scalars(text) > textLimit else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(textLimit)))
    }
    /// Counted over the bytes: every streamed piece asks this of its row.
    private static func scalars(_ text: String) -> Int {
        text.utf8.withContiguousStorageIfAvailable { bytes in
            var count = 0
            for byte in bytes where byte & 0xC0 != 0x80 { count += 1 }
            return count
        } ?? text.unicodeScalars.count
    }

    /// Whether to ask the Mac for a whole copy now: once for each hole. Every
    /// message until the copy lands finds the same hole, and a request for
    /// each of them had the Mac send the chat over and over.
    public mutating func takeSnapshotRequest() -> Bool {
        guard needsSnapshot, !askedForSnapshot else { return false }
        askedForSnapshot = true
        return true
    }

    public mutating func apply(method: String, snapshot: RemoteSnapshot? = nil, delta: RemoteDelta? = nil, requestId: String? = nil, ok: Bool? = nil) {
        switch method {
        case "session.snapshot":
            guard let snapshot else { return }
            cursor = snapshot.cursor
            chats = snapshot.chats
            approval = snapshot.approval
            selectedID = snapshot.selectedID
            selectedTurnStartedAt = nil
            needsSnapshot = false; askedForSnapshot = false
        case "session.delta":
            guard let delta else { return }
            if delta.cursor <= cursor { return }
            if delta.cursor != cursor + 1 {
                needsSnapshot = true
                return
            }
            cursor = delta.cursor
            if let chats = delta.chats { self.chats = chats }
            if delta.event == "approval" { approval = delta.approval }
            if let message = delta.message { note(message) }
        case "session.ack":
            if let requestId, let ok { acks[requestId] = ok; lastAcknowledged = requestId }
        default:
            break
        }
    }
}

public struct RemoteCommand: Codable, Equatable {
    public var v: Int
    public var proto: String
    public var method: String
    public var requestId: String
    public var pane: String?
    public var chat: String?
    public var text: String?
    public var approvalId: String?
    public var allow: Bool?
    public var questionId: String?
    public var answers: [String: [String]]?
    public var dismiss: Bool?
    public var action: String?
    public var arguments: [String: RemoteValue]?
    /// Composer chips for this send. Absent means the message addresses the whole Team.
    public var mentions: [CompanionMentionChip]?

    public init(method: String, requestId: String, chat: String? = nil, text: String? = nil, approvalId: String? = nil, allow: Bool? = nil) {
        self.v = 1
        self.proto = "providerhub-remote-app-v1"
        self.method = method
        self.requestId = requestId
        self.chat = chat
        self.text = text
        self.approvalId = approvalId
        self.allow = allow
    }
}
