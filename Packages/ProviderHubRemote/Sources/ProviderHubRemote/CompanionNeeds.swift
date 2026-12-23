import SwiftUI

// What waits on the user, above the composer: a question, an approval, a
// member that asked for a reply, a failure. One card at a time, the most
// pressing first, in the transcript and in Lanes alike: nothing that holds an
// agent up can scroll out of sight. CompanionLanes decides what is here and in
// which order.

/// What a card asks of the chat around it.
struct CompanionNeedActions {
    var answer: (RemoteQuestion, [String: [String]], Bool) -> Void = { _, _, _ in }
    var decide: (RemoteApproval, Bool) -> Void = { _, _ in }
    /// Writes to a member from the composer.
    var reply: (CompanionLane) -> Void = { _ in }
    /// Starts a stopped member again; nil while the Mac would refuse it.
    var resume: ((CompanionLane) -> Void)?
    /// A failed member's task, to another; nil where the Mac cannot move one.
    var give: ((String, CompanionLane) -> Void)?
    var dismiss: (String) -> Void = { _ in }
}

struct CompanionNeeds: View {
    let needs: [CompanionNeed]
    let lanes: [CompanionLane]
    var models: [RemoteValue] = []
    /// The chat's own accent, for a question nobody on the roster asked.
    var accent = CompanionTheme.manual
    var enabled = true
    /// The height between the header and the composer now, for this card and
    /// for what scrolls above it.
    var room: CGFloat = 560
    /// The lanes are on screen, and say why an agent stopped themselves.
    var inLanes = false
    var actions = CompanionNeedActions()
    /// The need brought forward by hand; nil leaves the most pressing.
    @Binding var chosen: String?
    /// The stopped agent whose card is open.
    @State private var unfolded: String?
    /// Out of the way of a message being typed (`crowded`).
    @State private var aside = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    private var index: Int { needs.firstIndex { $0.id == chosen } ?? 0 }
    /// How tall the card may be. It leaves a third of the room to the chat;
    /// with the keyboard up, or a phone on its side, it takes all there is.
    /// Within that its words give way, and scroll: never its name or buttons.
    private var limit: CGFloat { max(176 * scale, room < CompanionFit.tight ? room - 4 : min(470 * scale, room * 0.66)) }
    /// The keyboard has left hardly more than the composer, on a phone on its side.
    private var crowded: Bool { room < 100 }

    var body: some View {
        VStack(spacing: 0) {
            if needs.indices.contains(index), !aside { card(needs[index]) }
        }
        .task(id: crowded) {
            guard crowded else { aside = false; return }
            // The keyboard may be here for an answer on the card itself, which
            // is known a moment after the room is.
            try? await Task.sleep(nanoseconds: 300_000_000)
            if !Task.isCancelled { withAnimation(motion) { aside = !CompanionQuestionFields.typing } }
        }
    }

