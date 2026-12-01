import SwiftUI

// The composer's roster: every seat of a chat picked in one place. One seat is
// a solo chat on that model; two or more are a Team. The picker is the model
// picker's browser under a strip of seats, so solo model selection and Team
// membership read the same, and the composer's chip that opens it draws a
// Team as one row of marks. Both shells adapt it: ChatRoster.swift on the Mac
// and CompanionRoster.swift on iOS; nothing here knows either one's model.

/// A seat as the picker drafts it.
struct ChatRosterSeat: Identifiable, Equatable {
    var id = UUID().uuidString
    /// The Host's member ID for a seat already on the Team: the member keeps
    /// its slot, transcript rows and `@Name` tags through any change.
    var member: String?
    var name: String
    var choice: String
    var effort = ""
    var speed = ""
    var responsibility = ""
    /// The name is still its model's own label, so a model change renames it.
    var defaultName = true
}

/// A Team's run settings as the picker edits them. The limits are typed text:
/// blank is no limit.
struct ChatRosterRun: Equatable {
    static let contextPresets = [16_000, 32_000, 64_000, 120_000, 128_000, 200_000, 325_000, 500_000, 650_000, 1_000_000, 2_000_000]
    /// The runtime's MAX_PROCESSES (chat_execution.py).
    static let processRange = 1...16
    var mode = "task"
    var minutes = ""
    var tokens = ""
    var contextTokens = 200_000
    var processes = 8

    var minuteLimit: Int? { Int(minutes.trimmingCharacters(in: .whitespaces)) }
    var tokenLimit: Int? { Int(tokens.trimmingCharacters(in: .whitespaces)) }
    /// Each limit is blank or a whole number the runtime accepts.
    var limitsValid: Bool { Self.valid(minutes, 1...10_080) && Self.valid(tokens, 1...2_000_000_000) }
    private static func valid(_ text: String, _ range: ClosedRange<Int>) -> Bool {
        let text = text.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || Int(text).map(range.contains) == true
    }
}

/// The chat's roster as it stands, for the picker to start from.
struct ChatRosterState {
    /// The roster in force: the Team's members while it is on, otherwise one
    /// seat on the chat's own model.
    var seats: [ChatRosterSeat]
    /// A Team saved with the chat but switched off; the picker offers it back
    /// while it has two or more seats.
    var stored: [ChatRosterSeat] = []
    var teamOn = false
    /// The Team is working: edits land at each member's next safe point.
    var working = false
    var run = ChatRosterRun()
}

/// What the picker's one button asks for.
enum ChatRosterCommit: Equatable {
    /// One seat and no Team: the chat's own model, effort and speed.
    case model(choice: String, effort: String, speed: String)
    /// The Team's roster and run settings. Off keeps the roster; the first
    /// seat's model becomes the chat's own either way.
    case team(enabled: Bool, seats: [ChatRosterSeat], run: ChatRosterRun)
}

/// The rules a roster keeps, as the Host checks them (validate_members in
/// chat_team.py), worded for the picker's footer.
enum ChatRoster {
    /// The runtime's MAX_MEMBERS, the chat's own model included.
    static let maxSeats = 12

    /// A new seat's name: its model's label, numbered past the names already
    /// taken ("Opus 5.5", then "Opus 5.5 2").
    static func name(for label: String, taken: [String]) -> String {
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
    static func isDefault(_ name: String, label: String) -> Bool {
        guard !label.isEmpty, name.hasPrefix(label) else { return false }
        let rest = name.dropFirst(label.count)
        return rest.isEmpty || rest.first == " " && Int(rest.dropFirst()) != nil
    }

    /// A name as a person reads it, the way the Host tells two apart: trimmed,
    /// without case, however its accents are encoded.
    static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
    }

