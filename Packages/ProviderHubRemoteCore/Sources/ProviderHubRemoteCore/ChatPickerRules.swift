import Foundation

// The model and roster pickers' rules, without their views: the rows a picker
// browses and how its rail and search list them, the roster it drafts, what
// stops that roster being committed and what the commit asks for, and the
// Team presets kept on a device. The Mac app and the iOS companion draw these
// in SwiftUI (ChatSharedModelPicker.swift, ChatSharedRosterPicker.swift);
// Provider Hub Remote draws them in AppKit on macOS 11. One copy of the rules
// keeps the three pickers saying and sending the same thing.

/// One speed beyond Standard that Provider Hub offers for a model, e.g.
/// Fast ("2x speed · 2x usage") or Ultrafast. Standard is implicit.
public struct ChatPickerSpeed: Decodable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public var detail: String
    public init(id: String, label: String, detail: String) {
        self.id = id; self.label = label; self.detail = detail
    }

    /// Concise usage multiplier parsed from `detail` (e.g. "2x", "6x"), or nil.
    public var shortTag: String? {
        let tokens = detail
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "·", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        for (index, token) in tokens.enumerated() where index + 1 < tokens.count {
            if tokens[index + 1].lowercased().hasPrefix("usage"), token.lowercased().hasSuffix("x") {
                return token
            }
        }
        return nil
    }
}

/// A model as a picker lists it. Each shell adds the colours it draws with
/// (ChatPickerChoice in SwiftUI).
public protocol ChatPickerRow: Identifiable where ID == String {
    var label: String { get }
    var accountLabel: String { get }
    var context: Int? { get }
    var efforts: [String] { get }
    var connectionID: String { get }
    var connectionLabel: String { get }
    var speedOptions: [ChatPickerSpeed] { get }
    /// A Team seat needs a model that can call tools.
    var supportsTools: Bool { get }
    /// Stable model key shared across accounts for the same route (`route|account` -> `route`).
    var routeKey: String { get }
    /// Concise credential source badge ("CLI", "API", "Vibe", "Local") when known.
    var sourceLabel: String { get }
}

public extension ChatPickerRow {
    var speedOptions: [ChatPickerSpeed] { [] }
    var routeKey: String {
        if let bar = id.firstIndex(of: "|"), bar > id.startIndex {
            return String(id[..<bar])
        }
        return id
    }
    var sourceLabel: String { "" }
}

/// A reasoning effort as every shell names it: "Extra high" for xhigh,
/// "Default" for the provider's own choice.
public enum ChatSharedEffort {
    public static func title(_ effort: String) -> String {
        if effort.isEmpty { return "Default" }
        return effort.lowercased() == "xhigh" ? "Extra high" : effort.prefix(1).uppercased() + effort.dropFirst()
    }

    /// Compact label for ticks beneath the horizontal effort slider.
    public static func shortTitle(_ effort: String) -> String {
        switch effort.lowercased() {
        case "": return "Default"
        case "none": return "None"
        case "minimal": return "Min"
        case "low": return "Low"
        case "medium": return "Med"
        case "high": return "High"
        case "xhigh": return "Xhigh"
        case "max": return "Max"
        case "ultra": return "Ultra"
        default: return title(effort)
        }
    }

    /// Indices whose tick labels show beneath the horizontal effort slider without crowding.
    public static func sliderLabelIndices(count: Int, selectedIndex: Int?) -> Set<Int> {
        guard count > 0 else { return [] }
        if count <= 4 { return Set(0..<count) }
        var indices = Set<Int>()
        if let selectedIndex, (0..<count).contains(selectedIndex) {
            indices.insert(selectedIndex)
        }
        if !(count >= 7 && selectedIndex == 1) { indices.insert(0) }
        if !(count >= 7 && selectedIndex == count - 2) { indices.insert(count - 1) }
        let mid = (count - 1) / 2
        if selectedIndex.map({ abs($0 - mid) >= 2 }) ?? true {
            indices.insert(mid)
        }
        return indices
    }

    /// Whether an effort tier gets the sparkle dot at the top end of the slider.
    public static func isTopSpecial(_ effort: String) -> Bool {
        let lower = effort.lowercased()
        return lower == "ultra" || lower == "max"
    }
}