    private func card(_ need: CompanionNeed) -> some View {
        Group {
            if case .failure(let lane) = need.kind, unfolded != need.id { folded(need, lane) } else {
                VStack(alignment: .leading, spacing: 12) {
                    header(need)
                    content(need)
                }.padding(14).frame(maxHeight: limit).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(CompanionElevation(cornerRadius: CompanionTheme.panelRadius, rim: tone(need).opacity(0.45)))
        .modifier(CompanionColumn()).padding(.bottom, 4)
        .disabled(!enabled)
        .id(need.id).transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8)))
        .accessibilityElement(children: .contain).accessibilityLabel("Needs you")
    }

    private func tone(_ need: CompanionNeed) -> Color { if case .failure = need.kind { return CompanionTheme.yolo }; return CompanionTheme.manual }
    private func lane(_ need: CompanionNeed) -> CompanionLane? { need.lane.flatMap { id in lanes.first { $0.id == id } } }
    private func brand(_ lane: CompanionLane) -> CompanionPresentation { CompanionBranding.presentation(route: lane.route, label: lane.model, models: models) }

    // MARK: Who, and how many more

    private func header(_ need: CompanionNeed) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if case .failure = need.kind {
                Button { unfold(nil) } label: { title(need, open: true).contentShape(Rectangle().inset(by: -10)) }
                    .buttonStyle(.plain).accessibilityHint("Folds this card")
            } else { title(need) }
            Spacer(minLength: 8)
            if needs.count > 1 { more }
        }
    }

    private func title(_ need: CompanionNeed, open: Bool? = nil) -> some View {
        let words = words(need)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: words.glyph).font(.subheadline).foregroundStyle(tone(need)).accessibilityHidden(true)
            if let lane = lane(need) {
                CompanionProviderMark(presentation: brand(lane), size: 16 * scale).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 * scale }.accessibilityHidden(true)
            }
            Text(words.title).font(.subheadline.weight(.semibold)).lineLimit(2).accessibilityAddTraits(.isHeader)
            if let open { CompanionLaneChevron(open: open) }
        }
    }

    private var more: some View {
        Button { withAnimation(motion) { chosen = needs[(index + 1) % needs.count].id } } label: {
            HStack(spacing: 4) {
                Text("\(needs.count - 1) more").monospacedDigit()
                Image(systemName: "chevron.right").font(.system(size: 9 * scale, weight: .semibold))
            }
            .font(.footnote).foregroundStyle(CompanionTheme.secondary).fixedSize()
            .padding(.vertical, 12).padding(.leading, 12).contentShape(Rectangle()).padding(.vertical, -12)
        }
        .buttonStyle(.plain).companionHover()
        .accessibilityLabel("\(needs.count - 1) more waiting").accessibilityHint("Shows the next one")
    }

    private var motion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.18) }
    private func unfold(_ need: String?) { withAnimation(motion) { unfolded = need } }

    /// An agent that stopped holds nobody up, so it takes one line with the
    /// likely answer beside it, until it is opened for the rest.
    private func folded(_ need: CompanionNeed, _ lane: CompanionLane) -> some View {
        HStack(spacing: 4) {
            Button { unfold(need.id) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    title(need, open: false)
                    if !inLanes, !lane.reason.isEmpty {
                        Text(ChatLaneRules.preview(lane.reason)).font(.footnote).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
                    }
                }
                .padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityHint("Shows why, and what you can do")
            if needs.count > 1 { more } else if let resume = actions.resume {
                CompanionLaneButton(lane.memberID == nil ? "Try again" : "Resume", symbol: "play.fill") { resume(lane) }
                    .accessibilityLabel(lane.memberID == nil ? "Send the last message again" : "Resume " + lane.name)
            }
        }.padding(.leading, 14).padding(.trailing, needs.count > 1 ? 14 : 10)
    }

    private func words(_ need: CompanionNeed) -> (glyph: String, title: String) {
        switch need.kind {
        case .question(let question): return ("questionmark.bubble.fill", question.asker + " asks" + (need.blocks ? "" : ", when you are ready"))
        case .approval(let approval): return ("hand.raised.fill", (lane(need)?.name ?? approval.memberName).map { $0 + " asks to go ahead" } ?? "Approval needed")
        case .input(let lane): return ("hand.raised.fill", lane.name + " needs your reply")
        case .failure(let lane): return ("exclamationmark.triangle.fill", lane.name + " stopped")
        }
    }

    // MARK: What, and the answers

    @ViewBuilder private func content(_ need: CompanionNeed) -> some View {
        switch need.kind {
        case .question(let question):
            CompanionCapped { CompanionQuestionFields(question: question, accent: lane(need).map { brand($0).accent } ?? accent) }
            CompanionQuestionButtons(question: question) { actions.answer(question, $0, $1) }
        case .approval(let approval): CompanionApprovalCard(approval: approval, members: lanes.map(\.name)) { actions.decide(approval, $0) }
        case .input(let lane):
            let said = lane.reason.isEmpty ? lane.message?.text ?? "" : lane.reason
            if !said.isEmpty { CompanionCapped { Text(said).font(.subheadline).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) } }
            CompanionCardButton("Reply", primary: true) { actions.reply(lane) }.accessibilityLabel("Reply to " + lane.name)
        case .failure(let lane): failure(need, lane)
        }
    }

    @ViewBuilder private func failure(_ need: CompanionNeed, _ lane: CompanionLane) -> some View {
        if let task = lane.task { Text(task.title).font(.subheadline.weight(.medium)).lineLimit(2) }
        CompanionCapped {
            Text(lane.reason.isEmpty ? "It stopped without saying why. Its last rows in the transcript have the details." : lane.reason)
                .font(.subheadline).foregroundStyle(CompanionTheme.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        CompanionCardAnswers {
            CompanionCardButton("Dismiss") { actions.dismiss(need.id) }
            if let give = actions.give, let task = lane.task?.id {
                let others = takers(of: lane)
                if !others.isEmpty {
                    Menu {
                        Section("Give the task to") { ForEach(others) { other in Button(other.name) { give(task, other) } } }
                    } label: { CompanionCardLabel(title: "Give to…") }
                        .accessibilityLabel("Give the task to another member")
                }
            }
            if let resume = actions.resume {
                CompanionCardButton(lane.memberID == nil ? "Try again" : "Resume", primary: true) { resume(lane) }
                    .accessibilityLabel(lane.memberID == nil ? "Send the last message again" : "Resume " + lane.name)
            }
        }
    }

    /// Up to three members that could take it, the free ones first, as on the Mac.
    private func takers(of lane: CompanionLane) -> [CompanionLane] {
        let able = lanes.filter { $0.memberID != nil && $0.id != lane.id && $0.state != .failed && !$0.rank.lead }
        return Array((able.filter { !$0.state.active } + able.filter(\.state.active)).prefix(3))
    }
}

/// The part of a card that gives way: as tall as its words until the card is
/// as tall as it may be, and scrolling from there. A card has one, since two
/// would share the height evenly whatever is in them.
struct CompanionCapped<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View { ScrollView(.vertical) { content() }.scrollBounceBehavior(.basedOnSize) }
}