    /// What stops the roster being committed, or nil. A solo choice only needs
    /// a listed model; a Team (or the last seat of one) needs named seats on
    /// tool-capable models and run limits the runtime accepts.
    static func problem<Choice: ChatPickerChoice>(_ seats: [ChatRosterSeat], run: ChatRosterRun, team: Bool, choices: [Choice]) -> String? {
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
}

/// The roster picker: a strip of seats, the selected seat's name and
/// responsibility while there are two or more, then the model picker's browser
/// for that seat and one button for the whole roster. A `⋯` menu holds run
/// settings (a second page), Team presets and turning the Team off.
struct ChatSharedRosterPicker<Choice: ChatPickerChoice, Mark: View>: View {
    var choices: [Choice]
    var roster: ChatRosterState
    /// Nothing can be committed now: not connected, or the chat is changing.
    var disabled: Bool
    /// A Team commit is on its way; `notice` is the Host's refusal of the last one.
    var pending: Bool
    var notice: String
    /// The shell's failure colour, for what stops a commit.
    var critical: Color
    var refresh: () -> Void
    var commit: (ChatRosterCommit) -> Void
    var mark: (Choice, Bool, CGFloat) -> Mark
    @State private var seats: [ChatRosterSeat]
    @State private var selected: String
    @State private var run: ChatRosterRun
    @State private var settings = false
    @State private var naming = false
    @State private var presetName = ""
    /// The last commit, so the Host's answer shows only while it still
    /// describes what is drafted.
    @State private var committed: ChatRosterCommit?
    @StateObject private var presets = ChatTeamPresetStore()

    init(choices: [Choice], roster: ChatRosterState, disabled: Bool = false, pending: Bool = false, notice: String = "",
         critical: Color, refresh: @escaping () -> Void, commit: @escaping (ChatRosterCommit) -> Void,
         @ViewBuilder mark: @escaping (Choice, Bool, CGFloat) -> Mark) {
        self.choices = choices; self.roster = roster; self.disabled = disabled; self.pending = pending; self.notice = notice
        self.critical = critical; self.refresh = refresh; self.commit = commit; self.mark = mark
        _seats = State(initialValue: roster.seats)
        _selected = State(initialValue: roster.seats.first?.id ?? "")
        _run = State(initialValue: roster.run)
    }

    private var seat: ChatRosterSeat? { seats.first { $0.id == selected } }
    /// The commit configures a Team: two or more seats, or the last seat of one.
    private var team: Bool { seats.count > 1 || roster.teamOn }
    private var problem: String? { ChatRoster.problem(seats, run: run, team: team, choices: choices) }
    /// A working Team cannot drop to one model mid-step.
    private var blocked: Bool { roster.working && roster.teamOn && seats.count == 1 }
    private var request: ChatRosterCommit {
        if !team, let seat { return .model(choice: seat.choice, effort: seat.effort, speed: seat.speed) }
        return .team(enabled: seats.count > 1, seats: seats, run: run)
    }
    private var status: (text: String, warning: Bool) {
        if let problem { return (problem, true) }
        if blocked { return ("Stop the Team first to go back to one model.", true) }
        if !notice.isEmpty, committed == request { return (notice, true) }
        if roster.working && roster.teamOn { return ("The Team is working: changes land at each member's next safe point.", false) }
        return ("Enabled in Provider Hub", false)
    }

    var body: some View {
        VStack(spacing: 0) {
            if settings { ChatRosterRunSettings(run: $run) { settings = false } } else {
                strip
                if seats.count > 1 { seatFields }
                Divider()
                ChatSharedModelBrowser(choices: team ? choices.filter(\.supportsTools) : choices, choiceID: field(\.choice),
                                       effort: field(\.effort), speed: field(\.speed), disabled: disabled, refresh: refresh, mark: mark)
            }
            Divider()
            let status = status
            ChatSharedPickerFooter(status: status.text, warning: status.warning ? critical : nil,
                                   title: seats.count == 1 ? "Use model" : roster.teamOn ? "Save Team" : "Start Team",
                                   accent: choices.first { $0.id == seat?.choice }?.accent ?? .accentColor,
                                   enabled: !disabled && problem == nil && !blocked, pending: pending) { send(request) }
        }.padding(8)
        .alert("Save Team Preset", isPresented: $naming) {
            TextField("Preset name", text: $presetName)
            Button("Save") { presets.save(name: presetName, seats: seats, run: run) }
                .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Save this roster and its run settings for quick reuse.")
        }
    }