/// One logical model in a picker list, grouping every account/source row
/// that serves the same `(connectionID, routeKey)` in catalogue order.
public struct ChatPickerModelGroup<Row: ChatPickerRow>: Identifiable {
    public let id: String
    public let rows: [Row]

    public init(id: String, rows: [Row]) {
        self.id = id
        self.rows = rows
    }

    /// The row representing this model: the selected choice if it belongs to
    /// this group, otherwise the first row in catalogue order.
    public func activeRow(selectedID: String) -> Row {
        rows.first { $0.id == selectedID } ?? rows[0]
    }

    /// Whether this group holds `choiceID`.
    public func contains(choiceID: String) -> Bool {
        rows.contains { $0.id == choiceID }
    }
}

/// How a picker lists its rows, and what a newly chosen row keeps.
public enum ChatPickerList {
    /// Each connection once, in catalogue order: the provider rail.
    public static func connections<Row: ChatPickerRow>(_ rows: [Row]) -> [String] {
        var seen = Set<String>()
        return rows.compactMap { seen.insert($0.connectionID).inserted ? $0.connectionID : nil }
    }

    /// The rail's connection; while searching, every row whose model,
    /// provider or account matches, whatever its connection.
    public static func visible<Row: ChatPickerRow>(_ rows: [Row], connection: String, search: String,
                                                  favourites: ChatPickerFavourites? = nil) -> [Row] {
        rows.filter { row in
            let matchesRail = favourites?.contains(row.id) ?? (search.isEmpty ? row.connectionID == connection : true)
            return matchesRail &&
                (search.isEmpty || (row.label + " " + row.connectionLabel + " " + row.accountLabel).localizedCaseInsensitiveContains(search))
        }
    }

    /// An effort carries over to a newly chosen model that offers it;
    /// otherwise that model's own default.
    public static func effort<Row: ChatPickerRow>(_ effort: String, on row: Row?) -> String {
        row?.efforts.contains(effort) == true ? effort : ""
    }

    /// A speed carries over the same way; otherwise Standard.
    public static func speed<Row: ChatPickerRow>(_ speed: String, on row: Row?) -> String {
        row?.speedOptions.contains(where: { $0.id == speed }) == true ? speed : ""
    }

    /// Groups visible rows by `(connectionID, routeKey)` while preserving exact
    /// catalogue order for both models and their inline accounts.
    public static func grouped<Row: ChatPickerRow>(_ rows: [Row]) -> [ChatPickerModelGroup<Row>] {
        var order: [String] = []
        var buckets: [String: [Row]] = [:]
        for row in rows {
            let key = row.connectionID + "\u{1F}" + row.routeKey
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(row)
        }
        return order.compactMap { key in buckets[key].map { ChatPickerModelGroup(id: key, rows: $0) } }
    }

    /// Whether a model group shows its inline account strip: whenever multiple
    /// accounts are visible for the model, or a single filtered/favourited row
    /// belongs to a multi-account model in `allChoices` so account identity stays clear.
    public static func showsAccounts<Row: ChatPickerRow>(for group: ChatPickerModelGroup<Row>, in allChoices: [Row]) -> Bool {
        if group.rows.count > 1 { return true }
        guard let only = group.rows.first else { return false }
        let total = allChoices.reduce(0) { count, row in
            count + (row.connectionID == only.connectionID && row.routeKey == only.routeKey ? 1 : 0)
        }
        return total > 1
    }

    /// Compact context-window badge: "1M", "2M", "200K", "950K".
    public static func contextBadge(_ context: Int?) -> String? {
        guard let context, context > 0 else { return nil }
        if context >= 1_000_000 {
            if context <= 1_050_000 { return "1M" }
            let tenths = Int((Double(context) / 100_000.0).rounded())
            if tenths % 10 == 0 { return "\(tenths / 10)M" }
            return "\(tenths / 10).\(tenths % 10)M"
        }
        if context >= 1_000 { return "\(context / 1_000)K" }
        return "\(context)"
    }

    /// Next speed tier in cycle order: Standard ("") -> Fast -> Ultrafast -> Standard.
    public static func nextSpeed<Row: ChatPickerRow>(after current: String, on row: Row?) -> String {
        guard let options = row?.speedOptions, !options.isEmpty else { return "" }
        let values = [""] + options.map(\.id)
        let next = ((values.firstIndex(of: current) ?? 0) + 1) % values.count
        return values[next]
    }