/// A card's answers side by side, or one above another once larger type
/// leaves them no room.
struct CompanionCardAnswers<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { content() }
            VStack(spacing: 8) { content() }
        }
        // Tried once for each width, not for every height the column considers.
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// One of them: they share the card's width evenly, 44 points tall.
struct CompanionCardButton: View {
    var title: String
    var primary: Bool
    var action: () -> Void
    init(_ title: String, primary: Bool = false, action: @escaping () -> Void) { self.title = title; self.primary = primary; self.action = action }
    var body: some View {
        Button(action: action) { CompanionCardLabel(title: title, primary: primary) }
            .buttonStyle(CompanionCardPress()).companionHover(cornerRadius: CompanionTheme.blockRadius)
    }
}

/// Only a press dims it: the label says for itself when it cannot be used,
/// and stays readable then.
private struct CompanionCardPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.opacity(configuration.isPressed ? 0.7 : 1) }
}

struct CompanionCardLabel: View {
    var title: String
    var primary = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        let well = RoundedRectangle(cornerRadius: CompanionTheme.blockRadius, style: .continuous), leads = primary && enabled
        Text(title).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
            .foregroundStyle(leads ? CompanionTheme.surface : enabled ? CompanionTheme.ink : CompanionTheme.secondary)
            .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 44)
            .background(leads ? CompanionTheme.ink : CompanionTheme.selection, in: well).contentShape(well)
    }
}

/// The runtime frames an action as a line ending in a colon ("Run in
/// /folder:") and then the action itself. The frame reads as a caption and
/// the action sits in a well that hugs it, scrolling only when it is long.
struct CompanionApprovalCard: View {
    let approval: RemoteApproval
    var members: [String] = []
    var decide: (Bool) -> Void
    @State private var detailed = false
    private let well = RoundedRectangle(cornerRadius: CompanionTheme.blockRadius, style: .continuous)
    var body: some View {
        let words = CompanionApprovalWords(approval, members: members)
        VStack(alignment: .leading, spacing: 10) {
            if !words.frame.isEmpty { Text(words.frame).font(.caption).foregroundStyle(CompanionTheme.secondary).lineLimit(2).textSelection(.enabled) }
            if approval.detail.isEmpty {
                CompanionCapped { code(words.action, .footnote) }.background(CompanionTheme.cardFill, in: well).clipShape(well)
            } else {
                CompanionCapped {
                    code(words.action, .footnote).background(CompanionTheme.cardFill, in: well)
                    DisclosureGroup("Action details", isExpanded: $detailed) {
                        code(approval.detail, .caption).background(CompanionTheme.cardFill, in: well).padding(.top, 8)
                    }.font(.footnote).tint(CompanionTheme.secondary).padding(.top, 10)
                }
            }
            // Said beside the buttons, where it cannot be scrolled past.
            if approval.isCut {
                Label("Cut short here. Read all of it on your Mac before you allow it.", systemImage: "scissors")
                    .font(.footnote).foregroundStyle(CompanionTheme.yolo).fixedSize(horizontal: false, vertical: true)
            }
            CompanionCardAnswers {
                CompanionCardButton("Deny") { CompanionHaptic.warning.play(); decide(false) }.keyboardShortcut("d", modifiers: .command)
                CompanionCardButton("Allow once", primary: true) { CompanionHaptic.success.play(); decide(true) }.keyboardShortcut("y", modifiers: .command)
            }
        }
    }

    private func code(_ text: String, _ style: Font.TextStyle) -> some View {
        Text(text).font(.system(style, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
    }
}
