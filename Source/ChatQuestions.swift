import SwiftUI

/// Drafts outlive lazy-row remounts and pane changes, and leave memory once settled.
@MainActor final class QuestionDrafts: ObservableObject {
    static let shared = QuestionDrafts()
    @Published var answers: [String: [String: [String]]] = [:]
    @Published var custom: Set<String> = []
    @Published var text: [String: String] = [:]

    // One thing a question asks, by the question's id: Code's stack, the
    // transcript's card and Lanes all answer through here, so a choice made
    // in one is already made in the others.
    func chosen(_ item: ChatQuestionRecord.Item, of question: String) -> [String] { answers[question]?[item.id] ?? [] }
    func choose(_ option: String, for item: ChatQuestionRecord.Item, of question: String) {
        var values = chosen(item, of: question)
        if !item.multiSelect { values = [option] }
        else if values.contains(option) { values.removeAll { $0 == option } } else { values.append(option) }
        answers[question, default: [:]][item.id] = values
    }
    /// Typing an answer instead of choosing one; the only way without options.
    func isWriting(_ item: ChatQuestionRecord.Item, of question: String) -> Bool {
        item.options.isEmpty || custom.contains(question + ":" + item.id)
    }
    func setWriting(_ writing: Bool, _ item: ChatQuestionRecord.Item, of question: String) {
        if writing { custom.insert(question + ":" + item.id) } else { custom.remove(question + ":" + item.id) }
        answers[question, default: [:]][item.id] = []
    }
    func written(_ item: ChatQuestionRecord.Item, of question: String) -> String { text[question + ":" + item.id] ?? "" }
    func write(_ value: String, for item: ChatQuestionRecord.Item, of question: String) {
        text[question + ":" + item.id] = value
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        answers[question, default: [:]][item.id] = trimmed.isEmpty ? [] : [trimmed]
    }
    /// Everything asked has an answer.
    func isComplete(_ question: ChatQuestionRecord) -> Bool {
        question.questions.allSatisfy { !chosen($0, of: question.id).isEmpty }
    }
    func clear(_ id: String) {
        answers.removeValue(forKey: id)
        custom = custom.filter { !$0.hasPrefix(id + ":") }
        text = text.filter { !$0.key.hasPrefix(id + ":") }
    }
}

/// Gives a scroll view the height of what it holds, up to a ceiling: a short
/// card stays short, a long one scrolls. A plain `frame(maxHeight:)` would
/// take the whole ceiling every time. Declared here, not with the other
/// docked chrome, because this file compiles alone in its test target.
struct ChatCappedHeight: Layout {
    var ceiling: CGFloat
    /// Takes less when it is offered less, so its scroll view gives way before
    /// whatever stands around it.
    var yields = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let scroll = subviews.first else { return .zero }
        let content = scroll.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? content.width, height: min(content.height, ceiling, yields ? proposal.height ?? .infinity : .infinity))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A question as the transcript keeps it: who asked, what was asked and what
/// was answered, in a card of its own. A question still waiting is drawn by
/// the pinned stack instead, from the same parts.
@MainActor struct ChatQuestionCard: View {
    let question: ChatQuestionRecord
    let accent: Color
    let enabled: Bool
    @Binding var expanded: Bool
    var answer: ([String: [String]], Bool) -> Void
    @Environment(\.chatTextStyle) private var textStyle
    private var pending: Bool { question.status == "pending" }

    /// "Answered: Yes; Later" or the closing status when nothing was sent.
    static func outcome(_ question: ChatQuestionRecord) -> String {
        let status = ChatQuestionAsker.status(question)
        guard question.status == "answered" else { return status }
        let values = question.questions.compactMap { question.answers[$0.id] }.flatMap { $0 }.filter { !$0.isEmpty }
        return values.isEmpty ? status : status + ": " + values.joined(separator: "; ")
    }

    var body: some View {
        if pending || expanded { card } else { compact }
    }

