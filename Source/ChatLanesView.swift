import SwiftUI
import UniformTypeIdentifiers

// Lanes as they are drawn: one card per agent, three rows while it works or
// asks and one while it does not, in as many columns as the pane has room
// for, then the two lines that gather those with nothing to show, the header
// that says what the run is about, and the shelf of tasks nobody has yet.
// ChatLanes.swift decides what a lane says and where it stands.

private typealias Semantic = HubTheme.Semantic

/// A card on the sky: opaque, tinted by whoever it belongs to while they
/// work, inside a hairline. At half a point SwiftUI's own rounded stroke can
/// drop straight segments, so the outline is filled, as the composer's is.
struct ChatLaneSurface: ViewModifier {
    var tint: Color?
    var rim: Color = Semantic.composerRim
    var width: CGFloat = 0.5
    var radius: CGFloat = 10
    /// Lifted off the paper, for the card that waits on the user.
    var lifted = false
    @Environment(\.chatHues) private var hues

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            ZStack {
                if lifted { shape.fill(hues.transcriptFill ?? Semantic.laneFill).chatElevation() }
                else { shape.fill(hues.transcriptFill ?? Semantic.laneFill) }
                // A paper of the user's own takes the raised step over it.
                if hues.transcriptFill != nil { shape.fill(Semantic.raisedSurface) }
                if let tint { shape.fill(tint.opacity(0.06)) }
                ChatComposerOutline(surface: shape, width: width).fill(rim, style: FillStyle(eoFill: true))
            }
        }
    }
}

/// What a lane asks of the part around it.
struct ChatLaneActions {
    /// Address it from the composer.
    var mention: (ChatLane) -> Void = { _ in }
    var stop: (ChatLane) -> Void = { _ in }
    /// Its rows, in Code's transcript.
    var open: (ChatLane) -> Void = { _ in }
    /// What it waits on the user for, above the composer.
    var show: (ChatLane) -> Void = { _ in }
    /// A task dropped on it, by id.
    var give: (String, ChatLane) -> Void = { _, _ in }
    /// To one row, or back to all of them; every lane at once without one.
    var fold: (ChatLane?, Bool) -> Void = { _, _ in }
}

// MARK: - A lane

struct ChatLaneRow: View {
    let model: ChatModel
    let lane: ChatLane
    let grid: ChatLanes.Grid
    /// Lines of message it may take before it is asked for more.
    var lines = 2
    /// Its chevron, or everyone's, took it to one row.
    var collapsed = false
    /// Helpers at work that its one row stands for too.
    var helpers = 0
    /// Every row keeps the chevron's room once one has it, so the times line up.
    var chevrons = false
    var actions = ChatLaneActions()
    private enum Shown { case message, work, todos }
    @State private var shown: Shown?
    @State private var openRows: Set<String> = []
    @State private var hovering = false
    @State private var targeted = false
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var route: ChatRoute? { model.models.first { $0.id == lane.choice } ?? model.route(named: lane.route) }
    private var accent: Color { route?.accent ?? Semantic.secondaryInk }
    /// More than one row to show, and whether it is down to one of them.
    private var folds: Bool { ChatLanes.folds(lane, in: grid) }
    private var closed: Bool { folds && collapsed }
    private var tall: Bool { lane.full && !closed }
    /// The task stands under the name, not beside it.
    private var below: Bool { grid.stacked && folds && !closed }
    /// At rest, with something it said or did to go back to.
    private var recalls: Bool { !lane.full && lane.parent == nil && (lane.message != nil || !lane.fold.isEmpty) }