    /// Concise source tag for a credential mode ("CLI", "API", "Vibe", "Local").
    public static func sourceLabel(_ source: String?) -> String {
        switch (source ?? "").lowercased() {
        case "cli": return "CLI"
        case "keychain", "api", "environment": return "API"
        case "vibe": return "Vibe"
        case "local", "ollama": return "Local"
        default: return ""
        }
    }

    /// Shared source tag when every row in `rows` comes from the same credential source.
    public static func sharedSourceLabel<Row: ChatPickerRow>(_ rows: [Row]) -> String {
        let labels = Set(rows.map(\.sourceLabel).filter { !$0.isEmpty })
        return labels.count == 1 ? (labels.first ?? "") : ""
    }

    /// Concise inline account label, dropping a redundant source suffix when `headerSource` already shows it.
    public static func shortAccountLabel<Row: ChatPickerRow>(_ row: Row, headerSource: String) -> String {
        let label = row.accountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return "Default" }
        // Host rows pair verbose CHAT_SOURCE_LABELS suffixes ("Installed CLI",
        // "API key", "API key (environment)", "Vibe login") when a provider
        // lists multiple sources. Normalize to concise tags and strip when the
        // section header already carries that source.
        let aliases: [(verbose: String, short: String)] = [
            ("API key (environment)", "API"),
            ("Installed CLI", "CLI"),
            ("Vibe login", "Vibe"),
            ("API key", "API"),
        ]
        var normalized = label
        for alias in aliases {
            let suffix = " · " + alias.verbose
            if normalized.hasSuffix(suffix) {
                normalized = String(normalized.dropLast(suffix.count)) + " · " + alias.short
                break
            }
        }
        if !headerSource.isEmpty {
            let suffix = " · " + headerSource
            if normalized.hasSuffix(suffix) {
                let trimmed = String(normalized.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return normalized
    }
}

/// Keep model/account choice IDs, including rows temporarily absent from the catalogue.
public struct ChatPickerFavourites {
    public static let defaultsKey = "chatPickerFavouritesV1"
    private var ids: Set<String>

    public init(data: Data?) {
        ids = data.flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
    }

    public func contains(_ id: String) -> Bool { ids.contains(id) }

    public mutating func toggle(_ id: String) {
        if ids.remove(id) == nil { ids.insert(id) }
    }

    public var data: Data { (try? JSONEncoder().encode(ids.sorted())) ?? Data() }
}

// MARK: - The roster

/// Display rules for the roster picker on the host and both companions.
public enum ChatRosterMark: String {
    case idle, working, waiting, done

    public init(status: String, active: Bool = false) {
        switch status.lowercased() {
        case "working", "active", "running", "continuing": self = .working
        case "done", "completed", "team finished": self = .done
        case "waiting", "queued", "needs_input", "waiting for approval": self = .waiting
        default: self = active ? .working : .idle
        }
    }

    public static let macLimit = 8
    public static let phoneLimit = 4

    public static func accentSilhouette(_ runtimeProvider: String) -> Bool {
        ["antigravity", "gemini", "devin", "devin-cli"].contains(runtimeProvider)
    }

    public static func composerArtworkScale(logo: String?) -> CGFloat {
        // The full-bleed spark's catalogue scale draws beyond a composer slot.
        logo == "provider-logos/provider-logo-claude-spark.png" ? 0.8 : 1
    }
}

/// A seat as the picker drafts it.
public struct ChatRosterSeat: Identifiable, Equatable {
    public var id: String
    /// The Host's member ID for a seat already on the Team: the member keeps
    /// its slot, transcript rows and `@Name` tags through any change.
    public var member: String?
    public var name: String
    public var choice: String
    public var effort: String
    public var speed: String
    public var responsibility: String
    /// The name is still its model's own label, so a model change renames it.
    public var defaultName: Bool
    /// The seat's place in a Panel: "boss", "captain" or "member" (ChatPanelRank).
    /// A Team keeps it but ignores it.
    public var rank: String

    public init(id: String = UUID().uuidString, member: String? = nil, name: String, choice: String, effort: String = "",
                speed: String = "", responsibility: String = "", defaultName: Bool = true, rank: String = ChatPanelRank.member.rawValue) {
        self.id = id; self.member = member; self.name = name; self.choice = choice; self.effort = effort
        self.speed = speed; self.responsibility = responsibility; self.defaultName = defaultName; self.rank = rank
    }
}

/// A seat's place in a Panel (docs/chat-panel.md): the Boss and Captains take
/// untagged messages and dispatch tasks; members work the tasks.
public enum ChatPanelRank: String, CaseIterable {
    case boss, captain, member
    /// The runtime's MAX_CAPTAINS (chat_team.py).
    public static let maxCaptains = 3
    public init(_ text: String) { self = ChatPanelRank(rawValue: text) ?? .member }
    public var title: String { switch self { case .boss: return "Boss"; case .captain: return "Captain"; case .member: return "Member" } }
    /// SF Symbols that read on a seat chip at 9–10 points.
    public var symbol: String { switch self { case .boss: return "crown.fill"; case .captain: return "star.fill"; case .member: return "person.fill" } }
    public var lead: Bool { self != .member }
}

/// A Team's run settings as the picker edits them. The limits are typed text:
/// blank is no limit.
public struct ChatRosterRun: Equatable {
    public static let contextPresets = [16_000, 32_000, 64_000, 120_000, 128_000, 200_000, 325_000, 500_000, 650_000, 1_000_000, 2_000_000]
    /// The runtime's MAX_PROCESSES (chat_execution.py).
    public static let processRange = 1...16
    public var mode: String
    public var minutes: String
    public var tokens: String
    public var contextTokens: Int
    public var processes: Int
    /// "team": every member takes an untagged message. "panel": the Boss and
    /// Captains take it and dispatch tasks to the members.
    public var structure: String
    /// A member parked at a usage limit is tried again, on the same model and
    /// account, when the limit resets (docs/chat-team.md, "Failed requests").
    /// On unless the user switches it off.
    public var resumeAtReset: Bool

    public init(mode: String = "task", minutes: String = "", tokens: String = "", contextTokens: Int = 200_000,
                processes: Int = ChatRosterRun.processRange.upperBound, structure: String = "team", resumeAtReset: Bool = true) {
        self.mode = mode; self.minutes = minutes; self.tokens = tokens; self.contextTokens = contextTokens; self.processes = processes
        self.structure = structure; self.resumeAtReset = resumeAtReset
    }

    public var panel: Bool { structure == "panel" }

    /// A saved custom ceiling stays intact until the user moves the slider.
    public var contextStopIndex: Int {
        let stops = Self.contextPresets
        return stops.indices.min { abs(stops[$0] - contextTokens) < abs(stops[$1] - contextTokens) } ?? 0
    }

    public var minuteLimit: Int? { Int(minutes.trimmingCharacters(in: .whitespaces)) }
    public var tokenLimit: Int? { Int(tokens.trimmingCharacters(in: .whitespaces)) }
    /// Each limit is blank or a whole number the runtime accepts.
    public var limitsValid: Bool { Self.valid(minutes, 1...10_080) && Self.valid(tokens, 1...2_000_000_000) }
    private static func valid(_ text: String, _ range: ClosedRange<Int>) -> Bool {
        let text = text.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || Int(text).map(range.contains) == true
    }
}

/// The chat's roster as it stands, for the picker to start from.
public struct ChatRosterState {
    /// The roster in force: the Team's members while it is on, otherwise one
    /// seat on the chat's own model.
    public var seats: [ChatRosterSeat]
    /// A Team saved with the chat but switched off; the picker offers it back
    /// while it has two or more seats.
    public var stored: [ChatRosterSeat]
    public var teamOn: Bool
    /// The chat or Team is working: solo changes apply immediately or after
    /// the current action; Team edits land at each member's next safe point.
    public var working: Bool
    public var run: ChatRosterRun
    /// The chat is a Team on the Tasks board (or is about to be made one).
    /// One seat is then still a Team, a single agent, so its task board
    /// stays; every other chat keeps the rule that one seat is a solo chat.
    public var board: Bool
    /// The Host runs Panels, so the picker offers Team or Panel and seat ranks.
    /// A companion says so only for a Host new enough to take them.
    public var panelAvailable: Bool
    /// The client reads and sends `resumeAtReset`, so the picker offers it.
    /// Where it is false the Host keeps the choice it has saved.
    public var resumeAvailable: Bool

    public init(seats: [ChatRosterSeat], stored: [ChatRosterSeat] = [], teamOn: Bool = false, working: Bool = false, run: ChatRosterRun = ChatRosterRun(),
                board: Bool = false, panelAvailable: Bool = false, resumeAvailable: Bool = false) {
        self.seats = seats; self.stored = stored; self.teamOn = teamOn; self.working = working; self.run = run; self.board = board
        self.panelAvailable = panelAvailable; self.resumeAvailable = resumeAvailable
    }
}

/// What the picker's one button asks for.
public enum ChatRosterCommit: Equatable {
    /// One seat and no Team: the chat's own model, effort and speed.
    case model(choice: String, effort: String, speed: String)
    /// The Team's roster and run settings. Off keeps the roster; the first
    /// seat's model becomes the chat's own either way.
    case team(enabled: Bool, seats: [ChatRosterSeat], run: ChatRosterRun)
}

/// The rules a roster keeps, as the Host checks them (validate_members in
/// chat_team.py), worded for the picker's footer, and the edits the picker makes.
public enum ChatRoster {
    /// The runtime's MAX_MEMBERS, the chat's own model included.
    public static let maxSeats = 12

    /// A new seat's name: its model's label, numbered past the names already
    /// taken ("Opus 5.5", then "Opus 5.5 2").
    public static func name(for label: String, taken: [String]) -> String {
        let used = Set(taken.map(key))
        let base = String(label.prefix(60))
        if !used.contains(key(base)) { return base }
        var number = 2
        while used.contains(key(numbered(base, number))) { number += 1 }
        return numbered(base, number)
    }
    private static func numbered(_ base: String, _ number: Int) -> String {
        let suffix = " \(number)"
        return String(base.prefix(60 - suffix.count)) + suffix
    }

    /// Whether a name is still its model's own: the label, or the label numbered.
    public static func isDefault(_ name: String, label: String) -> Bool {
        guard !label.isEmpty, name.hasPrefix(label) else { return false }
        let rest = name.dropFirst(label.count)
        return rest.isEmpty || rest.first == " " && Int(rest.dropFirst()) != nil
    }

    /// A name as a person reads it, the way the Host tells two apart: trimmed,
    /// without case, however its accents are encoded.
    public static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
    }

    /// What stops the roster being committed, or nil. A solo choice only needs
    /// a listed model; a Team (or the last seat of one) needs named seats on
    /// tool-capable models and run limits the runtime accepts.
    public static func problem<Row: ChatPickerRow>(_ seats: [ChatRosterSeat], run: ChatRosterRun, team: Bool, choices: [Row]) -> String? {
        guard team else { return seats.first.flatMap { seat in choices.first { $0.id == seat.choice } } == nil ? "Choose a model." : nil }
        if seats.count > maxSeats { return "A Team has at most \(maxSeats) members." }
        for seat in seats {
            let name = seat.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { return "Name every member." }
            // The Host counts code points, before it trims.
            if seat.name.unicodeScalars.count > 60 { return "Keep each name to 60 characters." }
            guard let choice = choices.first(where: { $0.id == seat.choice }) else { return "Choose a model for \(name)." }
            if !choice.supportsTools { return "\(name)'s model cannot use tools, which every Team member needs." }
            if seat.responsibility.unicodeScalars.count > 2000 { return "Keep \(name)'s responsibility to 2,000 characters." }
        }
        if Set(seats.map { key($0.name) }).count != seats.count { return "Give each member a different name, so an @name tag reaches one member." }
        if run.panel {
            let ranks = seats.map { ChatPanelRank($0.rank) }
            if ranks.filter({ $0 == .boss }).count != 1 { return "A Panel has exactly one Boss." }
            if ranks.filter({ $0 == .captain }).count > ChatPanelRank.maxCaptains {
                return "A Panel has at most \(ChatPanelRank.maxCaptains) Captains."
            }
        }
        if !run.limitsValid { return "Use whole numbers: 1–10,080 minutes or 1–2 billion tokens. Leave run limits blank for no limit." }
        return nil
    }

    /// The commit configures a Team: two or more seats, the last seat of one,
    /// or any roster of a Team on the Tasks board.
    public static func isTeam(_ seats: [ChatRosterSeat], roster: ChatRosterState) -> Bool { seats.count > 1 || roster.teamOn || roster.board }

    /// A working Team cannot drop to one model mid-step, and a working solo
    /// chat cannot start a Team mid-turn. A board Team never drops to one
    /// model: its last seat stays a one-seat Team.
    public static func isBlocked(_ seats: [ChatRosterSeat], roster: ChatRosterState) -> Bool {
        if roster.working && roster.teamOn && seats.count == 1 && !roster.board { return true }
        if roster.working && !roster.teamOn && seats.count > 1 { return true }
        return false
    }

    /// What the one button sends: one seat and no Team is the chat's own
    /// model; anything else configures the Team, on while it has two seats,
    /// and always on for a board Team.
    public static func request(_ seats: [ChatRosterSeat], selected: String, run: ChatRosterRun, roster: ChatRosterState) -> ChatRosterCommit {
        if !isTeam(seats, roster: roster), let seat = seats.first(where: { $0.id == selected }) {
            return .model(choice: seat.choice, effort: seat.effort, speed: seat.speed)
        }
        return .team(enabled: seats.count > 1 || roster.board, seats: seats, run: run)
    }

    /// The one button's title.
    public static func commitTitle(_ seats: [ChatRosterSeat], roster: ChatRosterState) -> String {
        if roster.board { return roster.teamOn ? "Save Team" : "Start Team" }
        return seats.count == 1 ? "Use model" : roster.teamOn ? "Save Team" : "Start Team"
    }

    /// The footer's line, and whether it warns: what stops the commit, the
    /// Host's refusal of the last one while it still describes the draft
    /// (`refusal`, empty otherwise), the working Team's note, or plain news.
    public static func status(problem: String?, blocked: Bool, refusal: String, roster: ChatRosterState) -> (text: String, warning: Bool) {
        if let problem { return (problem, true) }
        if blocked {
            return (roster.teamOn ? "Stop the Team first to go back to one model." : "Stop this chat first to start a Team.", true)
        }
        if !refusal.isEmpty { return (refusal, true) }
        if roster.working && roster.teamOn { return ("The Team is working: changes land at each member's next safe point.", false) }
        if roster.working { return ("Working: changes apply immediately or after the current action.", false) }
        return ("Enabled in Provider Hub", false)
    }

    /// Compact Team footer summary when no warning, refusal, or working note is active.
    public static func teamSummary(seats: Int, run: ChatRosterRun) -> String {
        let count = seats == 1 ? "1 seat" : "\(seats) seats"
        let mode = run.mode == "task" ? "Task mode" : "One contribution"
        return run.panel ? "Panel · \(count) · \(mode)" : "\(count) · \(mode)"
    }

    /// Ranks as a Panel needs them: one Boss, the first seat when none is
    /// chosen (as the Host does). A Team's ranks are left as they are.
    public static func panelRanks(_ seats: [ChatRosterSeat], structure: String) -> [ChatRosterSeat] {
        guard structure == "panel", !seats.isEmpty, !seats.contains(where: { ChatPanelRank($0.rank) == .boss }) else { return seats }
        var seats = seats
        seats[0].rank = ChatPanelRank.boss.rawValue
        return seats
    }

    /// Gives a seat a rank. A new Boss makes the old one a Member, so a Panel
    /// always has one; a Captain past the limit is refused (nil).
    public static func setRank(_ seats: [ChatRosterSeat], seat id: String, to rank: ChatPanelRank) -> [ChatRosterSeat]? {
        guard let index = seats.firstIndex(where: { $0.id == id }) else { return nil }
        var seats = seats
        let current = ChatPanelRank(seats[index].rank)
        if current == rank { return seats }
        if rank == .captain, seats.filter({ ChatPanelRank($0.rank) == .captain }).count >= ChatPanelRank.maxCaptains { return nil }
        // The Boss steps down only by naming another Boss.
        if current == .boss { return nil }
        if rank == .boss {
            for other in seats.indices where ChatPanelRank(seats[other].rank) == .boss { seats[other].rank = ChatPanelRank.member.rawValue }
        }
        seats[index].rank = rank.rawValue
        return seats
    }

    /// A new seat starts on the selected seat's model where it can use tools,
    /// otherwise on the first model that can, keeping the selected seat's
    /// effort where its model offers it. Nil when no model can use tools.
    public static func newSeat<Row: ChatPickerRow>(after seat: ChatRosterSeat?, taken: [String], choices: [Row]) -> ChatRosterSeat? {
        guard let base = choices.first(where: { $0.id == seat?.choice && $0.supportsTools }) ?? choices.first(where: \.supportsTools) else { return nil }
        return ChatRosterSeat(name: name(for: base.label, taken: taken), choice: base.id, effort: ChatPickerList.effort(seat?.effort ?? "", on: base))
    }

    /// Sets one of a seat's fields. A typed name is kept from then on; a seat
    /// still named after its model takes the new model's name when its model changes.
    public static func edit<Row: ChatPickerRow>(_ seats: inout [ChatRosterSeat], seat id: String, _ field: WritableKeyPath<ChatRosterSeat, String>,
                                                to value: String, choices: [Row]) {
        guard let index = seats.firstIndex(where: { $0.id == id }) else { return }
        seats[index][keyPath: field] = value
        if field == \.name { seats[index].defaultName = false }
        if field == \.choice, seats[index].defaultName, let label = choices.first(where: { $0.id == value })?.label {
            seats[index].name = name(for: label, taken: seats.filter { $0.id != id }.map(\.name))
        }
    }
}

// MARK: - Team presets

/// A saved roster and its run settings.
public struct ChatTeamPreset: Codable, Identifiable {
    public struct Member: Codable {
        public var name: String
        public var choice: String
        public var effort: String
        public var speed: String?
        public var responsibility: String
        /// Absent in presets saved before Panels.
        public var rank: String?
    }
    public struct RunSettings: Codable {
        public var mode: String
        public var minutes: Int?
        public var tokens: Int?
        public var contextTokens: Int
        public var processes: Int
        public var structure: String?
        /// Absent in presets saved before the setting, which means on.
        public var resumeAtReset: Bool?
    }
    public var id: String
    public var name: String
    public var members: [Member]
    public var execution: RunSettings