    private var compact: some View {
        let outcome = Self.outcome(question)
        return Button { expanded = true } label: {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "questionmark.bubble.fill").font(textStyle.system(11)).foregroundStyle(accent)
                Text(question.asker + " asked").font(textStyle.system(11.5, weight: .semibold)).foregroundStyle(HubTheme.Semantic.ink)
                Text("·").font(textStyle.system(11.5)).foregroundStyle(HubTheme.Semantic.secondaryInk)
                Text(outcome).font(textStyle.system(11.5)).foregroundStyle(HubTheme.Semantic.secondaryInk)
                    .lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.right").font(textStyle.system(8.5, weight: .semibold))
                    .foregroundStyle(HubTheme.Semantic.secondaryInk).accessibilityHidden(true)
            }
            .frame(maxWidth: 640, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(question.questions.map(\.question).joined(separator: "\n"))
        .accessibilityLabel(question.asker + " asked, " + outcome)
        .accessibilityValue("Collapsed")
        .accessibilityHint("Shows the question")
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: textStyle.scaled(12)) {
            if pending {
                ChatQuestionAsker(question: question, accent: accent)
            } else {
                Button { expanded = false } label: {
                    HStack(spacing: 6) {
                        ChatQuestionAsker(question: question, accent: accent)
                        Image(systemName: "chevron.down").font(textStyle.system(8.5, weight: .semibold))
                            .foregroundStyle(HubTheme.Semantic.secondaryInk).accessibilityHidden(true)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Collapse question").accessibilityValue("Expanded")
            }
            ChatQuestionItems(question: question, accent: accent)
            if pending { ChatQuestionActions(question: question, enabled: enabled, answer: answer) }
        }
        .padding(14).frame(maxWidth: 640, alignment: .leading)
        .hubCard(cornerRadius: HubTheme.Radius.panel, accent: accent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(question.asker + " question, " + (pending ? "pending" : ChatQuestionAsker.status(question)))
    }
}

/// Who asks, and where the question stands.
@MainActor private struct ChatQuestionAsker: View {
    let question: ChatQuestionRecord
    let accent: Color
    @Environment(\.chatTextStyle) private var textStyle

    static func status(_ question: ChatQuestionRecord) -> String {
        switch question.status {
        case "pending": return question.mode == "wait" ? "Waiting for you" : "Answer when ready"
        case "answered": return "Answered"
        case "dismissed": return "Dismissed · no answer sent"
        default: return "Cancelled · no answer sent"
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "questionmark.bubble.fill").font(textStyle.system(11.5)).foregroundStyle(accent)
            Text(question.asker + (question.status == "pending" ? " asks" : " asked"))
                .font(textStyle.system(12.5, weight: .semibold)).foregroundStyle(HubTheme.Semantic.ink)
            Text(Self.status(question)).font(textStyle.system(11)).foregroundStyle(HubTheme.Semantic.secondaryInk)
        }
        .lineLimit(1)
    }
}

/// Each thing a question asks: its options as selectable rows while it
/// waits, the answer that was sent once it has one.
@MainActor private struct ChatQuestionItems: View {
    let question: ChatQuestionRecord
    let accent: Color
    @ObservedObject private var drafts = QuestionDrafts.shared
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        VStack(alignment: .leading, spacing: textStyle.scaled(14)) {
            ForEach(question.questions) { item in
                VStack(alignment: .leading, spacing: textStyle.scaled(6)) {
                    if !item.header.isEmpty { Text(item.header).font(textStyle.system(10.5, weight: .semibold)).foregroundStyle(accent) }
                    Text(item.question).font(textStyle.system(13)).foregroundStyle(HubTheme.Semantic.ink)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if question.status == "pending" { controls(item) }
                    else if let values = question.answers[item.id], !values.isEmpty {
                        Label(values.joined(separator: "; "), systemImage: "checkmark")
                            .font(textStyle.system(12, weight: .medium)).foregroundStyle(accent).textSelection(.enabled)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: question.status) { _, status in if status != "pending" { drafts.clear(question.id) } }
    }

    @ViewBuilder private func controls(_ item: ChatQuestionRecord.Item) -> some View {
        if !drafts.isWriting(item, of: question.id) {
            VStack(spacing: 2) {
                ForEach(item.options) { option in
                    ChatQuestionOption(option: option, multiSelect: item.multiSelect,
                                       selected: drafts.chosen(item, of: question.id).contains(option.label), accent: accent) {
                        drafts.choose(option.label, for: item, of: question.id)
                    }
                }
            }
            Button("Other…") { drafts.setWriting(true, item, of: question.id) }
                .buttonStyle(.plain).font(textStyle.system(11.5)).foregroundStyle(accent).padding(.leading, 10)
        } else {
            TextField("Your answer…", text: Binding(get: { drafts.written(item, of: question.id) },
                                                    set: { drafts.write($0, for: item, of: question.id) }), axis: .vertical).lineLimit(2...6).textFieldStyle(.plain).font(textStyle.system(12.5))
                .padding(10).background(HubTheme.Semantic.raisedSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityLabel("Your answer to " + item.question)
            if !item.options.isEmpty {
                Button("Back to options") { drafts.setWriting(false, item, of: question.id) }
                    .buttonStyle(.plain).font(textStyle.system(11.5)).foregroundStyle(HubTheme.Semantic.secondaryInk).padding(.leading, 10)
            }
        }
    }
}

/// One answer on offer: a radio or checkbox glyph, the label and what it
/// means underneath. The whole row is the target; the chosen one takes the
/// asker's accent.
@MainActor private struct ChatQuestionOption: View {
    let option: ChatQuestionRecord.Option
    let multiSelect: Bool
    let selected: Bool
    let accent: Color
    var choose: () -> Void
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: multiSelect ? (selected ? "checkmark.square.fill" : "square") : (selected ? "largecircle.fill.circle" : "circle"))
                    .font(textStyle.system(12)).foregroundStyle(selected ? accent : HubTheme.Semantic.secondaryInk)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label).font(textStyle.system(12.5, weight: .medium)).foregroundStyle(HubTheme.Semantic.ink)
                    if !option.description.isEmpty {
                        Text(option.description).font(textStyle.system(11.5)).foregroundStyle(HubTheme.Semantic.secondaryInk)
                    }
                }
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? accent.opacity(0.12) : hovering ? HubTheme.Semantic.raisedSurface : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .accessibilityLabel(option.label + (selected ? ", selected" : ""))
    }
}