    var body: some View {
        VStack(alignment: .leading, spacing: textStyle.scaled(!grid.stacked ? 5 : tall ? 8 : 6)) {
            head
            if below, grid.tasked || lane.task != nil { task() }
            if tall {
                if lane.state == .asks { ask } else {
                    ChatLaneLine(model: model, lane: lane, accent: accent, lines: lines, open: shown == .message) { toggle(.message) }
                }
                if shown == .message { detail(.message) }
                work
            }
            if !closed, let shown, !tall || shown != .message { detail(shown) }
        }
        .padding(.horizontal, textStyle.scaled(12))
        // In columns a working lane is 120 tall: four rows of 18 with 8
        // between them and 12 around. So are two at rest (54) with a gutter
        // of 12 between them, and three of one row (32) with two.
        .padding(.top, textStyle.scaled(grid.stacked ? (tall ? 12 : below ? 6 : 7) : tall ? 9 : 6))
        .padding(.bottom, textStyle.scaled(grid.stacked ? (tall ? 12 : below ? 6 : 7) : tall ? 8 : 6))
        // Rows on their way out go behind the edge as the card closes on them.
        .clipShape(RoundedRectangle(cornerRadius: textStyle.scaled(10), style: .continuous))
        .modifier(ChatLaneSurface(tint: lane.state == .working ? accent : nil, rim: rim, width: targeted ? 1.5 : 0.5, radius: textStyle.scaled(10)))
        .padding(.leading, lane.parent == nil ? 0 : textStyle.scaled(24))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if closed { actions.fold(lane, false) } else if recalls { toggle(lane.message == nil ? .work : .message) } }
        .onDrop(of: lane.memberID == nil ? [] : [.chatTeamTask], isTargeted: $targeted) { providers in
            ChatTasksDrag.receive(providers) { chat, task in if chat == model.stateChatID { actions.give(task, lane) } }
        }
        .contextMenu { menu }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .accessibilityElement(children: .contain)
        .accessibilityLabel([lane.name, lane.identity, lane.task?.title ?? "", status].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityHint(lane.memberID == nil ? "" : "Drop a task here to give it to \(lane.name).")
    }

    private var rim: Color {
        if targeted { return Semantic.ink.opacity(0.55) }
        switch lane.state {
        case .asks: return Semantic.approvalManual.opacity(0.62)
        case .failed: return Semantic.approvalYolo.opacity(0.62)
        case .working: return accent.opacity(lane.parent == nil ? 0.62 : 0.4)
        default: return Semantic.composerRim
        }
    }

    private var status: String {
        switch lane.state {
        case .asks: return "needs you"
        case .working: return "working"
        case .waiting: return lane.reason.isEmpty ? "Waiting" : lane.reason
        case .queued: return lane.reason.isEmpty ? "Queued" : lane.reason
        case .failed: return "Failed"
        case .stopped: return lane.reason.isEmpty ? "Stopped" : lane.reason
        case .done:
            guard let start = lane.started, let end = lane.ended, end - start >= 1 else { return "Done" }
            return "Done in " + ChatLane.span(end - start)
        case .ready: return "Ready"
        }
    }

    // MARK: Who, what, how long

    /// The name is on every form of this row, so one form gives way to the
    /// next at once: fading between them would show it twice.
    private var head: some View {
        HStack(spacing: textStyle.scaled(10)) {
            if below {
                underControls(who(true).frame(maxWidth: .infinity, alignment: .leading)).transition(.identity)
            } else if grid.stacked {
                // One row in a column: who sent the task goes first, then the
                // model, before the task itself is cut short.
                underControls(ViewThatFits(in: .horizontal) {
                    HStack(spacing: textStyle.scaled(12)) { who(true).fixedSize(); task() }
                    HStack(spacing: textStyle.scaled(12)) { who(true).fixedSize(); task(from: false) }
                    HStack(spacing: textStyle.scaled(12)) { who(false).fixedSize(); task() }
                    HStack(spacing: textStyle.scaled(12)) { who(false).fixedSize(); task(from: false) }
                }).transition(.identity)
            } else {
                who(true).frame(maxWidth: min(textStyle.scaled(236), width * 0.4), alignment: .leading)
                underControls(task())
            }
            if closed { tally }
            HStack(spacing: textStyle.scaled(3)) {
                state
                if chevrons { chevron }
            }
        }
        .frame(minHeight: textStyle.scaled(18))
        .opacity(lane.active || lane.state == .failed ? 1 : 0.86)
    }

    private var width: CGFloat { grid.lane }

