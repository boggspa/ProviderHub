import SwiftUI

// Lanes on the iPhone and the iPad: the selected chat as one row an agent, in
// place of its transcript (docs/chat-lanes.md, "On the iPhone and iPad"). It
// says who is at work, on what, and what each last said; a tap opens a lane
// where it stands. What waits on the user is above the composer
// (CompanionNeeds), in the transcript and here alike.

/// What the window has room for. It goes by the width the app is given and
/// never by the device or which way it is held, so a closed and an open
/// iPhone Duo, half an iPad and a phone on its side each get what fits.
enum CompanionFit {
    static let rail: CGFloat = 250
    /// The chat list beside the chat, which keeps at least 420 points.
    static func showsRail(_ width: CGFloat) -> Bool { width >= rail + 420 }
    /// The header keeps to its fewest buttons.
    static func compact(_ width: CGFloat) -> Bool { width < 600 }
    /// A small iPhone with Display Zoom: a Team's composer has no room for the context ring.
    static func narrow(_ width: CGFloat) -> Bool { width < 350 }
    static func inspectorBeside(_ width: CGFloat) -> Bool { width >= 1000 }
    /// A phone on its side, or an iPad on its side with the keyboard up: what
    /// has changed goes to the line under the composer, as on a phone. It goes
    /// by the window, since the composer's own height would answer back.
    static func short(_ height: CGFloat) -> Bool { height < 480 }
    /// Between the header and the composer: under this much, what waits on the
    /// user has all of it.
    static let tight: CGFloat = 360
    /// Lanes stand two across once each can be 340 points wide.
    static func columns(_ width: CGFloat, lanes: Int, scale: CGFloat = 1) -> Int { lanes > 1 && width >= 2 * 340 * scale + 48 ? 2 : 1 }
}

/// What a lane asks of the chat around it.
struct CompanionLaneActions {
    /// Writes to it from the composer.
    var message: (CompanionLane) -> Void = { _ in }
    /// Stops a member's part of the run, or starts it again; nil while the Mac would refuse.
    var stop: ((CompanionLane) -> Void)?
    var start: ((CompanionLane) -> Void)?
    /// Goes to a row in the transcript.
    var show: (String) -> Void = { _ in }
    /// The files the last run changed.
    var review: () -> Void = {}
    /// Brings its card above the composer to the front.
    var raise: (CompanionLane) -> Void = { _ in }
    /// Rows from before the ones this device holds; nil when it holds them all.
    var loadOlder: (() -> Void)?
}

/// A lane's words and tone at the end of its first line.
struct CompanionLaneStanding: Equatable {
    var words: String
    var symbol = ""
    var tone: Color?
    init(_ lane: CompanionLane) {
        switch lane.state {
        case .asks: words = "Needs you"; tone = CompanionTheme.manual
        case .working: words = "Working"
        case .waiting: words = "Waiting"
        case .queued: words = "Queued"
        case .failed: words = "Failed"; tone = CompanionTheme.yolo
        case .stopped: words = "Stopped"
        case .done:
            symbol = "checkmark"
            if let started = lane.started, let ended = lane.ended, ended - started >= 1 { words = ChatLaneRules.span(ended - started) } else { words = "Done" }
        case .ready: words = "Ready"
        }
    }
}

struct CompanionLanesView: View {
    let lanes: CompanionLanes
    /// The user's last message: with no transcript, the list says what was asked.
    var prompt = ""
    var activities: [CompanionActivity] = []
    var models: [RemoteValue] = []
    /// The last run's changed files, once the Mac has sent them.
    var changes: RemoteValue = .null
    /// Lanes with a card above the composer, which says what they need.
    var docked = Set<String>()
    var actions = CompanionLaneActions()
    var refresh: () async -> Void = {}
    /// The lane open by hand; "" once the user has closed the only one.
    @State var chosen: String?
    /// The folded lines opened by hand: "waiting" and "finished".
    @State private var listed = Set<String>()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("companionSurface") private var surfaceStyle = "solid"
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1
    /// The composer's width, and the longest line worth reading.
    @ScaledMetric(relativeTo: .body) private var reading: CGFloat = 760