/// Dismiss, or send what has been chosen once every item has an answer.
@MainActor private struct ChatQuestionActions: View {
    let question: ChatQuestionRecord
    let enabled: Bool
    var answer: ([String: [String]], Bool) -> Void
    @ObservedObject private var drafts = QuestionDrafts.shared
    private var complete: Bool { drafts.isComplete(question) }
    var body: some View {
        HStack {
            Button("Dismiss") { answer([:], true) }
                .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(HubTheme.Semantic.secondaryInk)
            Spacer()
            Button("Send answer") { answer(drafts.answers[question.id] ?? [:], false) }
                .buttonStyle(ChatButtonStyle(primary: true)).disabled(!complete)
        }
        .disabled(!enabled)
    }
}

// MARK: - Pinned question stack

/// A question still waiting for an answer, read from the transcript row that
/// carries it. The row stays the record; this is the working copy the stack
/// shows above the composer.
struct ChatPendingQuestion: Identifiable, Equatable {
    /// The question's own id: what an answer is delivered against.
    var id: String { record.id }
    /// The transcript row the question was asked in.
    var entryID: String
    /// The team member or model that asked.
    var asker: String
    /// The route the asker runs on, for its accent.
    var route: String
    /// The team member that asked, when a Team member did.
    var memberID: String?
    /// The record: the options, the mode and the status.
    var record: ChatQuestionRecord

    init(entryID: String, route: String, memberID: String? = nil, record: ChatQuestionRecord) {
        self.entryID = entryID
        self.route = route
        self.memberID = memberID
        self.record = record
        self.asker = record.asker
    }

    /// Identity is the question, not the row it happens to sit in.
    static func == (lhs: ChatPendingQuestion, rhs: ChatPendingQuestion) -> Bool {
        lhs.id == rhs.id && lhs.entryID == rhs.entryID
    }