    // MARK: Seats

    /// One chip per seat, the selected one washed in its accent as the
    /// provider rail marks its selection; `+` adds a seat. A solo chat with a
    /// Team saved but off can bring that Team back from here.
    private var strip: some View {
        HStack(spacing: 2) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(seats) { seatChip($0) }
                        if seats.count < ChatRoster.maxSeats, choices.contains(where: \.supportsTools) {
                            Button(action: addSeat) {
                                Image(systemName: "plus").font(.system(size: 12, weight: .medium)).frame(width: 30, height: 30).contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(.secondary)
                                .help("Add a member").accessibilityLabel("Add a member")
                        }
                        if seats.count == 1, roster.stored.count > 1 {
                            Button { seats = roster.stored; selected = seats[0].id } label: {
                                Text("Restore Team · \(roster.stored.count)").font(.system(size: 12, weight: .medium))
                                    .padding(.horizontal, 9).frame(height: 30).contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(.secondary)
                                .help("Bring back the Team saved with this chat")
                        }
                    }.padding(.horizontal, 6)
                }
                // A seat added past the strip's edge comes into view.
                .onChange(of: selected) { _, id in withAnimation { proxy.scrollTo(id) } }
            }
            if seats.count > 1 { options }
        }.padding(.vertical, 6).padding(.trailing, 6)
    }

    private func seatChip(_ seat: ChatRosterSeat) -> some View {
        let row = choices.first { $0.id == seat.choice }
        let current = seat.id == selected
        let title = seats.count > 1 ? seat.name : row?.label ?? seat.name
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return Button { selected = seat.id } label: {
            HStack(spacing: 6) {
                if let row { mark(row, false, 14) } else { Image(systemName: "questionmark.circle").font(.system(size: 12)).foregroundStyle(.secondary) }
                Text(title.isEmpty ? "Unnamed" : title).font(.system(size: 12, weight: current ? .semibold : .regular))
                    .foregroundStyle(current ? Color.primary : .secondary).lineLimit(1)
            }
            .padding(.horizontal, 9).frame(height: 30)
            .background(shape.fill(current ? (row?.accent ?? .secondary).opacity(0.16) : .clear))
            .overlay(shape.strokeBorder(Color.secondary.opacity(current ? 0 : 0.22), lineWidth: 0.5))
            .contentShape(shape)
        }.buttonStyle(.plain)
            .accessibilityLabel(seats.count > 1 ? seat.name + ", " + (row?.label ?? "no model") : row?.label ?? "No model")
            .accessibilityAddTraits(current ? .isSelected : [])
    }

    /// The selected seat's own fields, with the control that takes it off.
    private var seatFields: some View {
        let name = TextField("Name", text: field(\.name)).textFieldStyle(.roundedBorder).accessibilityLabel("Member name")
        let responsibility = TextField("Responsibility (optional)", text: field(\.responsibility), axis: .vertical)
            .lineLimit(1...3).textFieldStyle(.roundedBorder).accessibilityLabel("Responsibility")
        let remove = Button(role: .destructive, action: removeSeat) {
            Image(systemName: "minus.circle").font(.system(size: 13)).frame(width: 28, height: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.secondary).help("Remove from the Team").accessibilityLabel("Remove " + (seat?.name ?? "member"))
        return Group {
            #if os(macOS)
            HStack(alignment: .top, spacing: 8) { name.frame(width: 150); responsibility; remove }
            #else
            VStack(spacing: 8) { HStack(spacing: 8) { name; remove }; responsibility }
            #endif
        }.font(.system(size: 12)).padding(.horizontal, 14).padding(.bottom, 10)
    }

    /// Run settings, presets and turning the Team off: quiet until there is a Team to act on.
    private var options: some View {
        Menu {
            Button("Run settings…") { settings = true }
            Menu("Team presets") {
                Button("Save as preset…") { presetName = ""; naming = true }.disabled(problem != nil)
                if !presets.presets.isEmpty {
                    Divider()
                    ForEach(presets.presets) { preset in Button(preset.name) { apply(preset) } }
                    Divider()
                    Menu("Delete preset") {
                        ForEach(presets.presets) { preset in Button(preset.name, role: .destructive) { presets.remove(preset) } }
                    }
                }
            }.disabled(roster.working)
            if roster.teamOn {
                Divider()
                // Off keeps the roster, so it can be restored as it is.
                Button("Turn Team off") { send(.team(enabled: false, seats: seats, run: run)) }
                    .disabled(roster.working || disabled || problem != nil)
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium)).frame(width: 30, height: 30).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(.secondary).help("Run settings, presets, Team off").accessibilityLabel("Team options")
    }

    /// The selected seat's field. A seat still named after its model takes the
    /// new model's name when its model changes; typing a name keeps it.
    private func field(_ key: WritableKeyPath<ChatRosterSeat, String>) -> Binding<String> {
        Binding(get: { seat?[keyPath: key] ?? "" }, set: { value in
            guard let index = seats.firstIndex(where: { $0.id == selected }) else { return }
            seats[index][keyPath: key] = value
            if key == \.name { seats[index].defaultName = false }
            if key == \.choice, seats[index].defaultName, let label = choices.first(where: { $0.id == value })?.label {
                seats[index].name = ChatRoster.name(for: label, taken: seats.filter { $0.id != selected }.map(\.name))
            }
        })
    }

    /// A new seat starts on the selected seat's model where it can use tools.
    private func addSeat() {
        guard let base = choices.first(where: { $0.id == seat?.choice && $0.supportsTools }) ?? choices.first(where: \.supportsTools) else { return }
        let effort = seat?.effort ?? ""
        let added = ChatRosterSeat(name: ChatRoster.name(for: base.label, taken: seats.map(\.name)), choice: base.id,
                                   effort: base.efforts.contains(effort) ? effort : "")
        seats.append(added); selected = added.id
    }

    private func removeSeat() {
        guard seats.count > 1, let index = seats.firstIndex(where: { $0.id == selected }) else { return }
        seats.remove(at: index)
        selected = seats[min(index, seats.count - 1)].id
    }

    private func apply(_ preset: ChatTeamPreset) {
        seats = preset.members.map { member in
            ChatRosterSeat(name: member.name, choice: member.choice, effort: member.effort, speed: member.speed ?? "",
                           responsibility: member.responsibility,
                           defaultName: ChatRoster.isDefault(member.name, label: choices.first { $0.id == member.choice }?.label ?? ""))
        }
        selected = seats.first?.id ?? ""
        let saved = preset.execution
        run = ChatRosterRun(mode: saved.mode, minutes: saved.minutes.map(String.init) ?? "", tokens: saved.tokens.map(String.init) ?? "",
                            contextTokens: saved.contextTokens, processes: saved.processes)
    }

    private func send(_ request: ChatRosterCommit) {
        committed = request
        commit(request)
    }
}