    private var mains: [CompanionLane] { lanes.lanes.filter { $0.parent == nil } }
    /// One lane has the screen to itself, so it is open until it is closed.
    private var open: String? { chosen ?? (mains.count == 1 ? mains[0].id : nil) }

    var body: some View {
        GeometryReader { slot in
            let columns = CompanionFit.columns(slot.size.width, lanes: mains.count, scale: scale)
            let listing = ChatLaneRules.listing(lanes.lanes, columns: columns)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    heading
                    if let answer = lanes.answer, mains.count > 1 {
                        finished(answer).padding(.bottom, columns > 1 ? 12 : 6)
                    }
                    if columns > 1 { grid(listing, columns: columns) } else { list(listing) }
                }
                .padding(.top, 12).padding(.bottom, 28)
                .modifier(CompanionLanesColumn(columns: columns))
            }
            .scrollBounceBehavior(.always)
            .refreshable { await refresh() }
            .modifier(CompanionKeyboardDismissal())
            .overlay(alignment: .bottom) {
                // A row fades out over what stands below instead of being cut
                // through. Glass shows what is behind it, so it has no fade.
                if surfaceStyle != "glass" {
                    LinearGradient(colors: [CompanionTheme.surface.opacity(0), CompanionTheme.surface], startPoint: .top, endPoint: .bottom)
                        .frame(height: 20).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Lanes")
    }

    // MARK: Above the lanes

    @ViewBuilder private var heading: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !prompt.isEmpty {
                Text(prompt).font(.footnote).foregroundStyle(CompanionTheme.secondary).lineLimit(2).accessibilityLabel("You asked: " + prompt)
            }
            // One lane says how it stands itself, and so does a finished run.
            if mains.count > 1, lanes.answer == nil { Text(ChatLaneRules.summary(lanes.lanes)).font(.footnote.weight(.semibold)).monospacedDigit() }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8).accessibilityElement(children: .combine)
    }

    /// The run's answer in full. The list scrolls, so it takes what it needs.
    private func finished(_ entry: RemoteEntry) -> some View {
        let lane = lanes.lanes.first { $0.memberID == entry.memberID }
        let brand = CompanionBranding.presentation(route: entry.route.isEmpty ? lane?.route ?? "" : entry.route, label: lane?.model ?? "Assistant", models: models)
        let took = lanes.run.seconds.flatMap { $0 < 1 ? nil : ChatLaneRules.span($0) }
        let title = (lane?.name ?? brand.label) + (lanes.run.stopped ? " was stopped" + (took.map { " after " + $0 } ?? "") : " finished" + (took.map { " in " + $0 } ?? ""))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                CompanionProviderMark(presentation: brand, size: 18 * scale).accessibilityHidden(true)
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
                Spacer(minLength: 0)
            }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            CompanionReading(entry: entry).frame(maxWidth: reading - 28, alignment: .leading)
            HStack(spacing: 8) {
                CompanionLaneButton("Transcript", symbol: "text.alignleft") { actions.show(entry.id) }
                CompanionLaneChanges(changes: changes, action: actions.review)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .modifier(CompanionElevation(cornerRadius: CompanionTheme.panelRadius, lineWidth: 0.5))
    }

    // MARK: The lanes

    private func list(_ listing: ChatLaneListing<CompanionLane>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(listing.shown.enumerated()), id: \.element.id) { index, lane in
                if index > 0, lane.parent == nil { rule }
                row(lane, card: false)
            }
            gathered("waiting", "waiting", listing.waiting, card: false)
            gathered("finished", "done", listing.finished, card: false)
        }
        .animation(motion, value: listing.shown.map(\.id))
    }

    private func grid(_ listing: ChatLaneListing<CompanionLane>, columns: Int) -> some View {
        // By its state alone: opening a lane moves its own column and sends
        // nobody across the room.
        let places = ChatLaneRules.places(listing.shown, columns: columns) { $0.parent != nil ? 1 : $0.full ? 4 : 2 }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(0..<columns, id: \.self) { column in
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(listing.shown.filter { $0.parent == nil && places[$0.id] == column }) { lane in
                            VStack(alignment: .leading, spacing: 0) {
                                row(lane, card: true)
                                ForEach(listing.shown.filter { $0.parent == lane.id }) { row($0, card: true) }
                            }
                            .modifier(CompanionLaneCard(rim: rim(lane)))
                        }
                    }.frame(maxWidth: .infinity, alignment: .top)
                }
            }
            gathered("waiting", "waiting", listing.waiting, card: true)
            gathered("finished", "done", listing.finished, card: true)
        }
        .animation(motion, value: listing.shown.map(\.id))
    }

    /// Lanes that would crowd out the ones at work: a line that opens.
    @ViewBuilder private func gathered(_ key: String, _ words: String, _ lanes: [CompanionLane], card: Bool) -> some View {
        if !lanes.isEmpty {
            let shown = listed.contains(key)
            VStack(alignment: .leading, spacing: 0) {
                if !card { rule }
                Button { withAnimation(motion) { if shown { listed.remove(key) } else { listed.insert(key) } } } label: {
                    HStack(spacing: 8) {
                        Text("\(lanes.count) \(words)").font(.subheadline).monospacedDigit().foregroundStyle(CompanionTheme.secondary).fixedSize()
                        if !shown {
                            HStack(spacing: 5) { ForEach(lanes.prefix(8)) { CompanionProviderMark(presentation: brand($0), size: 15 * scale).opacity(0.65) } }.accessibilityHidden(true)
                        }
                        Spacer(minLength: 0)
                        CompanionLaneChevron(open: shown)
                    }.padding(.horizontal, card ? 14 : 0).frame(minHeight: 48).contentShape(Rectangle())
                }
                .buttonStyle(.plain).companionHover()
                .accessibilityLabel("\(lanes.count) \(words): " + lanes.map(\.name).joined(separator: ", ")).accessibilityValue(shown ? "Expanded" : "Collapsed")
                if shown { ForEach(lanes) { lane in rule; row(lane, card: card) } }
            }
            .modifier(CompanionLaneCard(rim: card ? CompanionTheme.composerRim : nil))
        }
    }

    private func row(_ lane: CompanionLane, card: Bool) -> some View {
        CompanionLaneRow(lane: lane, activity: activity(lane), brand: brand(lane), open: open == lane.id, card: card, docked: docked.contains(lane.id), scale: scale,
                         actions: actions) {
            if open != lane.id, docked.contains(lane.id) { actions.raise(lane) }
            withAnimation(motion) { chosen = open == lane.id ? "" : lane.id }
        }.equatable()
    }

    private var rule: some View { CompanionTheme.hairline.frame(height: 1).accessibilityHidden(true) }
    private var motion: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.18) }
    private func brand(_ lane: CompanionLane) -> CompanionPresentation { CompanionBranding.presentation(route: lane.route, label: lane.model, models: models) }
    private func activity(_ lane: CompanionLane) -> ChatActivityDescription? {
        lane.memberID == nil ? lane.parent == nil ? activities.first?.description : nil : activities.first { $0.id == lane.memberID }?.description
    }
    private func rim(_ lane: CompanionLane) -> Color {
        switch lane.state {
        case .asks: return CompanionTheme.manual.opacity(0.55)
        case .failed: return CompanionTheme.yolo.opacity(0.55)
        case .working: return brand(lane).accent.opacity(0.5)
        default: return CompanionTheme.composerRim
        }
    }
}