    /// How many things this card asks.
    var itemCount: Int { record.questions.count }
    /// "1 question" / "2 questions".
    var itemLabel: String { itemCount == 1 ? "1 question" : "\(itemCount) questions" }
    /// An async question is answered while the agent keeps working.
    var isAsync: Bool { record.mode == "async" }
}

/// The stack's memory: which question is on top, and the list it was on, so a
/// card that has just been answered hands over to the question that took its
/// place instead of jumping back to the oldest.
struct ChatQuestionQueue: Equatable {
    /// The question on top, by id.
    private(set) var visibleID: String?
    /// The pending list as it was last read, for handing over.
    private(set) var previous: [ChatPendingQuestion] = []

    init(visibleID: String? = nil, previous: [ChatPendingQuestion] = []) {
        self.visibleID = visibleID
        self.previous = previous
    }

    /// Fold a fresh list of pending questions in: the card on top stays while
    /// it is still open, and the question that replaced it takes over when it
    /// has just been answered or dismissed.
    mutating func update(_ next: [ChatPendingQuestion]) {
        visibleID = Self.resolve(shown: visibleID, previous: previous, pending: next)?.id
        previous = next
    }

    /// The card to show for `pending`, given the card that was showing.
    static func resolve(shown: String?, previous: [ChatPendingQuestion],
                        pending: [ChatPendingQuestion]) -> ChatPendingQuestion? {
        guard !pending.isEmpty else { return nil }
        if let shown, let match = pending.first(where: { $0.id == shown }) { return match }
        if let shown, let index = previous.firstIndex(where: { $0.id == shown }) {
            return pending[min(index, pending.count - 1)]
        }
        return pending.first
    }

    /// The card on top of `pending`.
    func visible(in pending: [ChatPendingQuestion]) -> ChatPendingQuestion? {
        Self.resolve(shown: visibleID, previous: previous, pending: pending)
    }

    /// Show one question of the queue.
    mutating func select(_ id: String, in pending: [ChatPendingQuestion]) {
        guard pending.contains(where: { $0.id == id }) else { return }
        visibleID = id
    }

    /// Move along the queue, and stay put at either end.
    mutating func step(_ delta: Int, in pending: [ChatPendingQuestion]) {
        guard let card = visible(in: pending),
              let index = pending.firstIndex(where: { $0.id == card.id }) else { return }
        let target = index + delta
        guard pending.indices.contains(target) else { return }
        visibleID = pending[target].id
    }

    /// "2 of 3", for the queue header.
    static func position(index: Int, count: Int) -> String {
        count == 0 ? "" : "\(min(max(index, 0), count - 1) + 1) of \(count)"
    }
}

/// The pending questions, pinned above the composer: one card at a time with
/// the rest of the queue behind it. A question asked in the middle of a long
/// transcript no longer scrolls out of reach, and only one active card is on
/// screen at a time. Every question keeps its transcript row, which becomes
/// the record once it is answered.
@MainActor struct ChatPinnedQuestionStack: View {
    /// A card can bundle several questions and their options. Capping what
    /// scrolls keeps the composer and the transcript where they are, rather
    /// than letting one long card push the composer off the pane; the header
    /// and the buttons stay in view above and below it.
    static let maxCardHeight: CGFloat = 220

    /// The questions still waiting, oldest first.
    let questions: [ChatPendingQuestion]
    /// The accent of the asker, for the card and the queue header.
    let accent: (ChatPendingQuestion) -> Color
    /// Whether an answer can be sent right now.
    let enabled: Bool
    /// The question, the answers per question id, and whether the card was
    /// dismissed rather than answered.
    let onAnswer: (ChatPendingQuestion, [String: [String]], Bool) -> Void

