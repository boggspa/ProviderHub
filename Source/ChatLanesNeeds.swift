import SwiftUI

// What waits on the user, stacked against the top of Lanes' composer: one
// open card nearest it, everything else a line above. A question, an approval
// and a failure hold somebody up; a finished run's answer and a finished task
// are there to be read and cleared. ChatLanes.needs decides the order.

private typealias Semantic = HubTheme.Semantic

/// What the user has opened, cleared or put away in one chat.
@MainActor final class ChatLanesMemory: ObservableObject {
    @Published var dismissed: Set<String> = []
    /// The need opened by hand; nil leaves the most pressing one open.
    @Published var opened: String?
    /// Lanes taken to one row by hand, or back from it. The pane's height
    /// decides for the rest.
    @Published var folded: [String: Bool] = [:]
}

/// Each chat's, for as long as the window lives, whichever pane it is in.
@MainActor final class ChatLanesMemories: ObservableObject {
    private var chats: [String: ChatLanesMemory] = [:]
    subscript(chat: String?) -> ChatLanesMemory {
        let chat = chat ?? ""
        if let memory = chats[chat] { return memory }
        let memory = ChatLanesMemory()
        chats[chat] = memory
        return memory
    }
}

/// What a card asks of the part around it.
struct ChatLaneNeedActions {
    var answer: (ChatPendingQuestion, [String: [String]], Bool) -> Void = { _, _, _ in }
    var decide: (ChatApproval, Bool) -> Void = { _, _ in }
    /// Writes to a lane from the composer.
    var reply: (ChatLane) -> Void = { _ in }
    /// Starts a stopped lane again; nil while the Host would refuse it.
    var resume: ((ChatLane) -> Void)?
    /// A failed lane's task, to another lane.
    var give: (String, ChatLane) -> Void = { _, _ in }
    var openInCode: () -> Void = {}
    var review: () -> Void = {}
}

/// A card's quiet actions: plain words, on a target as tall as the buttons
/// they stand beside.
private struct ChatLaneQuietButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
            .opacity(configuration.isPressed ? 0.6 : 1).frame(minHeight: 26).contentShape(Rectangle())
    }
}