/// One column keeps the composer's; two take the width they need.
private struct CompanionLanesColumn: ViewModifier {
    var columns: Int
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 1120
    @ViewBuilder func body(content: Content) -> some View {
        if columns > 1 { content.frame(maxWidth: width).padding(.horizontal, 16).frame(maxWidth: .infinity) }
        else { content.modifier(CompanionColumn()) }
    }
}

private struct CompanionLaneCard: ViewModifier {
    /// Nil on a phone, where a hairline is all that parts two lanes.
    var rim: Color?
    @ViewBuilder func body(content: Content) -> some View {
        if let rim {
            let shape = RoundedRectangle(cornerRadius: CompanionTheme.panelRadius, style: .continuous)
            content.background(shape.fill(CompanionTheme.composerFill)).clipShape(shape).overlay(shape.strokeBorder(rim, lineWidth: 0.75))
        } else { content }
    }
}

struct CompanionLaneChevron: View {
    var open: Bool
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(CompanionTheme.secondary)
            .rotationEffect(.degrees(open ? 90 : 0)).accessibilityHidden(true)
    }
}

/// A small button in an open lane, as tall as a finger needs around it.
struct CompanionLaneButton: View {
    var title: String
    var symbol: String
    var action: () -> Void
    init(_ title: String, symbol: String, action: @escaping () -> Void) { self.title = title; self.symbol = symbol; self.action = action }
    var body: some View {
        let shape = Capsule(style: .continuous)
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.caption.weight(.semibold))
                Text(title).font(.footnote.weight(.medium)).lineLimit(1)
            }
            .padding(.horizontal, 12).frame(minHeight: 34).background(CompanionTheme.selection, in: shape)
            .padding(.vertical, 5).contentShape(Rectangle())
        }.buttonStyle(.plain).companionHover(cornerRadius: 17)
    }
}