    @State private var queue = ChatQuestionQueue()
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        Group {
            if let card = queue.visible(in: questions) {
                VStack(alignment: .leading, spacing: textStyle.scaled(10)) {
                    header(card)
                    if otherAskers.isEmpty == false {
                        Text("Also waiting: " + otherAskers.joined(separator: ", "))
                            .font(textStyle.system(11)).foregroundStyle(HubTheme.Semantic.secondaryInk)
                    }
                    ChatCappedHeight(ceiling: Self.maxCardHeight) {
                        ScrollView { ChatQuestionItems(question: card.record, accent: accent(card)) }
                            .scrollBounceBehavior(.basedOnSize)
                    }
                    ChatQuestionActions(question: card.record, enabled: enabled) { answers, dismiss in
                        onAnswer(card, answers, dismiss)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .chatDockedCard()
                .padding(.bottom, 8)
            }
        }
        .onChange(of: questions.map(\.id)) { _, _ in
            // A question that has left the queue has been answered or
            // dismissed: its draft goes with it, so the next answer does not
            // start from the last one.
            for gone in queue.previous where questions.contains(where: { $0.id == gone.id }) == false {
                QuestionDrafts.shared.clear(gone.id)
            }
            queue.update(questions)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pending question")
    }

    /// The card's head: who asks and how it waits, then, when more than one
    /// question is waiting, which one is on top and the controls to walk
    /// through the rest.
    private func header(_ card: ChatPendingQuestion) -> some View {
        HStack(spacing: 8) {
            ChatQuestionAsker(question: card.record, accent: accent(card))
            Spacer(minLength: 8)
            if questions.count > 1 {
                Text(position)
                    .font(textStyle.system(11)).foregroundStyle(HubTheme.Semantic.secondaryInk)
                    .accessibilityLabel("Pending questions: " + position)
                Button { queue.step(-1, in: questions) } label: {
                    Image(systemName: "chevron.left").font(textStyle.system(10, weight: .semibold))
                        .frame(width: textStyle.scaled(18), height: textStyle.scaled(18)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(HubTheme.Semantic.secondaryInk)
                .disabled(canStep(-1) == false).help("Previous question").accessibilityLabel("Previous question")
                Button { queue.step(1, in: questions) } label: {
                    Image(systemName: "chevron.right").font(textStyle.system(10, weight: .semibold))
                        .frame(width: textStyle.scaled(18), height: textStyle.scaled(18)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(HubTheme.Semantic.secondaryInk)
                .disabled(canStep(1) == false).help("Next question").accessibilityLabel("Next question")
            }
        }
    }

    /// The other askers still waiting, so a Team's questions read as a queue
    /// rather than as one card at a time.
    private var otherAskers: [String] {
        guard let card = queue.visible(in: questions) else { return [] }
        var names: [String] = []
        for question in questions where question.id != card.id {
            if question.asker.isEmpty == false, names.contains(question.asker) == false {
                names.append(question.asker)
            }
        }
        return names
    }

    /// Where the card on top sits in the queue.
    private var visibleIndex: Int? {
        queue.visible(in: questions).flatMap { card in questions.firstIndex { $0.id == card.id } }
    }

    /// "2 of 3".
    private var position: String {
        ChatQuestionQueue.position(index: visibleIndex ?? 0, count: questions.count)
    }

    /// Whether a question sits one step away in the queue.
    private func canStep(_ delta: Int) -> Bool {
        guard let index = visibleIndex else { return false }
        return questions.indices.contains(index + delta)
    }
}

/// The pinned stack for a chat: it reads the pending questions from the
/// model, answers through the model, and takes the accent from the asker's
/// route. The window docks it above the composer, under the activity strip.
@MainActor struct ChatPinnedQuestions: View {
    @ObservedObject var model: ChatModel

    var body: some View {
        ChatPinnedQuestionStack(
            questions: model.pendingQuestions(),
            accent: { model.accent(for: $0.route) },
            enabled: model.connected,
            onAnswer: { card, answers, dismiss in
                model.answerQuestion(card.record, answers: answers, dismiss: dismiss)
            }
        )
    }
}

extension ChatModel {
    /// The questions still waiting for an answer, in the order they were
    /// asked. The transcript keeps every question as a record; this is the
    /// working queue the stack above the composer shows.
    func pendingQuestions() -> [ChatPendingQuestion] {
        entries.compactMap { entry in
            guard entry.kind == "question", let record = entry.question, record.status == "pending" else { return nil }
            return ChatPendingQuestion(entryID: entry.id, route: entry.route, memberID: entry.memberID, record: record)
        }
    }
}