struct ChatLanesNeeds: View {
    let model: ChatModel
    let needs: [ChatLaneNeed]
    let lanes: [ChatLane]
    let width: CGFloat
    @ObservedObject var memory: ChatLanesMemory
    var actions = ChatLaneNeedActions()
    /// Lines above the open card before the rest are only counted.
    static let lines = 3
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let open = needs.first { $0.id == memory.opened && $0.opens } ?? needs.first(where: \.opens)
        // Most pressing nearest the card, so the eye goes up from it.
        let rest = needs.filter { $0.id != open?.id }
        // Where the pane has not the room for it all, the lines over the card
        // give way first, a whole one at a time, then the words inside it: its
        // name, the action it asks about and its answers are never apart.
        VStack(spacing: 0) {
            if !rest.isEmpty {
                ViewThatFits(in: .vertical) {
                    ForEach((0...Self.lines).reversed(), id: \.self) { lines(rest, showing: $0) }
                    Color.clear.frame(height: 0)
                }
            }
            // One view whatever its room, so what is open or half typed in it stays so.
            if let open { card(open).layoutPriority(1) }
        }
        .frame(width: width)
        .padding(.top, 6).padding(.bottom, 10)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: needs.map(\.id))
        .accessibilityElement(children: .contain).accessibilityLabel("Needs you")
    }

    private func lines(_ rest: [ChatLaneNeed], showing count: Int) -> some View {
        VStack(spacing: 6) {
            if rest.count > count { more(Array(rest.dropFirst(count))) }
            ForEach(rest.prefix(count).reversed()) { line($0) }
        }
        .padding(.bottom, 6)
    }

    // MARK: Lines

    private func more(_ rest: [ChatLaneNeed]) -> some View {
        let clearable = rest.filter { !$0.blocks }
        return HStack(spacing: 8) {
            Text("\(rest.count) more").font(textStyle.system(11)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
            if !clearable.isEmpty {
                Button("Clear") { memory.dismissed.formUnion(clearable.map(\.id)) }.buttonStyle(.plain)
                    .font(textStyle.system(11, weight: .medium)).foregroundStyle(Semantic.secondaryInk).help("Clear the finished ones")
            }
        }
    }

    private func line(_ need: ChatLaneNeed) -> some View {
        let words = words(need, open: false)
        return HStack(spacing: 4) {
            if need.opens {
                Button { memory.opened = need.id } label: { header(need, words).contentShape(Rectangle()) }.buttonStyle(.plain)
            } else { header(need, words) }
            if !need.blocks {
                Button { memory.dismissed.insert(need.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).modifier(ChatHoverFill()).help("Dismiss").accessibilityLabel("Dismiss")
            }
        }
        .padding(.leading, textStyle.scaled(12)).padding(.trailing, need.blocks ? textStyle.scaled(12) : 6)
        .frame(minHeight: textStyle.scaled(32))
        .modifier(ChatLaneSurface(rim: need.blocks ? words.tone.opacity(0.38) : Semantic.composerRim))
        .transition(.opacity)
    }

    private struct Words { var glyph: String; var tone: Color; var lane: ChatLane?; var route = ""; var who: String; var what: String; var code = false }

    private func words(_ need: ChatLaneNeed, open: Bool) -> Words {
        switch need.kind {
        case .question(let question):
            return Words(glyph: "questionmark.bubble.fill", tone: Semantic.approvalManual, lane: lane(question.memberID), route: question.route, who: question.asker + " asks",
                         what: open ? question.isAsync ? "Answer when ready" : "Waiting for you" : question.record.questions.first?.question ?? "")
        case .approval(let approval):
            let lane = lane(approval.memberID), name = approval.memberName ?? lane?.name ?? ""
            return Words(glyph: "hand.raised.fill", tone: Semantic.approvalManual, lane: lane, who: name.isEmpty ? "Approval needed" : name,
                         what: open ? approval.heading : ChatLanes.oneLine(approval.command), code: !open)
        case .input(let lane):
            return Words(glyph: "hand.raised.fill", tone: Semantic.approvalManual, lane: lane, who: lane.name + " needs your reply", what: lane.task?.title ?? "")
        case .failure(let lane):
            return Words(glyph: "exclamationmark.triangle.fill", tone: Semantic.approvalYolo, lane: lane, who: lane.name + " stopped", what: lane.task?.title ?? "")
        case .answer(let entry, let run):
            let lane = lane(entry.memberID), name = lane?.name ?? model.label(for: entry.route), took = run.seconds.flatMap { $0 < 1 ? nil : ChatLane.span($0) }
            if run.stopped {
                return Words(glyph: "stop.circle.fill", tone: Semantic.secondaryInk, lane: lane, route: entry.route, who: name + " was stopped", what: took.map { "after " + $0 } ?? "")
            }
            return Words(glyph: "checkmark.circle.fill", tone: ChatSharedPatchText.added, lane: lane, route: entry.route, who: name + " finished", what: took.map { "in " + $0 } ?? "")
        case .task(let task, let lane):
            return Words(glyph: "checkmark.circle.fill", tone: ChatSharedPatchText.added, lane: lane, who: lane.map { $0.name + " finished" } ?? "Finished", what: task.title)
        }
    }

    private func lane(_ member: String?) -> ChatLane? { lanes.first { $0.parent == nil && $0.memberID == member } }
    private func route(_ words: Words) -> ChatRoute? {
        model.models.first { $0.id == words.lane?.choice } ?? model.route(named: words.lane?.route ?? words.route)
    }

    private func header(_ need: ChatLaneNeed, _ words: Words) -> some View {
        HStack(spacing: textStyle.scaled(7)) {
            Image(systemName: words.glyph).font(textStyle.system(11.5)).foregroundStyle(words.tone)
            if let presentation = route(words)?.presentation { ChatProviderIcon(presentation: presentation, size: textStyle.scaled(15)) }
            Text(words.who).font(textStyle.system(12.5, weight: .semibold)).foregroundStyle(Semantic.ink).fixedSize()
            Text(words.what).font(textStyle.system(words.code ? 11 : 12, design: words.code ? .monospaced : .default))
                .foregroundStyle(Semantic.secondaryInk).truncationMode(.tail)
            Spacer(minLength: textStyle.scaled(10))
            if let time = need.time {
                TimelineView(.everyMinute) { tick in
                    Text(ChatRailTime.short(Date(timeIntervalSince1970: time), now: tick.date)).font(textStyle.system(11)).monospacedDigit()
                        .foregroundStyle(Semantic.secondaryInk.opacity(0.7)).fixedSize()
                }
            }
        }
        .lineLimit(1)
    }

    // MARK: The open card

    private func card(_ need: ChatLaneNeed) -> some View {
        let words = words(need, open: true), accent = route(words)?.accent ?? words.tone
        return VStack(alignment: .leading, spacing: textStyle.scaled(10)) {
            header(need, words)
            switch need.kind {
            case .question(let question):
                ChatLaneQuestion(question: question, accent: accent, width: width - textStyle.scaled(28), enabled: model.connected) { answers, dismiss in
                    actions.answer(question, answers, dismiss)
                }
            case .approval(let approval): ChatLaneApproval(approval: approval, keys: model.hasPaneFocus) { actions.decide(approval, $0) }
            case .input(let lane): input(lane, accent)
            case .failure(let lane): failure(need, lane)
            case .answer(let entry, let run): answer(need, entry, run, accent)
            case .task: EmptyView()
            }
        }
        .padding(textStyle.scaled(14))
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(ChatLaneSurface(rim: need.blocks ? words.tone.opacity(0.62) : Semantic.composerRim, radius: HubTheme.Radius.panel, lifted: true))
        .accessibilityElement(children: .contain).accessibilityLabel(words.who)
        .transition(.opacity)
    }

    @ViewBuilder private func input(_ lane: ChatLane, _ accent: Color) -> some View {
        if let message = lane.message { reading(message, accent) }
        HStack {
            Spacer()
            Button("Reply") { actions.reply(lane) }.buttonStyle(ChatButtonStyle(primary: true)).help("Write to \(lane.name) in the composer")
        }
    }

    /// Why it stopped, who could take the task over, and starting it again.
    @ViewBuilder private func failure(_ need: ChatLaneNeed, _ lane: ChatLane) -> some View {
        ChatLaneWords {
            Text(lane.reason.isEmpty ? "It stopped without saying why. Its rows in Code have the details." : lane.reason)
                .font(textStyle.system(13)).foregroundStyle(Semantic.ink).lineLimit(6).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        ViewThatFits(in: .horizontal) {
            failureActions(need, lane, named: true)
            failureActions(need, lane, named: false)
        }
    }

    /// The lanes that could take it are named beside each other, or in a menu
    /// where the pane is too narrow for that.
    private func failureActions(_ need: ChatLaneNeed, _ lane: ChatLane, named: Bool) -> some View {
        HStack(spacing: 8) {
            Button("Dismiss") { memory.dismissed.insert(need.id) }.buttonStyle(ChatLaneQuietButton())
            let others = takers(of: lane)
            if let task = lane.task?.id, !others.isEmpty {
                if named {
                    Text("Give the task to").font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk).padding(.leading, 8).fixedSize()
                    ForEach(others) { other in
                        Button { actions.give(task, other) } label: {
                            HStack(spacing: 5) {
                                ChatProviderIcon(presentation: model.models.first { $0.id == other.choice }?.presentation, size: 13)
                                Text(other.name)
                            }
                        }
                        .buttonStyle(ChatButtonStyle())
                    }
                } else {
                    Menu {
                        ForEach(others) { other in Button(other.name) { actions.give(task, other) } }
                    } label: {
                        HStack(spacing: 5) { Text("Give to"); Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)) }
                    }
                    .menuStyle(.button).buttonStyle(ChatButtonStyle()).menuIndicator(.hidden).fixedSize()
                    .help("Give the task to another lane")
                }
            }
            Spacer(minLength: 8)
            Button("Open in Code", action: actions.openInCode).buttonStyle(ChatLaneQuietButton())
            if let resume = actions.resume {
                Button(lane.memberID == nil ? "Try again" : "Resume") { resume(lane) }.buttonStyle(ChatButtonStyle(primary: true))
                    .help(lane.memberID == nil ? "Send the last message again" : "Start \(lane.name) where it stopped")
            }
        }
        .lineLimit(1)
    }

    /// Up to three lanes that could take it: the free ones first.
    private func takers(of lane: ChatLane) -> [ChatLane] {
        let able = lanes.filter { $0.memberID != nil && $0.id != lane.id && $0.state != .failed && !$0.rank.lead }
        return Array((able.filter { !$0.active } + able.filter(\.active)).prefix(3))
    }

    @ViewBuilder private func answer(_ need: ChatLaneNeed, _ entry: ChatEntry, _ run: ChatLaneRun, _ accent: Color) -> some View {
        reading(entry, accent)
        HStack(spacing: 8) {
            Button("Dismiss") { memory.dismissed.insert(need.id) }.buttonStyle(ChatLaneQuietButton())
            if run.files > 0 {
                Button(action: actions.review) {
                    HStack(spacing: 6) {
                        Text(run.files == 1 ? "1 file" : "\(run.files) files").font(.system(size: 11.5))
                        ChatPatchStatsLabel(stats: ChatPatchStats(added: run.added, removed: run.removed), size: 11)
                    }
                }
                .buttonStyle(ChatLaneQuietButton()).padding(.leading, 8).help("Review the changes in Code")
            }
            Spacer(minLength: 8)
            Button("Open in Code", action: actions.openInCode).buttonStyle(ChatButtonStyle())
        }
    }

    /// A reply in full, in the transcript's own type, scrolling past a dozen lines.
    private func reading(_ entry: ChatEntry, _ accent: Color) -> some View {
        ChatLaneWords(ceiling: textStyle.scaled(230)) { AssistantRow(entry: entry, accent: accent, streaming: false) }
    }
}