/// "4 files +120 −33": what the last run changed, and the way to it.
struct CompanionLaneChanges: View {
    var changes: RemoteValue
    var action: () -> Void
    var body: some View {
        let files = changes["files"].rows
        if !files.isEmpty {
            let added = files.reduce(0) { $0 + $1["added"].int }, removed = files.reduce(0) { $0 + $1["removed"].int }
            let count = max(changes["totalFiles"].int, files.count)
            Button(action: action) {
                HStack(spacing: 6) {
                    Text(count == 1 ? "1 file" : "\(count) files").font(.footnote.weight(.medium))
                    ChatSharedPatchStatsLabel(stats: ChatPatchStats(added: added, removed: removed), size: 11.5)
                }
                .lineLimit(1).padding(.horizontal, 12).frame(minHeight: 34).background(CompanionTheme.selection, in: Capsule(style: .continuous))
                .padding(.vertical, 5).contentShape(Rectangle())
            }.buttonStyle(.plain).companionHover(cornerRadius: 17).accessibilityHint("Shows the changes")
        }
    }
}

/// A message in the transcript's own type.
struct CompanionReading: View {
    let entry: RemoteEntry
    var streaming = false
    @ScaledMetric(relativeTo: .body) private var textSize: CGFloat = 13
    var body: some View {
        CompanionMessageText(text: ChatReplySources.split(entry.text).body, size: textSize, streaming: streaming).equatable()
            .frame(maxWidth: .infinity, alignment: .leading).companionCopyMenu(entry.text)
    }
}

// MARK: - One lane