/// A Team's run settings, the roster picker's second page, with the control
/// that goes back to the roster.
struct ChatRosterRunSettings: View {
    @Binding var run: ChatRosterRun
    var back: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Button(action: back) { Label("Roster", systemImage: "chevron.left") }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
                Text("Run settings").font(.system(size: 14, weight: .semibold))
                Picker("Work mode", selection: $run.mode) {
                    Text("Task").tag("task")
                    Text("One contribution").tag("contribution")
                }.pickerStyle(.segmented).labelsHidden()
                Text(run.mode == "task" ? "Keep working through checkpoints until finished or stopped." :
                     "One contribution per member; members can request another.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                setting("Time limit (minutes)") { limit($run.minutes, label: "Time limit in minutes") }
                setting("Reported token limit") { limit($run.tokens, label: "Reported token limit") }
                setting("Context per member") {
                    Picker("Context per member", selection: $run.contextTokens) {
                        ForEach(Array(Set(ChatRosterRun.contextPresets + [run.contextTokens])).sorted(), id: \.self) { value in
                            Text(value.formatted() + " tokens").tag(value)
                        }
                    }.labelsHidden().fixedSize()
                }.help("Uses the smaller of this ceiling and the model’s window; space is reserved for output and notes.")
                Stepper("Background processes: \(run.processes)", value: $run.processes, in: ChatRosterRun.processRange)
                    .help("Shared across this Team. Extra launches reserve capacity for active peers; 128 processes maximum across all chats.")
                Text("A new message or Resume starts a fresh run allowance; updates to active work keep it. Limits are checked between requests and actions, so work already running can go over. A token limit pauses if usage is unavailable. Spending limits are unavailable because providers do not report reliable charges.")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.font(.system(size: 12)).padding(.horizontal, 16).padding(.vertical, 12)
        }
    }

    private func setting<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title).frame(width: 150, alignment: .leading)
            content()
        }
    }

    private func limit(_ text: Binding<String>, label: String) -> some View {
        TextField("No limit", text: text).textFieldStyle(.roundedBorder).accessibilityLabel(label)
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
    }
}