/// What a card says, between its name and its answers: as tall as it is, up
/// to the ceiling, and scrolling in less where the pane is short of room.
private struct ChatLaneWords<Content: View>: View {
    var ceiling = CGFloat.infinity
    @ViewBuilder var content: () -> Content
    var body: some View {
        ChatCappedHeight(ceiling: ceiling, yields: true) {
            ScrollView(.vertical) { content() }.scrollBounceBehavior(.basedOnSize)
        }
    }
}

// MARK: - A question

/// A question with its options side by side, each with what it means. The
/// draft is the one Code's cards keep.
private struct ChatLaneQuestion: View {
    let question: ChatPendingQuestion
    let accent: Color
    let width: CGFloat
    let enabled: Bool
    var answer: ([String: [String]], Bool) -> Void
    @ObservedObject private var drafts = QuestionDrafts.shared
    @Environment(\.chatTextStyle) private var textStyle
    private static let gap: CGFloat = 6

    var body: some View {
        let items = question.record.questions
        ChatLaneWords {
            VStack(alignment: .leading, spacing: textStyle.scaled(10)) {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: textStyle.scaled(8)) {
                        if !item.header.isEmpty, items.count > 1 {
                            Text(item.header).font(textStyle.system(10.5, weight: .semibold)).foregroundStyle(accent)
                        }
                        Text(item.question).font(textStyle.system(13)).foregroundStyle(Semantic.ink).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        if drafts.isWriting(item, of: question.id) { field(item) } else { options(item) }
                        if items.count > 1, !item.options.isEmpty { other(item) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        HStack(spacing: 16) {
            Button("Dismiss") { answer([:], true) }.buttonStyle(ChatLaneQuietButton())
            if items.count == 1, let item = items.first, !item.options.isEmpty { other(item) }
            Spacer()
            Button("Send answer") { answer(drafts.answers[question.id] ?? [:], false) }
                .buttonStyle(ChatButtonStyle(primary: true)).disabled(!drafts.isComplete(question.record))
        }
        .disabled(!enabled)
    }

    private func other(_ item: ChatQuestionRecord.Item) -> some View {
        let writing = drafts.isWriting(item, of: question.id)
        return Button(writing ? "Back to options" : "Other…") { drafts.setWriting(!writing, item, of: question.id) }.buttonStyle(ChatLaneQuietButton())
    }

    private func field(_ item: ChatQuestionRecord.Item) -> some View {
        TextField("Your answer…", text: Binding(get: { drafts.written(item, of: question.id) },
                                                set: { drafts.write($0, for: item, of: question.id) }), axis: .vertical)
            .lineLimit(2...6).textFieldStyle(.plain).font(textStyle.system(12.5)).padding(10)
            .background(Semantic.raisedSurface, in: RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous))
            .accessibilityLabel("Your answer to " + item.question)
    }

    /// Even rows of options as wide as they read well: three across for
    /// three, two by two for four, a list where there is no room.
    static func columns(_ count: Int, width: CGFloat, least: CGFloat) -> Int {
        let fit = max(1, Int((width + gap) / (least + gap)))
        guard count > fit else { return max(1, count) }
        return count % fit == 1 && fit > 2 ? fit - 1 : fit
    }

    private func options(_ item: ChatQuestionRecord.Item) -> some View {
        let columns = Self.columns(item.options.count, width: width, least: textStyle.scaled(190))
        let rows = stride(from: 0, to: item.options.count, by: columns).map { Array(item.options[$0..<min($0 + columns, item.options.count)]) }
        return VStack(spacing: Self.gap) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: Self.gap) {
                    ForEach(row) { option in
                        ChatLaneOption(option: option, multiSelect: item.multiSelect, accent: accent,
                                       selected: drafts.chosen(item, of: question.id).contains(option.label)) {
                            drafts.choose(option.label, for: item, of: question.id)
                        }
                    }
                    ForEach(row.count..<columns, id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                }
                // One height across the row, whatever each option says.
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct ChatLaneOption: View {
    let option: ChatQuestionRecord.Option
    let multiSelect: Bool
    let accent: Color
    let selected: Bool
    var choose: () -> Void
    @State private var hovering = false
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
        Button(action: choose) {
            HStack(alignment: .firstTextBaseline, spacing: textStyle.scaled(8)) {
                Image(systemName: multiSelect ? (selected ? "checkmark.square.fill" : "square") : (selected ? "largecircle.fill.circle" : "circle"))
                    .font(textStyle.system(11.5)).foregroundStyle(selected ? accent : Semantic.secondaryInk)
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.label).font(textStyle.system(12.5, weight: .medium)).foregroundStyle(Semantic.ink)
                    if !option.description.isEmpty {
                        Text(option.description).font(textStyle.system(11.5)).foregroundStyle(Semantic.secondaryInk)
                    }
                }
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, textStyle.scaled(10)).padding(.vertical, textStyle.scaled(8))
            .frame(maxHeight: .infinity, alignment: .top)
            .background {
                shape.fill(selected ? accent.opacity(0.20) : Semantic.raisedSurface)
                if hovering, !selected { shape.fill(Semantic.raisedSurface) }
            }
            .overlay { if selected { shape.strokeBorder(accent.opacity(0.7), lineWidth: 1) } }
            .contentShape(shape)
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .accessibilityLabel(option.label + (selected ? ", selected" : "")).accessibilityHint(option.description)
    }
}

// MARK: - An approval

/// The action as the tool states it, its details, and the same two answers
/// and keys as Code's docked card.
private struct ChatLaneApproval: View {
    let approval: ChatApproval
    /// This chat has the keyboard, so ⌘D and ⌘Y are its own.
    let keys: Bool
    var decide: (Bool) -> Void
    @State private var details = false
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        well(ceiling: 106) {
            Text(approval.command).font(textStyle.system(11.5, design: .monospaced)).foregroundStyle(Semantic.ink).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 8)
        }
        // Its details scroll in what the action itself leaves them.
        .layoutPriority(1)
        if details, let detail = approval.detail {
            well(ceiling: 180) { PatchText(text: detail, gutter: 8).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading) }
        }
        HStack(spacing: 8) {
            if approval.detail?.isEmpty == false {
                Button(details ? "Hide details" : "Show details") { details.toggle() }.buttonStyle(ChatLaneQuietButton())
            }
            Spacer()
            answer("Deny", "⌘D", primary: false) { decide(false) }.keyboardShortcut(keys ? KeyboardShortcut("d", modifiers: .command) : nil)
            answer("Allow once", "⌘Y", primary: true) { decide(true) }.keyboardShortcut(keys ? KeyboardShortcut("y", modifiers: .command) : nil)
        }
    }

    private func answer(_ title: String, _ key: String, primary: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { HStack(spacing: 6) { Text(title); Text(key).opacity(0.55) } }
            .buttonStyle(ChatButtonStyle(primary: primary)).accessibilityLabel(title)
    }

    private func well<Content: View>(ceiling: CGFloat, @ViewBuilder _ content: @escaping () -> Content) -> some View {
        ChatLaneWords(ceiling: textStyle.scaled(ceiling), content: content)
            .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.raisedSurface))
            .clipShape(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous))
    }
}