    private func who(_ whole: Bool) -> some View {
        HStack(spacing: textStyle.scaled(7)) {
            ChatProviderIcon(presentation: route?.presentation, size: textStyle.scaled(lane.parent == nil ? 16 : 13))
            if lane.memberID == nil { name } else {
                Button { actions.mention(lane) } label: { name }.buttonStyle(.plain)
                    .help("Message " + lane.name + (whole ? "" : " (" + lane.identity + ")"))
            }
            if lane.rank.lead {
                Image(systemName: lane.rank.symbol).font(textStyle.system(8.5)).foregroundStyle(Semantic.secondaryInk)
                    .help(lane.rank.title).accessibilityLabel(lane.rank.title)
            }
            if whole {
                Text(lane.identity).font(textStyle.system(11.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.tail)
            }
        }
    }

    private func underControls<Content: View>(_ content: Content) -> some View {
        content.modifier(ChatLaneClearing(room: hovering ? controlRoom : 0))
            .overlay(alignment: .trailing) { if hovering { controls } }
    }

    /// What one row leaves out, as numbers.
    @ViewBuilder private var tally: some View {
        if helpers > 0 { quiet(helpers == 1 ? "1 helper" : "\(helpers) helpers").fixedSize() }
        if !lane.todos.isEmpty {
            let progress = lane.todoProgress
            quiet("\(progress.done)/\(progress.total)").monospacedDigit().fixedSize()
                .help("To-dos: \(progress.done) of \(progress.total) done").accessibilityLabel("To-dos, \(progress.done) of \(progress.total) done")
        }
    }

    /// Down to one row and back. A lane that only has one opens onto what it
    /// last said instead. With Option, every lane follows.
    private var chevron: some View {
        let open = folds ? !collapsed : shown != nil
        return Button {
            if NSEvent.modifierFlags.contains(.option) { actions.fold(nil, open) }
            else if folds { actions.fold(lane, open) } else { toggle(lane.message == nil ? .work : .message) }
        } label: {
            Image(systemName: "chevron.right").font(textStyle.system(8.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                .rotationEffect(.degrees(open ? 90 : 0))
                .frame(width: textStyle.scaled(18), height: textStyle.scaled(18)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The glyph, not its target, ends on the card's inset.
        .padding(.trailing, textStyle.scaled(-5))
        .opacity(folds || recalls ? 1 : 0).allowsHitTesting(folds || recalls)
        .help((open ? "Collapse to one row" : "Expand") + ". Option-click for every lane.")
        .accessibilityLabel((open ? "Collapse " : "Expand ") + lane.name).accessibilityHidden(!folds && !recalls)
    }

    private var name: some View {
        Text(lane.name).font(textStyle.system(13, weight: .semibold)).foregroundStyle(Semantic.ink).lineLimit(1).fixedSize()
    }

    /// The task in hand, then who sent it and how many more it holds.
    private func task(from: Bool = true) -> some View {
        HStack(spacing: textStyle.scaled(6)) {
            if let task = lane.task {
                ChatLaneTaskGlyph(status: task.status, accent: lane.state == .working ? accent : nil, turning: lane.state == .working)
                Text(task.title).font(textStyle.system(12, weight: .medium))
                    .foregroundStyle(lane.full || lane.state == .failed || lane.parent != nil ? Semantic.ink : Semantic.secondaryInk)
                    .lineLimit(1).truncationMode(.tail).help(task.title)
                if from, !task.from.isEmpty {
                    Text("from " + task.from).font(textStyle.system(11)).foregroundStyle(Semantic.secondaryInk.opacity(0.75)).fixedSize()
                }
                if lane.queued > 0 {
                    Text("+\(lane.queued)").font(textStyle.system(10.5)).monospacedDigit().foregroundStyle(Semantic.secondaryInk).fixedSize()
                        .help("\(lane.queued) more queued for \(lane.name)").accessibilityLabel("\(lane.queued) more queued")
                }
            } else if closed, let doing {
                Text(doing).font(textStyle.system(12)).foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.tail)
            } else if below {
                Image(systemName: "circle.dotted").font(textStyle.system(10.5)).frame(width: textStyle.scaled(12), height: textStyle.scaled(12))
                    .foregroundStyle(Semantic.secondaryInk.opacity(0.6)).accessibilityHidden(true)
                Text("No task").font(textStyle.system(12)).foregroundStyle(Semantic.secondaryInk.opacity(0.75))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: textStyle.scaled(18), alignment: .leading)
    }

    /// One row without a task says what it is at instead. At rest, the end
    /// of the row says that.
    private var doing: String? {
        switch lane.state {
        case .asks: return lane.reason.isEmpty ? nil : lane.asks
        case .working: return lane.activity.map { [$0.verb, $0.subject].filter { !$0.isEmpty }.joined(separator: " ") }
        default: return nil
        }
    }

    private var stops: Bool { lane.parent == nil && (lane.state == .working || lane.state == .waiting) }
    private var controlRoom: CGFloat { stops ? 46 : 22 }

    /// Under the pointer only, over the end of the line beside the time, so
    /// nothing moves; the words there fade out from under them.
    private var controls: some View {
        HStack(spacing: 2) {
            if stops {
                control("stop.fill", "Stop " + lane.name + (lane.memberID == nil ? "" : " only; the others carry on")) { actions.stop(lane) }
            }
            control("arrow.up.right", "Open \(lane.name)’s rows in Code") { actions.open(lane) }
        }
    }

    private func control(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                .frame(width: 22, height: textStyle.scaled(20)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill()).help(label).accessibilityLabel(label)
    }

    @ViewBuilder private var state: some View {
        switch lane.state {
        case .asks:
            Button { actions.show(lane) } label: { chip("Needs you", .hand, Semantic.approvalManual) }.buttonStyle(.plain)
        case .failed: chip("Failed", .warning, Semantic.approvalYolo)
        case .working:
            if lane.parent != nil, !grid.stacked, let activity = lane.activity {
                Text([activity.verb, activity.subject].filter { !$0.isEmpty }.joined(separator: " ")).font(textStyle.system(11))
                    .foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.middle).frame(maxWidth: width * 0.3, alignment: .trailing)
            }
            if let started = lane.started {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    let time = ChatLane.clock(tick.date.timeIntervalSince1970 - started)
                    quiet(time).monospacedDigit().fixedSize().accessibilityLabel("Running for " + time)
                }
            }
        default: quiet(status).truncationMode(.tail).frame(maxWidth: width * 0.46, alignment: .trailing).fixedSize(horizontal: lane.reason.count < 40, vertical: true).help(status)
        }
    }

    private func quiet(_ text: String) -> some View {
        Text(text).font(textStyle.system(11)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
    }

    private func chip(_ label: String, _ mark: ChatSharedStatusChip.Mark, _ tone: Color) -> some View {
        ChatSharedStatusChip(label: label, mark: mark, tone: tone, ink: Semantic.ink, secondary: Semantic.secondaryInk)
    }

    // MARK: What it wants, what it did

    private var ask: some View {
        Button { actions.show(lane) } label: {
            HStack(alignment: .firstTextBaseline, spacing: textStyle.scaled(7)) {
                Image(systemName: "hand.raised.fill").font(textStyle.system(10.5)).foregroundStyle(Semantic.approvalManual)
                Text(lane.reason.isEmpty ? "Waiting for your reply" : lane.asks)
                    .font(lane.asksCode ? textStyle.system(11.5, design: .monospaced) : textStyle.font)
                    .foregroundStyle(Semantic.ink).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .frame(minHeight: textStyle.scaled(18))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Show what \(lane.name) needs").accessibilityLabel("\(lane.name) asks: \(lane.reason)")
    }

    /// Code's collapsed row for the work beside that message, and how far
    /// through its own to-dos the lane is.
    @ViewBuilder private var work: some View {
        if !lane.fold.isEmpty || !lane.todos.isEmpty {
            HStack(spacing: textStyle.scaled(12)) {
                if lane.fold.isEmpty { Spacer(minLength: 0) } else {
                    Button { toggle(.work) } label: {
                        ChatSharedFoldHeader(summary: .collect(lane.fold), live: lane.foldLive, open: shown == .work, accent: accent,
                                             ink: Semantic.ink, secondary: Semantic.secondaryInk, scale: textStyle.scaled(1), hovering: hovering)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel((lane.foldLive ? "Working, " : "Worked, ") + ChatToolFoldSummary.activity(lane.fold))
                    .accessibilityValue(shown == .work ? "Expanded" : "Collapsed")
                }
                if !lane.todos.isEmpty { todoTicks }
            }
            .frame(minHeight: textStyle.scaled(18))
        } else if grid.columns > 1 {
            // Nothing run yet: the row keeps its place, so the lanes under
            // this one still line up with those beside them.
            Color.clear.frame(height: textStyle.scaled(18))
        }
    }

    private var todoTicks: some View {
        let progress = lane.todoProgress
        return Button { toggle(.todos) } label: {
            HStack(spacing: textStyle.scaled(7)) {
                if progress.total <= 14 {
                    HStack(spacing: 2) {
                        ForEach(lane.todos, id: \.id) { item in
                            Capsule().fill(item.status == "completed" ? Semantic.secondaryInk : item.status == "in_progress" ? accent : Semantic.selection)
                                .frame(width: progress.total > 8 ? 6 : 10, height: 4)
                        }
                    }
                }
                Text("\(progress.done)/\(progress.total)").font(textStyle.system(11)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).fixedSize()
        .help("To-dos: \(progress.done) of \(progress.total) done")
        .accessibilityLabel("To-dos, \(progress.done) of \(progress.total) done").accessibilityValue(shown == .todos ? "Expanded" : "Collapsed")
    }

    private func toggle(_ next: Shown) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { shown = shown == next ? nil : next }
    }

    // MARK: Opened in place

    @ViewBuilder private func detail(_ shown: Shown) -> some View {
        switch shown {
        case .message:
            if let message = lane.message {
                well(ceiling: 240) { AssistantRow(entry: message, accent: accent, streaming: lane.speaking) }
            }
        case .work:
            well(ceiling: 210) {
                ForEach(lane.fold) { entry in
                    if entry.kind == "tool" {
                        ToolRow(entry: entry, accent: accent, expanded: Binding(get: { openRows.contains(entry.id) }, set: { open in
                            if open { openRows.insert(entry.id) } else { openRows.remove(entry.id) }
                        }), workspace: entry.workspace ?? model.selected?.workspace, live: entry.detail == "Running…")
                    } else { AssistantRow(entry: entry, accent: accent, streaming: false) }
                }
            }
        case .todos:
            well(ceiling: 210) {
                ForEach(lane.todos, id: \.id) { item in
                    HStack(alignment: .firstTextBaseline, spacing: textStyle.scaled(8)) {
                        ChatLaneTaskGlyph(status: item.status, accent: accent)
                        Text(item.content).font(textStyle.system(12))
                            .foregroundStyle(item.status == "in_progress" ? Semantic.ink : Semantic.secondaryInk)
                    }
                    .accessibilityElement(children: .combine).accessibilityValue(ChatTaskStatus.label(item.status))
                }
            }
        }
    }

    private func well<Content: View>(ceiling: CGFloat, @ViewBuilder _ content: () -> Content) -> some View {
        let rows = VStack(alignment: .leading, spacing: textStyle.scaled(6), content: content)
            .padding(.horizontal, textStyle.scaled(10)).padding(.vertical, textStyle.scaled(8)).frame(maxWidth: .infinity, alignment: .leading)
        return ChatCappedHeight(ceiling: textStyle.scaled(ceiling)) {
            ScrollView(.vertical) { rows }.scrollBounceBehavior(.basedOnSize).defaultScrollAnchor(shown == .work ? .bottom : .top)
        }
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.raisedSurface))
    }

    @ViewBuilder private var menu: some View {
        if lane.memberID != nil { Button("Message " + lane.name) { actions.mention(lane) } }
        Button("Open in Code") { actions.open(lane) }
        if folds {
            Divider()
            Button(collapsed ? "Expand" : "Collapse") { actions.fold(lane, !collapsed) }
            Button(collapsed ? "Expand All" : "Collapse All") { actions.fold(nil, !collapsed) }
        }
        if lane.state == .working || lane.state == .waiting, lane.parent == nil {
            Divider()
            Button("Stop " + lane.name) { actions.stop(lane) }
        }
    }
}

/// A lane's middle row. What it last said holds the row while that is news;
/// after that the row says what it is doing, in the words of the strip above
/// Code's composer, so a lane never sits on an old line.
private struct ChatLaneLine: View {
    let model: ChatModel
    let lane: ChatLane
    let accent: Color
    let lines: Int
    /// The whole message stands under this row, which then only names it.
    let open: Bool
    let expand: () -> Void
    /// Streamed text redraws this row alone, never the list.
    @ObservedObject private var updates: ChatModel.TranscriptTextUpdates
    /// When the message last grew, as seen here.
    @State private var heard: Date?
    @Environment(\.chatTextStyle) private var textStyle

    init(model: ChatModel, lane: ChatLane, accent: Color, lines: Int, open: Bool, expand: @escaping () -> Void) {
        self.model = model; self.lane = lane; self.accent = accent; self.lines = lines; self.open = open; self.expand = expand
        updates = model.transcriptTextUpdates
    }

    private var message: ChatEntry? {
        lane.message.flatMap { held in model.entries.last { $0.id == held.id } ?? held }
    }

    var body: some View {
        let message = message
        TimelineView(.periodic(from: .now, by: 1)) { tick in
            if open, message != nil { title } else if let message, isNews(message, at: tick.date) { said(message) } else { doing }
        }
        .frame(maxWidth: .infinity, minHeight: textStyle.scaled(18), alignment: .leading)
        .onChange(of: message.map { $0.id + "/" + String($0.text.utf8.count) }) { _, _ in heard = Date() }
    }

    private var title: some View {
        Button(action: expand) {
            HStack(spacing: textStyle.scaled(5)) {
                Text("Latest message").font(textStyle.system(12, weight: .medium)).foregroundStyle(Semantic.secondaryInk)
                Image(systemName: "chevron.down").font(textStyle.system(8, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Back to one line").accessibilityLabel("Latest message from " + lane.name).accessibilityValue("Expanded")
    }

    private func isNews(_ message: ChatEntry, at now: Date) -> Bool {
        guard !lane.speaking else { return true }
        let last = max(heard?.timeIntervalSince1970 ?? 0, message.time ?? 0)
        return now.timeIntervalSince1970 - last < ChatLanes.messageHold
    }

    private func said(_ message: ChatEntry) -> some View {
        let words = ChatLanes.preview(message.text)
        return Button(action: expand) {
            Text(ChatMarkdownBlocks.inline(words)).font(textStyle.font).foregroundStyle(Semantic.ink)
                .lineLimit(lines).truncationMode(.tail).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Show the whole message").accessibilityLabel(lane.name + " said: " + words)
    }

    private var doing: some View {
        let line = lane.activity?.providerActivityLine.map(ChatMarkdownBlocks.inline)
        let verb = lane.activity?.verb ?? "Working…", subject = lane.activity?.subject ?? "", code = lane.activity?.code ?? false
        return Button(action: expand) {
            HStack(alignment: .firstTextBaseline, spacing: textStyle.scaled(7)) {
                ChatSharedShimmerText(label: line.map { Text($0) } ?? Text(verb), active: lane.activity?.live ?? true, accent: accent, base: Semantic.secondaryInk)
                    .font(.system(size: textStyle.scaled(13), weight: line == nil ? .medium : nil))
                    .lineLimit(1).fixedSize(horizontal: line == nil, vertical: true)
                if !subject.isEmpty {
                    Text(subject).font(textStyle.system(code ? 11.5 : 12.5, design: code ? .monospaced : .default))
                        .foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).allowsHitTesting(lane.message != nil)
        .help(lane.message.map { "Last said: " + String(ChatLanes.preview($0.text).prefix(300)) } ?? "")
        .accessibilityLabel([lane.name, line.map { String($0.characters) } ?? verb, subject].filter { !$0.isEmpty }.joined(separator: " "))
    }
}

/// A task's or a to-do's state, in the Tasks board's own shapes. It turns
/// slowly while its lane works on it.
struct ChatLaneTaskGlyph: View {
    var status: String
    var accent: Color?
    var turning = false
    @State private var turn = false
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.chatAnimationsActive) private var animationsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: ChatTaskStatus.symbol(status)).font(textStyle.system(10.5))
            .foregroundStyle(ChatTaskStatus.tone(status) ?? (status == "in_progress" ? accent : nil) ?? Semantic.secondaryInk)
            .rotationEffect(.degrees(turn ? 360 : 0))
            .animation(turn ? .linear(duration: 6).repeatForever(autoreverses: false) : nil, value: turn)
            .frame(width: textStyle.scaled(12), height: textStyle.scaled(12))
            .onChange(of: turning && status == "in_progress" && animationsActive && !reduceMotion, initial: true) { _, on in turn = on }
            .accessibilityHidden(true)
    }
}

// MARK: - The list

/// Clears the end of a line, softly, for the controls drawn over it.
private struct ChatLaneClearing: ViewModifier {
    var room: CGFloat
    func body(content: Content) -> some View {
        content.mask {
            HStack(spacing: 0) {
                Color.black
                if room > 0 {
                    LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .leading, endPoint: .trailing).frame(width: 18)
                    Color.clear.frame(width: room)
                }
            }
        }
    }
}

/// Lanes in columns of one width, each close under the last in its own. A
/// layout, not stacks, so a lane that changes column keeps what is open in it
/// and glides there.
struct ChatLaneColumns: Layout {
    var grid: ChatLanes.Grid
    struct Column: LayoutValueKey { static let defaultValue = 0 }

    private func arrange(_ subviews: Subviews) -> (origins: [CGPoint], height: CGFloat) {
        var bottoms = Array(repeating: CGFloat.zero, count: max(1, grid.columns)), origins: [CGPoint] = []
        for subview in subviews {
            let column = min(max(0, subview[Column.self]), bottoms.count - 1)
            let top = bottoms[column] + (bottoms[column] > 0 ? grid.gap : 0)
            origins.append(CGPoint(x: CGFloat(column) * (grid.lane + grid.gap), y: top))
            bottoms[column] = top + subview.sizeThatFits(ProposedViewSize(width: grid.lane, height: nil)).height
        }
        return (origins, bottoms.max() ?? 0)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: grid.width, height: arrange(subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, origin) in zip(subviews, arrange(subviews).origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: ProposedViewSize(width: grid.lane, height: nil))
        }
    }
}

/// Every lane under the composer: those that need the user, those at work,
/// then the rest, with a line each for the waiting and the finished once
/// there are more than the columns hold.
struct ChatLanesList: View {
    let model: ChatModel
    let lanes: [ChatLane]
    let grid: ChatLanes.Grid
    /// Lanes taken to one row.
    var collapsed: Set<String> = []
    var actions = ChatLaneActions()
    @State private var opened: Set<String> = []
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let listing = ChatLanes.listing(lanes, columns: grid.columns, collapsed: collapsed)
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: grid.gap) {
                cards(listing.shown)
                strip(listing.waiting, "waiting")
                strip(listing.finished, "done")
            }
            .frame(width: grid.width, alignment: .leading)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity)
        }
        // A scroller that takes room would push the lanes out from under the
        // composer; the fade says there is more.
        .scrollIndicators(.never).scrollBounceBehavior(.basedOnSize)
        .mask {
            VStack(spacing: 0) {
                Color.black
                LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom).frame(height: 14)
            }
        }
    }

    private func cards(_ shown: [ChatLane]) -> some View {
        let places = ChatLanes.places(shown, in: grid)
        // One line each once there are more than a couple to read, so a grid's
        // rows stay level while the lanes talk.
        let lines = grid.columns == 1 && lanes.filter(\.full).count <= 2 ? 2 : 1
        let chevrons = lanes.contains { ChatLanes.folds($0, in: grid) || $0.parent == nil && $0.message != nil }
        return ChatLaneColumns(grid: grid) {
            ForEach(shown) { lane in
                ChatLaneRow(model: model, lane: lane, grid: grid, lines: lines, collapsed: collapsed.contains(lane.id),
                            helpers: lanes.filter { $0.parent == lane.id }.count, chevrons: chevrons, actions: actions)
                    // As a card glides to its new place its words go with it;
                    // on their own they would be waiting there already.
                    .geometryGroup()
                    .layoutValue(key: ChatLaneColumns.Column.self, value: places[lane.id] ?? 0)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: shown.map { $0.id + ":\(places[$0.id] ?? 0)" })
    }

    @ViewBuilder private func strip(_ lanes: [ChatLane], _ word: String) -> some View {
        if !lanes.isEmpty {
            let open = opened.contains(word)
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                    if open { opened.remove(word) } else { opened.insert(word) }
                }
            } label: {
                HStack(spacing: textStyle.scaled(6)) {
                    Image(systemName: "chevron.right").font(textStyle.system(8.5, weight: .bold)).foregroundStyle(Semantic.secondaryInk)
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: textStyle.scaled(16))
                    HStack(spacing: textStyle.scaled(3)) {
                        ForEach(lanes) { lane in
                            ChatProviderIcon(presentation: (model.models.first { $0.id == lane.choice } ?? model.route(named: lane.route))?.presentation,
                                             size: textStyle.scaled(13)).accessibilityHidden(true)
                        }
                    }
                    Text("\(lanes.count) \(word)").font(textStyle.system(11.5, weight: .medium)).foregroundStyle(Semantic.secondaryInk)
                }
                .padding(.leading, 6).padding(.trailing, 10).frame(height: textStyle.scaled(26)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).modifier(ChatHoverFill())
            .accessibilityLabel("\(lanes.count) \(word): " + lanes.map(\.name).joined(separator: ", "))
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open { cards(lanes) }
        }
    }
}

// MARK: - What the run is about

/// The line between the composer and the lanes: what the user last asked
/// for, and how many of the Team's tasks are done.
struct ChatLanesRunHeader: View {
    let model: ChatModel
    let prompt: ChatEntry?
    let progress: ChatTaskProgress
    /// Sends the Team to its open tasks, while it is idle and has some.
    var start: (() -> Void)?
    /// Every lane is down to one row, and the way there and back; nil with
    /// fewer than two to take.
    var collapsed = false
    var fold: (() -> Void)?
    @State private var open = false
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        if prompt != nil || progress.total > 0 {
            HStack(alignment: .firstTextBaseline, spacing: textStyle.scaled(14)) {
                if let prompt { asked(prompt) } else { Spacer(minLength: 0) }
                if progress.total > 0 { tasks }
                if let start {
                    Button("Start", action: start).buttonStyle(ChatButtonStyle())
                        .help("Send the Team to work through its open tasks")
                }
                if let fold {
                    Button(action: fold) {
                        Image(systemName: collapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical").font(textStyle.system(11))
                            .foregroundStyle(Semantic.secondaryInk).frame(width: textStyle.scaled(24), height: textStyle.scaled(18)).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).modifier(ChatHoverFill()).padding(.trailing, -6)
                    .help(collapsed ? "Expand every lane" : "Collapse every lane to one row")
                    .accessibilityLabel(collapsed ? "Expand every lane" : "Collapse every lane")
                }
            }
            .padding(.horizontal, 6)
        }
    }

    private func asked(_ prompt: ChatEntry) -> some View {
        Button { open.toggle() } label: {
            HStack(alignment: .firstTextBaseline, spacing: textStyle.scaled(7)) {
                Text("You").font(textStyle.system(11.5, weight: .semibold)).foregroundStyle(Semantic.ink)
                Text(open ? prompt.text : prompt.text.split(whereSeparator: \.isNewline).joined(separator: " ")).font(textStyle.system(11.5)).foregroundStyle(Semantic.secondaryInk)
                    .lineLimit(open ? 8 : 1).truncationMode(.tail).multilineTextAlignment(.leading)
                if let time = prompt.time {
                    TimelineView(.everyMinute) { tick in
                        Text(ChatRailTime.short(Date(timeIntervalSince1970: time), now: tick.date)).font(textStyle.system(11))
                            .foregroundStyle(Semantic.secondaryInk.opacity(0.7)).fixedSize()
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(open ? "Show one line" : "Show the whole message")
        .accessibilityLabel("You said: " + prompt.text).accessibilityValue(open ? "Expanded" : "Collapsed")
    }

    private var tasks: some View {
        HStack(spacing: textStyle.scaled(8)) {
            Text("\(progress.done) of \(progress.total) done").font(textStyle.system(11)).monospacedDigit().foregroundStyle(Semantic.secondaryInk).fixedSize()
            ChatTasksProgressBar(progress: progress).frame(width: textStyle.scaled(108))
        }
        .help(progress.legend).accessibilityElement(children: .ignore).accessibilityLabel("Tasks: " + progress.summary)
    }
}

extension ChatTaskProgress {
    /// The same counts, from the Team's own task list.
    init(team tasks: [ChatTeamTask]) {
        self.init([])
        for task in tasks {
            switch task.status {
            case "completed": done += 1
            case "in_progress": active += 1
            case "blocked", "paused": stuck += 1
            default: waiting += 1
            }
        }
    }
}

// MARK: - Tasks nobody has yet

/// Unassigned tasks along the foot of the pane. Drag one onto a lane, or
/// click it and choose who takes it.
struct ChatLanesShelf: View {
    let model: ChatModel
    let tasks: [ChatTeamTask]
    let lanes: [ChatLane]
    var give: (ChatTeamTask, String) -> Void
    var finish: (ChatTeamTask) -> Void

    var body: some View {
        if !tasks.isEmpty {
            HStack(spacing: 8) {
                Text("Unassigned").font(.system(size: 11, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                Text("\(tasks.count)").font(.system(size: 11)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
                ViewThatFits(in: .horizontal) {
                    chips
                    ScrollView(.horizontal, showsIndicators: false) { chips }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 6).frame(height: 36)
            .accessibilityElement(children: .contain).accessibilityLabel("Unassigned tasks")
        }
    }

    private var chips: some View { HStack(spacing: 6) { ForEach(tasks) { chip($0) } } }

    private func chip(_ task: ChatTeamTask) -> some View {
        Menu {
            Section("Give to") {
                ForEach(lanes.filter { $0.memberID != nil }) { lane in Button(lane.name) { give(task, lane.memberID ?? "") } }
            }
            Divider()
            Button("Mark as done") { finish(task) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: ChatTaskStatus.symbol(task.status)).font(.system(size: 10))
                    .foregroundStyle(ChatTaskStatus.tone(task.status) ?? Semantic.secondaryInk)
                Text(task.title).font(.system(size: 12)).foregroundStyle(Semantic.ink).lineLimit(1).truncationMode(.tail).frame(maxWidth: 240)
            }
            .fixedSize()
            .padding(.horizontal, 9).frame(height: 24)
            .modifier(ChatLaneSurface(radius: 8))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .onDrag { ChatTasksDrag.provider(team: model.stateChatID, task: task.id) }
        .help(task.title + "\nDrag it onto a lane, or click to choose who takes it.")
        .accessibilityLabel(task.title + ", unassigned")
    }
}