/// A Team on the composer's chip: one round plate per seat in roster order,
/// overlapping, the first on top. Each plate holds the seat's provider mark on
/// the composer's fill inside a hairline ring, so overlaps stay legible; the
/// ring takes the seat's accent while it works. Five plates at most (fewer
/// where a narrow composer asks), then "+N".
struct ChatSharedRosterStack<Mark: View>: View {
    var count: Int
    var size: CGFloat
    var limit = 5
    var fill: Color
    var rim: Color
    var secondary: Color
    /// The accent of the seat at this position while it works, otherwise nil.
    var working: (Int) -> Color?
    @ViewBuilder var mark: (Int) -> Mark
    var body: some View {
        HStack(spacing: size * 0.2) {
            HStack(spacing: -size * 0.3) {
                ForEach(0..<min(count, limit), id: \.self) { index in
                    let ring = working(index)
                    mark(index).frame(width: size, height: size)
                        .background(Circle().fill(fill))
                        .overlay(Circle().strokeBorder(ring ?? rim, lineWidth: ring == nil ? 1 : 1.5))
                        .zIndex(Double(count - index))
                }
            }
            if count > limit {
                Text("+\(count - limit)").font(.system(size: size * 0.55, weight: .medium)).monospacedDigit().foregroundStyle(secondary).fixedSize()
            }
        }
    }
}

/// A saved roster and its run settings.
struct ChatTeamPreset: Codable, Identifiable {
    struct Member: Codable {
        var name: String
        var choice: String
        var effort: String
        var speed: String?
        var responsibility: String
    }
    struct RunSettings: Codable {
        var mode: String
        var minutes: Int?
        var tokens: Int?
        var contextTokens: Int
        var processes: Int
    }
    var id: String
    var name: String
    var members: [Member]
    var execution: RunSettings
}

/// Presets live on this device, under the key the Mac's Team editor used, so
/// those saved before the roster picker are still listed.
@MainActor
final class ChatTeamPresetStore: ObservableObject {
    @Published private(set) var presets: [ChatTeamPreset]
    private let defaults = UserDefaults.standard
    private let key = "providerHub.teamPresets.v1"

    init() {
        presets = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([ChatTeamPreset].self, from: $0) } ?? []
    }

    func save(name: String, seats: [ChatRosterSeat], run: ChatRosterRun) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, (1...ChatRoster.maxSeats).contains(seats.count), run.limitsValid else { return }
        presets.append(ChatTeamPreset(id: UUID().uuidString, name: String(clean.prefix(60)),
            members: seats.map { .init(name: $0.name, choice: $0.choice, effort: $0.effort, speed: $0.speed.isEmpty ? nil : $0.speed,
                                       responsibility: $0.responsibility) },
            execution: .init(mode: run.mode, minutes: run.minuteLimit, tokens: run.tokenLimit, contextTokens: run.contextTokens, processes: run.processes)))
        persist()
    }

    func remove(_ preset: ChatTeamPreset) {
        presets.removeAll { $0.id == preset.id }
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(presets) else { return }
        defaults.set(data, forKey: key)
    }
}
