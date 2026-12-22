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
/// remove control while in Team mode, then the single-column model browser for
/// that seat. Solo chats apply selections immediately and offer borderless
/// `+ Team` in the footer; Team mode commits the whole roster with one button.
/// Team context sits under effort. The ellipsis opens time and token limits.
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
    /// When supplied, solo model/account/effort/speed edits apply immediately
    /// without closing the picker or requiring a separate commit click.
    var applySolo: ((String, String, String) -> Void)?
    var commit: (ChatRosterCommit) -> Void
    var mark: (Choice, Bool, CGFloat) -> Mark
    /// The one button's title where the caller knows better than the roster,
    /// such as "Create Team" in the Tasks board's New Team sheet.
    var commitTitle: String?
    @State private var seats: [ChatRosterSeat]
    @State private var selected: String
    @State private var run: ChatRosterRun
    @State private var showingLimits = false
    @State private var confirmingOff = false
    @State private var naming = false
    @State private var presetName = ""
    /// The last commit, so the Host's answer shows only while it still
    /// describes what is drafted.
    @State private var committed: ChatRosterCommit?
    @StateObject private var presets = ChatTeamPresetStore()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(choices: [Choice], roster: ChatRosterState, disabled: Bool = false, pending: Bool = false, notice: String = "",
         critical: Color, commitTitle: String? = nil, refresh: @escaping () -> Void,
         applySolo: ((String, String, String) -> Void)? = nil,
         commit: @escaping (ChatRosterCommit) -> Void,
         @ViewBuilder mark: @escaping (Choice, Bool, CGFloat) -> Mark) {
        self.choices = choices; self.roster = roster; self.disabled = disabled; self.pending = pending; self.notice = notice
        self.critical = critical; self.commitTitle = commitTitle; self.refresh = refresh
        self.applySolo = applySolo; self.commit = commit; self.mark = mark
        _seats = State(initialValue: roster.seats)
        _selected = State(initialValue: roster.seats.first?.id ?? "")
        _run = State(initialValue: roster.run)
    }

    private var seat: ChatRosterSeat? { seats.first { $0.id == selected } }
    private var team: Bool { ChatRoster.isTeam(seats, roster: roster) }
    private var instantSolo: Bool { applySolo != nil && !team && commitTitle == nil }
    private var showsTeamHeader: Bool { team }
    private var problem: String? { ChatRoster.problem(seats, run: run, team: team, choices: choices) }
    private var blocked: Bool { ChatRoster.isBlocked(seats, roster: roster) }
    private var request: ChatRosterCommit { ChatRoster.request(seats, selected: selected, run: run, roster: roster) }
    private var status: (text: String, warning: Bool) {
        ChatRoster.status(problem: problem, blocked: blocked, refusal: committed == request ? notice : "", roster: roster)
    }

    var body: some View {
        let activeAccent = choices.first { $0.id == seat?.choice }?.accent ?? .clear
        VStack(spacing: 0) {
            if showingLimits { ChatRosterLimits(run: $run, resume: roster.resumeAvailable) { showingLimits = false } } else {
                if showsTeamHeader {
                    VStack(spacing: 0) {
                        strip
                        if roster.panelAvailable { structureRow }
                        nameRow
                    }
                    .background(scheme == .dark ? Color.white.opacity(0.025) : Color.black.opacity(0.02))
                    ChatPickerDivider()
                }
                ChatSharedModelBrowser(choices: choices, choiceID: field(\.choice),
                                       effort: field(\.effort), speed: field(\.speed), disabled: disabled,
                                       toolReadyOnly: team, refresh: refresh, onSelectionChange: handleBrowserChange, mark: mark)
                if team {
                    ChatPickerDivider()
                    contextSlider(accent: activeAccent == .clear ? .accentColor : activeAccent)
                }
            }
            ChatPickerDivider()
            footer
        }
        .background(ChatPickerAmbientGlow(accent: activeAccent))
        .alert("Save Team Preset", isPresented: $naming) {
            TextField("Preset name", text: $presetName)
            Button("Save") { presets.save(name: presetName, seats: seats, run: run) }
                .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Save this roster and its run settings for quick reuse.")
        }
    }

    // MARK: Footer

    @ViewBuilder private var footer: some View {
        let status = status
        if instantSolo {
            HStack(spacing: 8) {
                let line = (status.warning || roster.working) ? status.text : "Instant apply · " + status.text
                Text(line)
                    .font(.system(size: 11))
                    .foregroundStyle(status.warning ? critical : .secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if roster.stored.count > 1 {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            seats = roster.stored
                            selected = seats[0].id
                        }
                    } label: {
                        Text("Restore · \(roster.stored.count)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel("Restore Team · \(roster.stored.count)")
                    .help("Bring back the Team saved with this chat")
                }
                if seats.count < ChatRoster.maxSeats, choices.contains(where: \.supportsTools) {
                    Button(action: addSeat) {
                        HStack(spacing: 5) {
                            Image(systemName: "person.2.fill")
                                .font(.system(size: 11, weight: .medium))
                            Text("+ Team")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(.primary.opacity(0.88))
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Add a member to start a Team")
                    .accessibilityLabel("Add a member")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        } else {
            let showSummary = !status.warning && !roster.working && team && !seats.isEmpty
            let accent = choices.first { $0.id == seat?.choice }?.accent ?? .accentColor
            ChatSharedPickerFooter(
                status: showSummary ? ChatRoster.teamSummary(seats: seats.count, run: run) : status.text,
                warning: status.warning ? critical : nil,
                statusDot: showSummary ? accent : nil,
                title: commitTitle ?? ChatRoster.commitTitle(seats, roster: roster),
                accent: accent,
                enabled: !disabled && problem == nil && !blocked,
                pending: pending
            ) { send(request) }
        }
    }

    // MARK: Seats

    /// Horizontal scrolling seat row (never truncated with +N), with `+` and `⋯`
    /// pinned to the trailing edge.
    private var strip: some View {
        HStack(spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(seats) { seatChip($0) }
                    }
                    .padding(.leading, 2)
                    .padding(.trailing, seats.count >= 3 ? 14 : 2)
                }
                .mask {
                    if seats.count >= 3 {
                        HStack(spacing: 0) {
                            Color.black
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 18)
                        }
                    } else {
                        Color.black
                    }
                }
                // A seat added past the strip's edge comes into view.
                .onChange(of: selected) { _, id in withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { proxy.scrollTo(id) } }
            }
            .fixedSize(horizontal: false, vertical: true)
            Rectangle()
                .fill(scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.10))
                .frame(width: 0.75, height: 15)
            if seats.count < ChatRoster.maxSeats, choices.contains(where: \.supportsTools) {
                Button(action: addSeat) {
                    Image(systemName: "plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Add a member")
                .accessibilityLabel("Add a member")
            }
            presetMenu
            if roster.teamOn {
                Button { confirmingOff = true } label: { actionIcon("power") }
                    .buttonStyle(.plain).help("Turn Team off").accessibilityLabel("Turn Team off")
                    .disabled(roster.working || disabled || pending || problem != nil)
                    .confirmationDialog("Turn Team off?", isPresented: $confirmingOff, titleVisibility: .visible) {
                        Button("Turn Team off") { send(.team(enabled: false, seats: seats, run: run)) }
                    } message: { Text("You can restore this roster later.") }
            }
            // The page also holds the usage-limit choice where the client offers it.
            let limits = roster.resumeAvailable ? "Run limits and usage-limit resets" : "Time and token limits"
            Button { showingLimits = true } label: { actionIcon("ellipsis") }
                .buttonStyle(.plain).help(limits).accessibilityLabel(limits)
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 7)
    }

    private func seatChip(_ seat: ChatRosterSeat) -> some View {
        let row = choices.first { $0.id == seat.choice }
        let current = seat.id == selected
        let title = seat.name.isEmpty ? (row?.label ?? "Unnamed") : seat.name
        let accent = row?.accent ?? .secondary
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let rank = ChatPanelRank(seat.rank)
        let ranked = run.panel && roster.panelAvailable && rank.lead
        return Button { selected = seat.id } label: {
            HStack(spacing: 6) {
                if ranked {
                    // A lead's rank sits before its mark, in its accent.
                    Image(systemName: rank.symbol).font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(accent.opacity(current ? 1 : 0.8))
                        .accessibilityHidden(true)
                }
                if let row { mark(row, false, 14) } else { Image(systemName: "questionmark.circle").font(.system(size: 12)).foregroundStyle(.secondary) }
                Text(title.isEmpty ? "Unnamed" : title)
                    .font(.system(size: 12, weight: current ? .semibold : .medium))
                    .foregroundStyle(current ? Color.primary : .secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(shape.fill(current ? accent.opacity(scheme == .dark ? 0.22 : 0.14) : Color.primary.opacity(scheme == .dark ? 0.06 : 0.05)))
            .overlay(shape.strokeBorder(current ? accent.opacity(scheme == .dark ? 0.58 : 0.45) : Color.primary.opacity(scheme == .dark ? 0.08 : 0.07), lineWidth: current ? 1 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .id(seat.id)
            .accessibilityLabel(team ? seat.name + ", " + (ranked ? rank.title + ", " : "") + (row?.label ?? "no model") : row?.label ?? "No model")
            .accessibilityAddTraits(current ? .isSelected : [])
    }

    /// Team or Panel for the whole roster, and in a Panel the selected seat's
    /// rank. A running Team keeps its structure until it is stopped (the Host
    /// refuses the switch mid-run).
    private var structureRow: some View {
        let locked = roster.working && roster.teamOn
        let structure = Binding(get: { run.structure }, set: { value in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                run.structure = value
                seats = ChatRoster.panelRanks(seats, structure: value)
            }
        })
        let accent = choices.first { $0.id == seat?.choice }?.accent ?? .accentColor
        return HStack(spacing: 8) {
            RosterSegmented(options: [("team", "Team"), ("panel", "Panel")], selection: structure, accent: accent,
                            disabled: locked || disabled)
            .fixedSize()
            .help(locked ? "Stop the Team to switch between Team and Panel."
                  : run.panel ? "Panel: the Boss and Captains take your messages and dispatch tasks to members."
                  : "Team: every member takes each message.")
            Text(run.panel ? "Leads dispatch tasks" : "Everyone takes each message")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            if run.panel, let seat { rankMenu(seat) }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    /// The selected seat's rank. A Panel always has one Boss: naming a new one
    /// makes the old one a Member, and the Boss steps down only that way.
    private func rankMenu(_ seat: ChatRosterSeat) -> some View {
        let current = ChatPanelRank(seat.rank)
        let captains = seats.filter { ChatPanelRank($0.rank) == .captain }.count
        return Menu {
            ForEach(ChatPanelRank.allCases, id: \.self) { rank in
                Button {
                    if let ranked = ChatRoster.setRank(seats, seat: seat.id, to: rank) { seats = ranked }
                } label: {
                    Label(rank.title + (rank == current ? " ✓" : ""), systemImage: rank.symbol)
                }
                .disabled(rank != current && (current == .boss || rank == .captain && captains >= ChatPanelRank.maxCaptains))
            }
        } label: {
            RosterMenuFace(title: current.title, symbol: current.symbol)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .disabled(disabled)
        .help(current == .boss ? "The Boss. Make another seat Boss to change it."
              : "Boss and Captains take your messages and dispatch tasks; Members work the tasks they are given.")
        .accessibilityLabel("Rank of " + seat.name + ": " + current.title)
    }

    /// Simple editable Name field (defaults to model name) and remove button.
    private var nameRow: some View {
        let fieldShape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return HStack(spacing: 8) {
            Text("Name")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            TextField("Member name", text: field(\.name))
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, weight: .semibold))
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(fieldShape.fill(Color.primary.opacity(scheme == .dark ? 0.07 : 0.06)))
                .overlay(fieldShape.strokeBorder(Color.primary.opacity(scheme == .dark ? 0.10 : 0.08), lineWidth: 0.5))
                .accessibilityLabel("Member name")
            Menu {
                ForEach(["task", "contribution"], id: \.self) { mode in
                    Button { run.mode = mode } label: {
                        Text((mode == "task" ? "Task" : "One contribution") + (run.mode == mode ? " ✓" : ""))
                    }
                }
            } label: {
                RosterMenuFace(title: run.mode == "task" ? "Task" : "One contribution")
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help(run.mode == "task" ? "Keep working until finished or stopped." : "Each member contributes once and can request another turn.")
            .accessibilityLabel("Work mode")
            .accessibilityValue(run.mode == "task" ? "Task" : "One contribution")
            Button(role: .destructive, action: removeSeat) {
                Image(systemName: "minus.circle")
                    .font(.system(size: 14))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(seats.count > 1 ? Color.secondary : Color.secondary.opacity(0.3))
            .disabled(seats.count <= 1)
            .help("Remove from the Team")
            .accessibilityLabel("Remove " + (seat?.name ?? "member"))
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 9)
    }

    private func actionIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary).frame(width: 28, height: 30).contentShape(Rectangle())
    }

    private var presetMenu: some View {
        Menu {
            Button("Save as preset…") { presetName = ""; naming = true }.disabled(problem != nil)
            if !presets.presets.isEmpty {
                Divider()
                ForEach(presets.presets) { preset in Button(preset.name) { apply(preset) } }
                Divider()
                Menu("Delete preset") {
                    ForEach(presets.presets) { preset in Button(preset.name, role: .destructive) { presets.remove(preset) } }
                }
            }
        } label: { actionIcon("bookmark") }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .disabled(roster.working).help("Team presets").accessibilityLabel("Team presets")
    }

    private func contextSlider(accent: Color) -> some View {
        let stops = ChatRosterRun.contextPresets
        let tokens = run.contextTokens.formatted() + " tokens"
        let selection = Binding(get: { stops[run.contextStopIndex] }, set: { run.contextTokens = $0 })
        return VStack(spacing: 6) {
            HStack {
                Text("Context per member").foregroundStyle(.secondary)
                Spacer()
                Text(tokens).monospacedDigit().fontWeight(.semibold)
            }
            .font(.system(size: 12, weight: .medium))
            ChatPickerSlider(stops: stops, selection: selection, accent: accent, disabled: disabled,
                             label: "Context per member", valueText: tokens,
                             tickText: { $0 >= 1_000_000 ? "\($0 / 1_000_000)M" : "\($0 / 1_000)K" })
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .help("Applies to every member up to their model’s context window. Space is reserved for output and notes.")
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
        // Removing the Boss makes the first seat the Boss.
        seats = ChatRoster.panelRanks(seats, structure: run.structure)
        selected = seats[min(index, seats.count - 1)].id
    }

    private func apply(_ preset: ChatTeamPreset) {
        var run = preset.run
        // A Host that cannot run Panels gets the preset as a Team.
        if !roster.panelAvailable { run.structure = "team" }
        // Where the picker does not offer the setting, a preset does not change it.
        if !roster.resumeAvailable { run.resumeAtReset = self.run.resumeAtReset }
        seats = ChatRoster.panelRanks(preset.seats { choice in choices.first { $0.id == choice }?.label ?? "" }, structure: run.structure)
        selected = seats.first?.id ?? ""
        self.run = run
    }

    private func handleBrowserChange() {
        guard instantSolo, !disabled, problem == nil, !blocked, let seat else { return }
        applySolo?(seat.choice, seat.effort, seat.speed)
    }

    private func send(_ request: ChatRosterCommit) {
        committed = request
        commit(request)
    }
}

/// A menu's face in the roster picker, drawn like the Name field (a tinted
/// fill and a hairline rim) rather than as a system pop-up, so it keeps the
/// picker's glass and theme on the Mac and iOS.
private struct RosterMenuFace: View {
    var title: String
    var symbol: String? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 5) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary)
            }
            Text(title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color.primary.opacity(0.9)).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 7.5, weight: .semibold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(shape.fill(Color.primary.opacity(scheme == .dark ? 0.07 : 0.06)))
        .overlay(shape.strokeBorder(Color.primary.opacity(scheme == .dark ? 0.10 : 0.08), lineWidth: 0.5))
        .contentShape(shape)
    }
}

/// A two-way choice in the roster picker: a track like the Name field's, with
/// the chosen side lit in the selected seat's accent, as a seat chip is.
private struct RosterSegmented: View {
    var options: [(id: String, title: String)]
    @Binding var selection: String
    var accent: Color
    var disabled = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let track = RoundedRectangle(cornerRadius: 8, style: .continuous)
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let on = option.id == selection
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                Button { selection = option.id } label: {
                    Text(option.title)
                        .font(.system(size: 11.5, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                        .padding(.horizontal, 11)
                        .frame(height: 22)
                        .background(shape.fill(on ? accent.opacity(scheme == .dark ? 0.24 : 0.15) : Color.clear))
                        .overlay(shape.strokeBorder(on ? accent.opacity(scheme == .dark ? 0.55 : 0.42) : Color.clear, lineWidth: 0.75))
                        .contentShape(shape)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(track.fill(Color.primary.opacity(scheme == .dark ? 0.07 : 0.06)))
        .overlay(track.strokeBorder(Color.primary.opacity(scheme == .dark ? 0.10 : 0.08), lineWidth: 0.5))
        .opacity(disabled ? 0.55 : 1)
        .disabled(disabled)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Team or Panel")
    }
}

/// The optional budgets shared across a Team run, and what happens when a
/// member's own plan runs out (`resume`: the client sends that setting).
struct ChatRosterLimits: View {
    @Binding var run: ChatRosterRun
    var resume = false
    var back: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Button(action: back) { Label("Roster", systemImage: "chevron.left") }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
                Text("Time and token limits").font(.system(size: 14, weight: .semibold))
                setting("Time limit (minutes)") { limit($run.minutes, label: "Time limit in minutes") }
                setting("Reported token limit") { limit($run.tokens, label: "Reported token limit") }
                Text("Leave either field blank for no limit. A new message or Resume resets the allowance. Limits are checked between requests and actions, so work in progress can go over. A token limit pauses the run if usage is unavailable.")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if resume {
                    Divider().padding(.vertical, 2)
                    Text("Plan and usage limits").font(.system(size: 14, weight: .semibold))
                    Toggle("Resume members when a usage limit resets", isOn: $run.resumeAtReset)
                        #if os(macOS)
                        .toggleStyle(.checkbox)
                        #endif
                    Text("A member that reaches its plan's limit stops and names the reset time. When this is on, it is tried again shortly after that time, on the same model and account, even if the run has ended. It never happens after you stop the Team, and stops after three tries in a row with no reply. When this is off, the member waits for you to resume it.")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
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
                    HStack(spacing: -size * 0.05) {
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
