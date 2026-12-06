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
}

public extension ChatPickerRow {
    var speedOptions: [ChatPickerSpeed] { [] }
}

/// A reasoning effort as every shell names it: "Extra high" for xhigh,
/// "Default" for the provider's own choice.
public enum ChatSharedEffort {
    public static func title(_ effort: String) -> String {
        if effort.isEmpty { return "Default" }
        return effort.lowercased() == "xhigh" ? "Extra high" : effort.prefix(1).uppercased() + effort.dropFirst()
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

    public init(id: String = UUID().uuidString, member: String? = nil, name: String, choice: String, effort: String = "",
                speed: String = "", responsibility: String = "", defaultName: Bool = true) {
        self.id = id; self.member = member; self.name = name; self.choice = choice; self.effort = effort
        self.speed = speed; self.responsibility = responsibility; self.defaultName = defaultName
    }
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

    public init(mode: String = "task", minutes: String = "", tokens: String = "", contextTokens: Int = 200_000, processes: Int = 8) {
        self.mode = mode; self.minutes = minutes; self.tokens = tokens; self.contextTokens = contextTokens; self.processes = processes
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

    public init(seats: [ChatRosterSeat], stored: [ChatRosterSeat] = [], teamOn: Bool = false, working: Bool = false, run: ChatRosterRun = ChatRosterRun(),
                board: Bool = false) {
        self.seats = seats; self.stored = stored; self.teamOn = teamOn; self.working = working; self.run = run; self.board = board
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
    }
    public struct RunSettings: Codable {
        public var mode: String
        public var minutes: Int?
        public var tokens: Int?
        public var contextTokens: Int
        public var processes: Int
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
                                     responsibility: $0.responsibility) }
        execution = RunSettings(mode: run.mode, minutes: run.minuteLimit, tokens: run.tokenLimit, contextTokens: run.contextTokens, processes: run.processes)
    }

    /// The preset as seats to draft. A name that is still its model's own
    /// (`label` names a choice's model) keeps following the model.
    public func seats(label: (String) -> String) -> [ChatRosterSeat] {
        members.map { member in
            ChatRosterSeat(name: member.name, choice: member.choice, effort: member.effort, speed: member.speed ?? "",
                           responsibility: member.responsibility, defaultName: ChatRoster.isDefault(member.name, label: label(member.choice)))
        }
    }

    public var run: ChatRosterRun {
        ChatRosterRun(mode: execution.mode, minutes: execution.minutes.map(String.init) ?? "", tokens: execution.tokens.map(String.init) ?? "",
                      contextTokens: execution.contextTokens, processes: execution.processes)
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
