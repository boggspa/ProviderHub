import SwiftUI

@MainActor private final class CompanionQuestionDrafts: ObservableObject {
    static let shared = CompanionQuestionDrafts()
    @Published var answers: [String: [String: [String]]] = [:]
    @Published var custom: Set<String> = []
    @Published var text: [String: String] = [:]
    func clear(_ id: String) {
        answers.removeValue(forKey: id)
        custom = custom.filter { !$0.hasPrefix(id + ":") }
        text = text.filter { !$0.key.hasPrefix(id + ":") }
    }
}

/// A question where it was asked in the transcript. While it is open it is
/// answered above the composer (CompanionNeeds), where it cannot scroll away,
/// so here it says only what was asked.
@MainActor struct CompanionQuestionCard: View {
    let question: RemoteQuestion
    let accent: Color
    private var pending: Bool { question.status == "pending" }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "questionmark.bubble").foregroundStyle(accent)
                Text(question.asker + (pending ? " asks" : " asked")).font(.caption.weight(.semibold))
                Spacer(minLength: 8)
                Text(pending ? "Answer below" :
                        question.status == "answered" ? "Answered" : question.status == "dismissed" ? "Dismissed · no answer sent" : "Cancelled · no answer sent")
                    .font(.caption2).foregroundStyle(CompanionTheme.secondary)
            }
            ForEach(question.questions) { item in
                VStack(alignment: .leading, spacing: 8) {
                    if !item.header.isEmpty { Text(item.header).font(.caption2.weight(.semibold)).foregroundStyle(accent) }
                    Text(item.question).font(.subheadline).textSelection(.enabled)
                    if !pending, let values = question.answers[item.id], !values.isEmpty {
                        Label(values.joined(separator: "; "), systemImage: "checkmark").font(.subheadline.weight(.medium)).foregroundStyle(accent)
                    }
                }
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .companionCard(cornerRadius: CompanionTheme.panelRadius, accent: accent)
            .onChange(of: question.status) { _, value in if value != "pending" { CompanionQuestionDrafts.shared.clear(question.id) } }
            .accessibilityElement(children: .contain)
    }
}

/// What an open question asks, with a way to answer each part of it.
@MainActor struct CompanionQuestionFields: View {
    let question: RemoteQuestion
    let accent: Color
    @ObservedObject private var drafts = CompanionQuestionDrafts.shared
    @FocusState private var field: String?
    /// The keyboard is up for one of these fields.
    static private(set) var typing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(question.questions) { item in
                VStack(alignment: .leading, spacing: 8) {
                    if !item.header.isEmpty, question.questions.count > 1 { Text(item.header).font(.caption2.weight(.semibold)).foregroundStyle(accent) }
                    Text(item.question).font(.subheadline).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    controls(item)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: field) { _, field in Self.typing = field != nil }.onDisappear { Self.typing = false }
    }
    @ViewBuilder private func controls(_ item: RemoteQuestion.Item) -> some View {
        let key = question.id + ":" + item.id
        if item.options.isEmpty || drafts.custom.contains(key) {
            TextField("Your answer…", text: Binding(get: { drafts.text[key] ?? "" }, set: { value in
                drafts.text[key] = value
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                drafts.answers[question.id, default: [:]][item.id] = trimmed.isEmpty ? [] : [trimmed]
            }), axis: .vertical).focused($field, equals: key).lineLimit(2...6).textFieldStyle(.plain).padding(10)
                .background(CompanionTheme.raised, in: RoundedRectangle(cornerRadius: CompanionTheme.blockRadius, style: .continuous))
                .accessibilityLabel("Your answer to " + item.question)
            if !item.options.isEmpty {
                Button("Back to options") { drafts.custom.remove(key); drafts.answers[question.id, default: [:]][item.id] = [] }
                    .buttonStyle(.plain).font(.footnote).foregroundStyle(CompanionTheme.secondary)
                    .padding(.leading, 12).padding(.vertical, 10).contentShape(Rectangle()).padding(.vertical, -6)
            }
        } else {
            ForEach(item.options) { option in
                let selected = (drafts.answers[question.id]?[item.id] ?? []).contains(option.label)
                Button {
                    var values = drafts.answers[question.id]?[item.id] ?? []
                    if item.multiSelect {
                        if selected { values.removeAll { $0 == option.label } } else { values.append(option.label) }
                    } else { values = [option.label] }
                    drafts.answers[question.id, default: [:]][item.id] = values
                    CompanionHaptic.selection.play()
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: item.multiSelect ? (selected ? "checkmark.square.fill" : "square") : (selected ? "largecircle.fill.circle" : "circle"))
                            .foregroundStyle(selected ? accent : CompanionTheme.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label).font(.subheadline.weight(.medium))
                            if !option.description.isEmpty { Text(option.description).font(.footnote).foregroundStyle(CompanionTheme.secondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(.horizontal, 12).padding(.vertical, 10).frame(minHeight: 44)
                        .background(selected ? accent.opacity(0.12) : CompanionTheme.raised, in: RoundedRectangle(cornerRadius: CompanionTheme.blockRadius, style: .continuous))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).companionHover(cornerRadius: CompanionTheme.blockRadius)
                    .accessibilityLabel(option.label + (selected ? ", selected" : "")).accessibilityHint(option.description)
            }
            Button("Other…") { drafts.custom.insert(key); drafts.answers[question.id, default: [:]][item.id] = [] }
                .buttonStyle(.plain).font(.footnote).foregroundStyle(accent)
                .padding(.leading, 12).padding(.vertical, 10).contentShape(Rectangle()).padding(.vertical, -6)
        }
    }
}

/// Sends the drafted answer, or says there will be none.
@MainActor struct CompanionQuestionButtons: View {
    let question: RemoteQuestion
    var answer: ([String: [String]], Bool) -> Void
    @ObservedObject private var drafts = CompanionQuestionDrafts.shared
    private var complete: Bool { question.questions.allSatisfy { !(drafts.answers[question.id]?[$0.id] ?? []).isEmpty } }
    var body: some View {
        CompanionCardAnswers {
            CompanionCardButton("Dismiss") { answer([:], true) }
            CompanionCardButton("Send answer", primary: true) { CompanionHaptic.success.play(); answer(drafts.answers[question.id] ?? [:], false) }
                .disabled(!complete)
        }
    }
}