    /// A roster saved under a name, or nil when it cannot be saved: no name,
    /// no seats or too many, or run limits the runtime would refuse.
    public init?(name: String, seats: [ChatRosterSeat], run: ChatRosterRun) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, (1...ChatRoster.maxSeats).contains(seats.count), run.limitsValid else { return nil }
        id = UUID().uuidString
        self.name = String(clean.prefix(60))
        members = seats.map { Member(name: $0.name, choice: $0.choice, effort: $0.effort, speed: $0.speed.isEmpty ? nil : $0.speed,
                                     responsibility: $0.responsibility, rank: $0.rank) }
        execution = RunSettings(mode: run.mode, minutes: run.minuteLimit, tokens: run.tokenLimit, contextTokens: run.contextTokens,
                                processes: run.processes, structure: run.structure, resumeAtReset: run.resumeAtReset)
    }

    /// The preset as seats to draft. A name that is still its model's own
    /// (`label` names a choice's model) keeps following the model.
    public func seats(label: (String) -> String) -> [ChatRosterSeat] {
        members.map { member in
            ChatRosterSeat(name: member.name, choice: member.choice, effort: member.effort, speed: member.speed ?? "",
                           responsibility: member.responsibility, defaultName: ChatRoster.isDefault(member.name, label: label(member.choice)),
                           rank: ChatPanelRank(member.rank ?? "").rawValue)
        }
    }

    public var run: ChatRosterRun {
        ChatRosterRun(mode: execution.mode, minutes: execution.minutes.map(String.init) ?? "", tokens: execution.tokens.map(String.init) ?? "",
                      contextTokens: execution.contextTokens, processes: execution.processes, structure: execution.structure ?? "team",
                      resumeAtReset: execution.resumeAtReset ?? true)
    }
}

/// Presets live on each device, under the key the Mac's Team editor used, so
/// those saved before the roster picker are still listed.
public enum ChatTeamPresets {
    static let key = "providerHub.teamPresets.v1"

    public static func load(from defaults: UserDefaults = .standard) -> [ChatTeamPreset] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([ChatTeamPreset].self, from: $0) } ?? []
    }

    public static func store(_ presets: [ChatTeamPreset], in defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(presets) else { return }
        defaults.set(data, forKey: key)
    }
}