/// Closed, a lane is who it is, its task and what it is doing now. Open, the
/// whole of its last message, its to-dos, the tools beside that message, and
/// what the user can do about it.
struct CompanionLaneRow: View, Equatable {
    let lane: CompanionLane
    let activity: ChatActivityDescription?
    let brand: CompanionPresentation
    let open: Bool
    /// In a card of its own, which already wears the lane's colour.
    let card: Bool
    /// What it needs is on the card above the composer, and is not said twice.
    let docked: Bool
    let scale: CGFloat
    var actions = CompanionLaneActions()
    var toggle: () -> Void = {}
    @State private var allTodos = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.lane == rhs.lane && lhs.activity == rhs.activity && lhs.brand == rhs.brand && lhs.open == rhs.open && lhs.card == rhs.card && lhs.docked == rhs.docked && lhs.scale == rhs.scale
            && (lhs.actions.stop == nil) == (rhs.actions.stop == nil) && (lhs.actions.start == nil) == (rhs.actions.start == nil)
            && (lhs.actions.loadOlder == nil) == (rhs.actions.loadOlder == nil)
    }

    private var standing: CompanionLaneStanding { CompanionLaneStanding(lane) }
    private var tint: Color? {
        switch lane.state {
        case .asks: return CompanionTheme.manual
        case .failed: return CompanionTheme.yolo
        case .working: return brand.accent
        default: return nil
        }
    }

    var body: some View {
        if lane.parent != nil { helper } else {
            VStack(alignment: .leading, spacing: 0) {
                Button(action: toggle) { head.contentShape(Rectangle()) }.buttonStyle(.plain).companionHover()
                    .accessibilityElement(children: .ignore).accessibilityLabel(spoken).accessibilityAddTraits(.isButton)
                    .accessibilityValue(open ? "Expanded" : "Collapsed").accessibilityHint(open ? "" : "Shows its last message, its to-dos and its tools")
                if open { details.padding(.bottom, 12).transition(.opacity) }
            }
            .padding(.horizontal, card ? 14 : 0)
            .overlay(alignment: .leading) {
                // A phone's lanes have no box, so the colour runs down the edge.
                if !card, let tint { Capsule().fill(tint).frame(width: 3).padding(.vertical, 12).offset(x: -10).accessibilityHidden(true) }
            }
        }
    }

    // MARK: Closed

    private var head: some View {
        HStack(alignment: .top, spacing: 10) {
            CompanionProviderMark(presentation: brand, size: 20 * scale).opacity(lane.state.active || lane.state == .failed ? 1 : 0.6)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(lane.name).font(.subheadline.weight(.semibold)).lineLimit(1).layoutPriority(1)
                    if lane.rank.lead { Image(systemName: lane.rank.symbol).font(.caption2).foregroundStyle(CompanionTheme.secondary) }
                    Spacer(minLength: 6)
                    if lane.todosTotal > 0 {
                        Text("\(lane.todosDone)/\(lane.todosTotal)").font(.caption).monospacedDigit().foregroundStyle(CompanionTheme.secondary).fixedSize()
                    }
                    state
                    CompanionLaneChevron(open: open)
                }
                if let task = lane.task {
                    Text(task.title).font(.subheadline).foregroundStyle(lane.state.active || lane.state == .failed ? CompanionTheme.ink : CompanionTheme.secondary)
                        .lineLimit(open ? 6 : 1).multilineTextAlignment(.leading)
                }
                if !open { line }
            }
        }
        .padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
    }

    @ViewBuilder private var state: some View {
        if lane.state == .working, let started = lane.started {
            CompanionLaneClock(started: started)
        } else {
            HStack(spacing: 4) {
                if !standing.symbol.isEmpty { Image(systemName: standing.symbol).font(.system(size: 9.5 * scale, weight: .bold)) }
                Text(standing.words).font(.caption.weight(standing.tone == nil ? .regular : .semibold)).monospacedDigit()
            }.foregroundStyle(standing.tone ?? CompanionTheme.secondary).fixedSize()
        }
    }

    /// What it is doing, what it said a moment ago, or why it is not at work.
    @ViewBuilder private var line: some View {
        switch lane.state {
        case .asks:
            if !docked, !lane.reason.isEmpty {
                Text(lane.asks).font(lane.asksCode ? .system(.caption, design: .monospaced) : .footnote).foregroundStyle(CompanionTheme.manual)
                    .lineLimit(2).multilineTextAlignment(.leading)
            }
        case .working: CompanionLaneNews(lane: lane, activity: activity, accent: brand.accent, scale: scale)
        case .failed, .waiting, .queued, .stopped:
            if !lane.reason.isEmpty {
                Text(ChatLaneRules.preview(lane.reason)).font(.footnote).foregroundStyle(lane.state == .failed ? CompanionTheme.yolo : CompanionTheme.secondary)
                    .lineLimit(lane.state == .failed ? 2 : 1).multilineTextAlignment(.leading)
            }
        case .done, .ready: EmptyView()
        }
    }

    private var spoken: String {
        let doing = lane.state == .working ? [activity?.verb ?? "Working", activity?.subject ?? ""].filter { !$0.isEmpty }.joined(separator: " ") : lane.asks
        return [lane.name, lane.rank.lead ? lane.rank.title : "", lane.state == .done ? "Done" : standing.words, lane.task?.title ?? "", doing,
                lane.todosTotal > 0 ? "\(lane.todosDone) of \(lane.todosTotal) to-dos done" : ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// Who is working for the lane above it. It has nothing to open.
    private var helper: some View {
        HStack(spacing: 8) {
            CompanionProviderMark(presentation: brand, size: 14 * scale)
            Text(lane.name).font(.footnote.weight(.medium)).fixedSize()
            Text(lane.task?.title ?? lane.model).font(.footnote).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
            Spacer(minLength: 6)
            if let started = lane.started { CompanionLaneClock(started: started) }
        }
        .padding(.leading, 30 * scale).padding(.horizontal, card ? 14 : 0).padding(.bottom, 12)
        .accessibilityElement(children: .ignore).accessibilityLabel([lane.name, lane.model, lane.task?.title ?? "", "Working"].filter { !$0.isEmpty }.joined(separator: ", "))
    }

    // MARK: Open

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            let about = [lane.identity, lane.queued > 0 ? "\(lane.queued) more queued" : "", lane.task?.from.isEmpty == false ? "from " + lane.task!.from : ""].filter { !$0.isEmpty }
            if !about.isEmpty { Text(about.joined(separator: " · ")).font(.caption).foregroundStyle(CompanionTheme.secondary) }
            if !lane.reason.isEmpty, !(docked && lane.state == .asks) {
                Text(lane.reason).font(lane.asksCode ? .system(.footnote, design: .monospaced) : .subheadline)
                    .foregroundStyle(lane.state == .failed ? CompanionTheme.yolo : CompanionTheme.secondary).lineLimit(12).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if lane.state == .working, !lane.speaking { CompanionLaneDoing(activity: activity, accent: brand.accent, scale: scale) }
            if let message = lane.message {
                CompanionReading(entry: message, streaming: lane.speaking)
            } else if lane.state != .ready, let load = actions.loadOlder {
                CompanionLaneButton("Load its last message", symbol: "arrow.up.circle", action: load)
            }
            if !lane.todos.isEmpty { todos }
            if !lane.fold.isEmpty { CompanionLaneTools(rows: lane.fold, accent: brand.accent, scale: scale) }
            buttons
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var todos: some View {
        let next = lane.todos.firstIndex { $0.status != .completed } ?? lane.todos.count, limit = 6
        let start = min(max(0, next - 1), max(0, lane.todos.count - limit))
        return VStack(alignment: .leading, spacing: 4) {
            ChatSharedTodoChecklist(items: allTodos ? lane.todos : Array(lane.todos[start...].prefix(limit)), scale: scale * 1.1, accent: brand.accent,
                                    ink: CompanionTheme.ink, secondary: CompanionTheme.secondary)
            if lane.todos.count > limit {
                Button(allTodos ? "Show less" : "Show all \(lane.todos.count)") { allTodos.toggle() }.buttonStyle(.plain)
                    .font(.footnote).foregroundStyle(CompanionTheme.secondary).padding(.vertical, 10).contentShape(Rectangle()).padding(.vertical, -6)
            }
        }
    }

    private var buttons: some View {
        // Side by side where they fit; larger text wraps them.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { controls }
            VStack(alignment: .leading, spacing: 0) { controls }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var controls: some View {
        if lane.memberID != nil { CompanionLaneButton("Message", symbol: "at") { actions.message(lane) }.accessibilityLabel("Message " + lane.name) }
        if lane.memberID != nil {
            if [.working, .waiting, .queued].contains(lane.state), let stop = actions.stop {
                CompanionLaneButton("Stop", symbol: "stop.fill") { stop(lane) }.accessibilityLabel("Stop " + lane.name)
            } else if [.done, .ready, .stopped, .failed].contains(lane.state), let start = actions.start {
                CompanionLaneButton(lane.state == .failed || lane.state == .stopped ? "Resume" : "Start", symbol: "play.fill") { start(lane) }
                    .accessibilityLabel((lane.state == .failed || lane.state == .stopped ? "Resume " : "Start ") + lane.name)
            }
        }
        if let row = lane.message?.id ?? lane.fold.last?.id {
            CompanionLaneButton("Transcript", symbol: "text.alignleft") { actions.show(row) }.accessibilityLabel("Show " + lane.name + " in the transcript")
        }
    }
}

/// The run's clock in a lane: only this label ticks.
struct CompanionLaneClock: View {
    var started: Double
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { tick in
            Text(ChatLaneRules.clock(tick.date.timeIntervalSince1970 - started)).font(.caption).monospacedDigit()
                .foregroundStyle(CompanionTheme.secondary).fixedSize()
        }
    }
}

/// A working lane's last line: its message while that is news, then what it
/// is doing.
private struct CompanionLaneNews: View {
    let lane: CompanionLane
    let activity: ChatActivityDescription?
    let accent: Color
    let scale: CGFloat
    /// When the message last grew, on this device's clock.
    @State private var heard: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { tick in
            if let message = lane.message, lane.speaking || news(message, at: tick.date) {
                Text(Self.inline(ChatLaneRules.preview(message.text))).font(.footnote).foregroundStyle(CompanionTheme.ink.opacity(0.85))
                    .lineLimit(2).multilineTextAlignment(.leading)
            } else { CompanionLaneDoing(activity: activity, accent: accent, scale: scale, still: true) }
        }
        .onChange(of: lane.message.map { $0.id + "/" + String($0.text.utf8.count) }) { _, _ in heard = Date() }
    }

    /// Emphasis and code as the transcript draws them; the rest as written.
    private static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
    private func news(_ message: RemoteEntry, at now: Date) -> Bool {
        now.timeIntervalSince1970 - max(heard?.timeIntervalSince1970 ?? 0, message.time ?? 0) < ChatLaneRules.messageHold
    }
}

private struct CompanionLaneDoing: View {
    let activity: ChatActivityDescription?
    let accent: Color
    let scale: CGFloat
    /// Closed lanes stand still. An endless sweep in each would keep a phone's
    /// screen at its full rate for as long as a Team works.
    var still = false
    private var verb: String { activity?.verb ?? "Working…" }
    private var live: Bool { activity?.live ?? true }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Group {
                if still { Text(verb).foregroundStyle(live ? accent : CompanionTheme.secondary) }
                else { ChatSharedShimmerText(text: verb, active: live, accent: accent, base: CompanionTheme.secondary) }
            }.font(.footnote.weight(.medium)).lineLimit(1).fixedSize()
            if let subject = activity?.subject, !subject.isEmpty {
                Text(subject).font(activity?.code == true ? .system(.caption, design: .monospaced) : .footnote).foregroundStyle(CompanionTheme.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
    }
}

/// The tools beside a lane's message: what they came to, then the newest.
private struct CompanionLaneTools: View {
    let rows: [RemoteEntry]
    let accent: Color
    let scale: CGFloat
    private static let shown = 4
    var body: some View {
        let items = rows.map(RemoteTranscriptItem.init)
        VStack(alignment: .leading, spacing: 6) {
            if items.count > Self.shown {
                Text(ChatToolFoldSummary.activity(items)).font(.footnote).foregroundStyle(CompanionTheme.secondary).lineLimit(2)
            }
            ForEach(items.suffix(Self.shown), id: \.id) { item in
                let step = ChatToolDisplay.describe(tool: item.tool, summary: item.summary ?? item.text, live: item.detail == "Running…")
                HStack(spacing: 7) {
                    ChatToolGlyph(name: ChatToolDisplay.glyph(item.tool), size: 14 * scale).foregroundStyle(item.isError ? CompanionTheme.yolo : accent)
                    Text(step.verb).font(.footnote.weight(.medium)).fixedSize()
                    Text(step.subject).font(step.code ? .system(.caption, design: .monospaced) : .footnote).foregroundStyle(CompanionTheme.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }.accessibilityElement(children: .combine)
            }
        }
    }
}
