import SwiftUI

// The composer's roster: every seat of a chat picked in one place. One seat is
// a solo chat on that model; two or more are a Team. The picker is the model
// picker's browser under a strip of seats, so solo model selection and Team
// membership read the same, and the composer's chip that opens it draws a
// Team as one row of marks. Both shells adapt it: ChatRoster.swift on the Mac
// and CompanionRoster.swift on iOS; nothing here knows either one's model.
// The roster's types and rules live in ProviderHubRemoteCore's
// ChatPickerRules.swift, which Provider Hub Remote draws from too.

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
    /// The one button's title where the caller knows better than the roster,
    /// such as "Create Team" in the Tasks board's New Team sheet.
    var commitTitle: String?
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
         critical: Color, commitTitle: String? = nil, refresh: @escaping () -> Void, commit: @escaping (ChatRosterCommit) -> Void,
         @ViewBuilder mark: @escaping (Choice, Bool, CGFloat) -> Mark) {
        self.choices = choices; self.roster = roster; self.disabled = disabled; self.pending = pending; self.notice = notice
        self.critical = critical; self.commitTitle = commitTitle; self.refresh = refresh; self.commit = commit; self.mark = mark
        _seats = State(initialValue: roster.seats)
        _selected = State(initialValue: roster.seats.first?.id ?? "")
        _run = State(initialValue: roster.run)
    }

    private var seat: ChatRosterSeat? { seats.first { $0.id == selected } }
    private var team: Bool { ChatRoster.isTeam(seats, roster: roster) }
    private var problem: String? { ChatRoster.problem(seats, run: run, team: team, choices: choices) }
    private var blocked: Bool { ChatRoster.isBlocked(seats, roster: roster) }
    private var request: ChatRosterCommit { ChatRoster.request(seats, selected: selected, run: run, roster: roster) }
    private var status: (text: String, warning: Bool) {
        ChatRoster.status(problem: problem, blocked: blocked, refusal: committed == request ? notice : "", roster: roster)
    }

    var body: some View {
        VStack(spacing: 0) {
            if settings { ChatRosterRunSettings(run: $run) { settings = false } } else {
                strip
                // A board Team's one seat is still a member, with a name.
                if seats.count > 1 || roster.board { seatFields }
                Divider()
                ChatSharedModelBrowser(choices: team ? choices.filter(\.supportsTools) : choices, choiceID: field(\.choice),
                                       effort: field(\.effort), speed: field(\.speed), disabled: disabled, refresh: refresh, mark: mark)
            }
            Divider()
            let status = status
            ChatSharedPickerFooter(status: status.text, warning: status.warning ? critical : nil,
                                   title: commitTitle ?? ChatRoster.commitTitle(seats, roster: roster),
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
            if seats.count > 1 || roster.board { options }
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
        Binding(get: { seat?[keyPath: key] ?? "" }, set: { ChatRoster.edit(&seats, seat: selected, key, to: $0, choices: choices) })
    }

    /// A new seat starts on the selected seat's model where it can use tools.
    private func addSeat() {
        guard let added = ChatRoster.newSeat(after: seat, taken: seats.map(\.name), choices: choices) else { return }
        seats.append(added); selected = added.id
    }

    private func removeSeat() {
        guard seats.count > 1, let index = seats.firstIndex(where: { $0.id == selected }) else { return }
        seats.remove(at: index)
        selected = seats[min(index, seats.count - 1)].id
    }

    private func apply(_ preset: ChatTeamPreset) {
        seats = preset.seats { choice in choices.first { $0.id == choice }?.label ?? "" }
        selected = seats.first?.id ?? ""
        run = preset.run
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

/// A Team's provider marks in roster order, with optional overlapping plates.
/// A working seat gets an accent rim on its plate or a dot below its mark.
/// A nil limit fits as many marks as the composer can show, then "+N".
struct ChatSharedRosterStack<Mark: View>: View {
    var count: Int
    var size: CGFloat
    var limit: Int? = 5
    var fill: Color? = nil
    var rim: Color = .clear
    var secondary: Color
    /// The accent of the seat at this position while it works, otherwise nil.
    var working: (Int) -> Color?
    @ViewBuilder var mark: (Int) -> Mark

    var body: some View {
        if let limit {
            row(visibleCount: min(count, limit))
        } else {
            ViewThatFits(in: .horizontal) {
                ForEach((0...count).reversed(), id: \.self) { visibleCount in
                    row(visibleCount: visibleCount).fixedSize()
                }
            }
        }
    }

    private func row(visibleCount: Int) -> some View {
        let spacing = size * (fill == nil ? 0.1 : -0.3) - (limit == nil ? 1 : 0)
        return HStack(spacing: size * 0.2) {
            if visibleCount > 0 {
                HStack(spacing: spacing) {
                    ForEach(0..<visibleCount, id: \.self) { index in
                        let icon = mark(index).frame(width: size, height: size)
                        let accent = working(index)
                        if let fill {
                            icon.background(Circle().fill(fill))
                                .overlay(Circle().strokeBorder(accent ?? rim, lineWidth: accent == nil ? 1 : 1.5))
                                .zIndex(Double(count - index))
                        } else {
                            VStack(spacing: 1) {
                                icon
                                Circle().fill(accent ?? .clear).frame(width: size * 0.2, height: size * 0.2)
                            }
                        }
                    }
                }
            }
            if count > visibleCount {
                Text("+\(count - visibleCount)").font(.system(size: size * 0.55, weight: .medium)).monospacedDigit().foregroundStyle(secondary).fixedSize()
            }
        }
    }
}

/// A provider mark with its run state below it. A hollow completion dot stays
/// distinct from a working dot even when the provider's accent is green.
struct ChatRosterStatusIcon<Mark: View>: View {
    var status: ChatRosterMark
    var accent: Color
    var size: CGFloat
    @ViewBuilder var mark: () -> Mark

    var body: some View {
        VStack(spacing: 1) {
            mark().frame(width: size, height: size)
            ZStack {
                switch status {
                case .working: Circle().fill(accent)
                case .waiting: Circle().fill(.orange)
                case .done: Circle().strokeBorder(.secondary, lineWidth: 1)
                case .idle: Color.clear
                }
            }.frame(width: 4, height: 4)
        }
    }
}

/// Preserve roster order, including repeated providers. The overflow counts
/// everyone outside the visible prefix and the whole row opens one picker.
struct ChatComposerRosterMarks<Mark: View>: View {
    var count: Int
    var limit: Int
    var size: CGFloat
    @ViewBuilder var mark: (Int) -> Mark

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach((1...max(1, min(count, limit))).reversed(), id: \.self) { visible in
                HStack(spacing: 4) {
                    HStack(spacing: -size * 0.15) {
                        ForEach(0..<min(visible, count), id: \.self) { index in
                            mark(index).zIndex(Double(count - index))
                        }
                    }
                    if count > visible {
                        Text("+\(count - visible)").font(.system(size: size * 0.63, weight: .medium))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }.fixedSize()
            }
        }
    }
}

/// This device's Team presets (ChatTeamPresets), published for the picker's menu.
@MainActor
final class ChatTeamPresetStore: ObservableObject {
    @Published private(set) var presets = ChatTeamPresets.load()

    func save(name: String, seats: [ChatRosterSeat], run: ChatRosterRun) {
        guard let preset = ChatTeamPreset(name: name, seats: seats, run: run) else { return }
        presets.append(preset)
        ChatTeamPresets.store(presets)
    }

    func remove(_ preset: ChatTeamPreset) {
        presets.removeAll { $0.id == preset.id }
        ChatTeamPresets.store(presets)
    }
}
