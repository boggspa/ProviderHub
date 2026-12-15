import AppKit
import SwiftUI

// Transcript rows shared by the Chat window and the inspector's helper and
// Side Chat transcripts. ChatTranscriptLayout decides what is drawn; these
// views decide how. Every size comes from ChatTextStyle, so the reading zoom
// scales the transcript and nothing else. Colour stays semantic or the
// speaker's provider accent: a tool glyph wears the accent of the model (or
// Team member) that called it.

private typealias Semantic = HubTheme.Semantic

extension ChatEntry: ChatTranscriptItem {
    var hasAttachments: Bool { attachments?.isEmpty == false }
}

/// The recorded patch of a local patch row, or nothing for every other tool;
/// shell output that happens to look like a diff never counts as one.
func chatPatchText(_ entry: ChatEntry) -> String {
    guard entry.tool == "apply_patch" else { return "" }
    return entry.detail?.isEmpty == false ? entry.detail! : entry.text
}

func chatReveal(_ path: String, in workspace: String?) {
    let full = path.hasPrefix("/") ? path : ((workspace ?? NSHomeDirectory()) as NSString).appendingPathComponent(path)
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: full)])
}

@MainActor func chatEnsureMeshLinkOpener() {
    guard ChatFileLink.meshOpener == nil else { return }
    ChatFileLink.meshOpener = { url in
        if Thread.isMainThread {
            MainActor.assumeIsolated { ChatMeshViewer.shared.show(url: url) }
        } else {
            DispatchQueue.main.async { ChatMeshViewer.shared.show(url: url) }
        }
        return true
    }
}

/// A speaker's mark and name, once above a run of their replies and tool
/// calls. A Team member leads with their own name, then the model. The time
/// the section opened waits at the trailing edge for the pointer: it is there
/// for whoever looks for it, not on every header.
struct ChatSpeakerHeader: View {
    var member: String?
    var time: Double? = nil
    var label: String
    var presentation: ProviderPresentation?
    var accent: Color
    var live = false
    var repeatsModel = false
    @State private var hovering = false
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: textStyle.scaled(8)) {
            ChatSharedSpeakerHeader(member: member, label: repeatsModel && member != nil && !hovering ? "" : label, timestamp: nil,
                accent: accent, ink: Semantic.ink, secondary: Semantic.secondaryInk, live: live, scale: textStyle.scaled(1)) {
                    ChatProviderIcon(presentation: presentation, size: textStyle.scaled(15))
            }
            Spacer(minLength: 0)
            if let stamp = ChatSectionTime.label(time) {
                Text(stamp).font(textStyle.system(10.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
                    .opacity(hovering ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help([label, ChatSectionTime.help(time)].compactMap { $0 }.joined(separator: " · "))
        .accessibilityValue(repeatsModel ? label : "")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Reactions attached to a message, grouped by emoji and naming the first
/// reactor ("Dave + 2 more 👍"); hovering names everyone. With `onReact`,
/// clicking a capsule adds the user's reaction with that emoji or withdraws it.
struct ChatReactionsRow: View {
    var reactions: [ChatReaction]
    /// (emoji, the user already reacted with it) -> add or withdraw.
    var onReact: ((String, Bool) -> Void)? = nil
    @Environment(\.chatTextStyle) private var textStyle

    private var clusters: [ChatReactionCluster] {
        ChatReactionCluster.group(reactions.map { (emoji: $0.emoji, author: $0.author, name: $0.authorName) })
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: textStyle.scaled(4)) { chips }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: textStyle.scaled(4)) { chips }
        }
    }

    @ViewBuilder private var chips: some View {
        ForEach(clusters) { cluster in
            if let onReact {
                Button { onReact(cluster.emoji, cluster.mine) } label: { capsule(cluster) }
                    .buttonStyle(.plain)
                    .help(cluster.caption)
                    .accessibilityLabel(cluster.caption)
            } else {
                capsule(cluster).help(cluster.caption).accessibilityLabel(cluster.caption)
            }
        }
    }

    private func capsule(_ cluster: ChatReactionCluster) -> some View {
        HStack(spacing: textStyle.scaled(4)) {
            Text(cluster.label).font(textStyle.system(10.5, weight: .semibold))
                .foregroundStyle(Semantic.secondaryInk).lineLimit(1)
            Text(cluster.emoji).font(textStyle.system(12))
        }
        .padding(.horizontal, textStyle.scaled(7)).padding(.vertical, textStyle.scaled(3))
        .background(Capsule().fill(Semantic.raisedSurface))
        .overlay(Capsule().stroke(cluster.mine ? Semantic.ink.opacity(0.35) : Semantic.hairline, lineWidth: 1))
        .contentShape(Capsule())
    }
}

/// A stable action gutter beside message text. Hovering reveals the button
/// without moving the text or covering selection, links, or reaction chips.
/// On either side of the column it sits level with the first line of text.
private struct ChatMessageCopy: ViewModifier {
    static let gutter: CGFloat = 30
    var text: String
    var leading = false
    /// How far below the content's top edge the first line starts: a bubble's padding.
    var inset: CGFloat = 0
    @State private var hovering = false
    /// The pointer is on the button itself.
    @State private var onButton = false
    @State private var copied = false
    @FocusState private var focused: Bool
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if text.isEmpty {
            content
        } else {
            let side = textStyle.scaled(22), shown = hovering || focused || copied
            content
                .padding(leading ? .leading : .trailing, textStyle.scaled(Self.gutter))
                .overlay(alignment: leading ? .topLeading : .topTrailing) {
                    Button {
                        ChatTranscriptTable.copy(text)
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(textStyle.system(11, weight: .medium))
                            .foregroundStyle(Semantic.secondaryInk)
                            .frame(width: side, height: side)
                            .background(RoundedRectangle(cornerRadius: textStyle.scaled(6), style: .continuous)
                                .fill(onButton ? Semantic.raisedSurface : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focused($focused)
                    .onHover { onButton = $0 }
                    .offset(y: inset + (ChatSelectableText.lineHeight(textStyle.nsFont) - side) / 2)
                    .opacity(shown ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: shown)
                    .allowsHitTesting(shown)
                    .help(copied ? "Copied message" : "Copy message")
                    .accessibilityLabel(copied ? "Message copied" : "Copy message")
                }
                .contentShape(Rectangle())
                .onHover { value in
                    hovering = value
                    if !value { copied = false }
                }
                .onChange(of: text) { _, _ in copied = false }
                .onChange(of: focused) { _, value in
                    if !value && !hovering { copied = false }
                }
        }
    }
}

private struct ChatLabelsUserKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Whether the user's bubble opens with its bold **User:** label. A Team
    /// transcript sets it; a solo chat, where nothing interleaves, leaves it off.
    var chatLabelsUser: Bool {
        get { self[ChatLabelsUserKey.self] }
        set { self[ChatLabelsUserKey.self] = newValue }
    }
}

/// The user's side of the column: one child on the trailing edge, offered a
/// share of the width and its action gutter, so a long message never reads
/// as a full-width block.
private struct ChatTrailingShare: Layout {
    var share: CGFloat
    var gutter: CGFloat

    private func offer(_ width: CGFloat?) -> CGFloat? {
        width.flatMap { $0.isFinite ? min($0, $0 * share + gutter) : nil }
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(ProposedViewSize(width: offer(proposal.width), height: proposal.height)) ?? .zero
        return CGSize(width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? size.width, height: size.height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing,
                              proposal: ProposedViewSize(width: offer(bounds.width), height: bounds.height))
    }
}

/// The user's turn, as a bubble on the trailing edge. In a Team transcript
/// members' replies and tool calls interleave with the user's messages, and
/// an instruction has been read as the preceding member's words; there the
/// bubble opens with a bold **User:** label that names the speaker inside the
/// bubble itself, and its recorded `@Name` tags wear their members' accents,
/// as they did in the composer.
struct UserRow: View {
    var entry: ChatEntry
    var title = "You"
    /// A route's provider accent; without one, tags read as plain text.
    var accent: ((String) -> Color)? = nil
    /// The user's reaction toggle; nil shows reactions without one.
    var onReact: ((String, Bool) -> Void)? = nil
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.chatHues) private var hues
    @Environment(\.chatLabelsUser) private var labelsUser
    var disclosure: Binding<Bool>? = nil
    @State private var localDisclosure = false

    /// The bubble's text: the message with its mention tags, after the
    /// speaker label in bold where the transcript asks for one. A labelled
    /// message with only attachments still carries the label.
    static func labelled(_ text: String, mentions: [ChatMention], title: String, accent: ((String) -> Color)?, labels: Bool) -> AttributedString {
        let message = accent.map { ChatMentions.marked(text, mentions: mentions, accent: $0) } ?? AttributedString(text)
        guard labels else { return message }
        var label = AttributedString(title == "You" ? "User:" : title + ":")
        label.inlinePresentationIntent = .stronglyEmphasized
        return text.isEmpty ? label : label + AttributedString(" ") + message
    }

    var body: some View {
        let _ = chatEnsureMeshLinkOpener()
        ChatTrailingShare(share: 0.82, gutter: textStyle.scaled(ChatMessageCopy.gutter)) {
            VStack(alignment: .trailing, spacing: 4) {
                if title != "You" {
                    Text(title).font(textStyle.system(10.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                }
                // The copy gutter belongs to the bubble, so its button stays
                // level with the message's first line under a title.
                VStack(alignment: .trailing, spacing: 4) {
                    VStack(alignment: .leading, spacing: textStyle.scaled(6)) {
                        if let attachments = entry.attachments, !attachments.isEmpty { ChatAttachmentStrip(attachments: attachments) }
                        if labelsUser || !entry.text.isEmpty {
                            let preview = chatPromptPreview(entry.text)
                            let expanded = disclosure ?? $localDisclosure
                            let text = expanded.wrappedValue ? entry.text : preview ?? entry.text
                            ChatSelectableText(text: Self.labelled(text, mentions: entry.mentions ?? [], title: title, accent: accent, labels: labelsUser),
                                               font: textStyle.nsFont, color: hues.textColor ?? Semantic.nsInk, message: entry.text.isEmpty ? nil : entry.text)
                            if preview != nil {
                                Button(expanded.wrappedValue ? "Show less" : "Show full message") { expanded.wrappedValue.toggle() }
                                    .buttonStyle(.link).font(textStyle.system(11.5))
                            }
                        }
                    }
                    .padding(.horizontal, textStyle.scaled(13)).padding(.vertical, textStyle.scaled(9))
                    .background(RoundedRectangle(cornerRadius: textStyle.scaled(16), style: .continuous).fill(hues.bubbleFill ?? Semantic.selection))
                    if let reactions = entry.reactions, !reactions.isEmpty {
                        // Tapbacks hang off the bubble's bottom trailing corner.
                        ChatReactionsRow(reactions: reactions, onReact: onReact)
                            .padding(.top, -textStyle.scaled(8)).padding(.trailing, textStyle.scaled(10))
                    }
                }
                .modifier(ChatMessageCopy(text: entry.text, leading: true, inset: textStyle.scaled(9)))
                if let due = entry.scheduledFor {
                    HStack(spacing: textStyle.scaled(4)) {
                        Image(systemName: "clock").font(textStyle.system(9.5, weight: .medium))
                        Text(ChatScheduleTime.delivered(due, sent: entry.time)).font(textStyle.system(10.5))
                    }
                    .foregroundStyle(Semantic.secondaryInk).padding(.trailing, textStyle.scaled(4))
                    .help(ChatSectionTime.help(due).map { "Scheduled for " + $0 } ?? "")
                    .accessibilityElement(children: .combine)
                }
                // The Tasks board posted this on the user's behalf, from what
                // they wrote there; it was not typed in this thread.
                if entry.fromTasks {
                    HStack(spacing: textStyle.scaled(4)) {
                        Image(systemName: "checklist").font(textStyle.system(9.5, weight: .medium))
                        Text("From Tasks").font(textStyle.system(10.5))
                    }
                    .foregroundStyle(Semantic.secondaryInk).padding(.trailing, textStyle.scaled(4))
                    .help("Posted by the Tasks board from the tasks you gave this Team")
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// A reply's text, its reasoning disclosure, and any source links the
/// runtime appended. The speaker header is drawn separately. The text is
/// natively selectable; its right-click menu adds **Copy Message**, which
/// copies the reply as saved, sources line included.
struct AssistantRow: View {
    var entry: ChatEntry
    var accent: Color
    var streaming: Bool
    var reasoningExpansion: Binding<Bool>? = nil
    /// The user's reaction toggle; nil shows reactions without one.
    var onReact: ((String, Bool) -> Void)? = nil
    var mentionAccent: ((String) -> Color)? = nil
    @State private var inspectorExpansion = false
    private var expansion: Binding<Bool> { reasoningExpansion ?? $inspectorExpansion }
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.chatHues) private var hues

    private func recipients(_ mentions: [ChatMention], accent: (String) -> Color) -> AttributedString {
        var seen = Set<String>()
        var tags = AttributedString()
        for mention in mentions where !mention.id.isEmpty && !mention.name.isEmpty && seen.insert(mention.id).inserted {
            let text = "@" + mention.name
            var label = mention
            label.start = 0
            label.length = text.utf16.count
            if !tags.characters.isEmpty { tags.append(AttributedString("  ")) }
            tags.append(ChatMentions.marked(text, mentions: [label], accent: accent))
        }
        return tags
    }

    var body: some View {
        let _ = chatEnsureMeshLinkOpener()
        let reply = ChatReplySources.split(entry.text)
        let blank = ChatReplySources.isBlank(reply.body)
        VStack(alignment: .leading, spacing: textStyle.scaled(8)) {
            let active = streaming && blank && !entry.hasAttachments && entry.recorded != true
            // The provider's "what I'm doing" line is live status: once the
            // reply has text and has finished, it is stale and steps aside.
            if entry.usesProviderActivity && (streaming || blank) {
                if let line = entry.providerActivityLine {
                    let activity = ChatMarkdownBlocks.inline(line)
                    let plain = String(activity.characters)
                    HStack(spacing: textStyle.scaled(6)) {
                        ChatToolGlyph(name: "team_status", size: textStyle.scaled(15)).foregroundStyle(accent)
                        ChatSharedShimmerText(label: Text(activity), active: active, accent: accent, base: Semantic.secondaryInk)
                            .font(active ? textStyle.font : .system(size: textStyle.scaled(11.5)))
                            .lineLimit(1).truncationMode(.tail)
                    }
                    .accessibilityLabel(plain)
                    .help(plain)
                } else if active {
                    ChatShimmerText(text: "Working…", active: true, accent: accent).font(textStyle.font)
                }
            } else if let summary = entry.reasoningSummary, !summary.isEmpty {
                reasoning(summary, thinking: active && entry.reasoningSeconds == nil)
            } else if active {
                ChatShimmerText(text: "Thinking…", active: true, accent: accent).font(textStyle.font)
            }
            if !blank {
                ChatTranscriptText(text: reply.body, streaming: streaming, message: entry.text)
            }
            if let attachments = entry.attachments, !attachments.isEmpty {
                ChatAttachmentStrip(attachments: attachments)
            }
            if let mentionAccent, let mentions = entry.mentions, !mentions.isEmpty {
                ChatSelectableText(text: recipients(mentions, accent: mentionAccent), font: textStyle.nsFont,
                                   color: hues.textColor ?? Semantic.nsInk)
            }
            if !reply.links.isEmpty { ChatSourcesRow(links: reply.links) }
            // A quiet chip row under the reply; replies stay sections, never bubbles.
            if let reactions = entry.reactions, !reactions.isEmpty { ChatReactionsRow(reactions: reactions, onReact: onReact) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(ChatMessageCopy(text: entry.text))
        .accessibilityElement(children: .contain)
    }

    private func reasoning(_ summary: String, thinking: Bool) -> some View {
        VStack(alignment: .leading, spacing: textStyle.scaled(6)) {
            Button {
                expansion.wrappedValue.toggle()
            } label: {
                HStack(spacing: textStyle.scaled(6)) {
                    ChatToolGlyph(name: "reasoning", size: textStyle.scaled(15)).foregroundStyle(accent)
                    ChatShimmerText(text: thinking ? "Thinking…" : entry.thoughtLabel, active: thinking, accent: accent)
                        .font(thinking ? textStyle.font : textStyle.system(11.5, weight: .medium))
                    Image(systemName: expansion.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(textStyle.system(8.5, weight: .semibold))
                        .foregroundStyle(Semantic.secondaryInk)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expansion.wrappedValue ? "Hide reasoning summary" : "Show reasoning summary")
            .accessibilityLabel(thinking ? "Thinking, reasoning summary" : entry.thoughtLabel)
            .accessibilityValue(expansion.wrappedValue ? "Expanded" : "Collapsed")
            if expansion.wrappedValue {
                ChatCappedHeight(ceiling: textStyle.scaled(180)) {
                    ScrollView(.vertical) {
                        ChatReasoningSummaryText(summary: summary, accent: accent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(textStyle.scaled(8))
                    }
                }
                .background(Semantic.raisedSurface, in: RoundedRectangle(cornerRadius: textStyle.scaled(HubTheme.Radius.row), style: .continuous))
            }
        }
    }
}

private struct ChatReasoningSummaryText: View {
    var summary: String
    var accent: Color
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatAnimationsActive) private var animationsActive
    @Environment(\.self) private var environment

    var body: some View {
        let text = Text(verbatim: summary).font(textStyle.system(12).italic())
        let tint = highlight
        text.foregroundStyle(reduceMotion ? tint : Semantic.ink)
            .textSelection(.enabled)
            .overlay(alignment: .topLeading) {
                if !reduceMotion {
                    // The selectable text stays underneath a decorative sweep.
                    TimelineView(.animation(minimumInterval: 1 / 30, paused: !animationsActive)) { context in
                        let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                        let position = -0.35 + 1.7 * phase
                        LinearGradient(colors: [.clear, tint, .clear],
                                       startPoint: UnitPoint(x: position - 0.35, y: 0.5),
                                       endPoint: UnitPoint(x: position + 0.35, y: 0.5))
                            .mask(alignment: .topLeading) { text.textSelection(.disabled) }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }

    private var highlight: Color {
        let ink = Semantic.ink.resolve(in: environment)
        let tint = accent.resolve(in: environment)
        // Blend toward primary ink so even pale or dark provider accents stay legible.
        let amount: Float = environment.colorSchemeContrast == .increased ? 0.22 : 0.35
        func mix(_ base: Float, _ accent: Float) -> Double {
            Double(base + (accent - base) * amount)
        }
        return Color(red: mix(ink.red, tint.red), green: mix(ink.green, tint.green), blue: mix(ink.blue, tint.blue))
    }
}

/// Search citations as one quiet chip ("12 sources · github.com · …") that
/// opens into a numbered list, instead of a paragraph of links.
struct ChatSourcesRow: View {
    var links: [ChatReplySources.Link]
    @State private var open = false
    @Environment(\.chatRevealToken) private var reveal
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let chip = RoundedRectangle(cornerRadius: textStyle.scaled(6), style: .continuous)
        VStack(alignment: .leading, spacing: textStyle.scaled(6)) {
            Button {
                if reduceMotion { open.toggle() } else { withAnimation(.easeOut(duration: 0.16)) { open.toggle() } }
            } label: {
                HStack(spacing: textStyle.scaled(6)) {
                    ChatToolGlyph(name: "web_search", size: textStyle.scaled(14)).foregroundStyle(Semantic.secondaryInk)
                    Text(links.count == 1 ? "1 source" : "\(links.count) sources")
                        .font(textStyle.system(11.5, weight: .medium)).foregroundStyle(Semantic.ink)
                    Text(hosts).font(textStyle.system(11.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
                    Image(systemName: "chevron.right").font(textStyle.system(8.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.horizontal, textStyle.scaled(9)).padding(.vertical, textStyle.scaled(5))
                .background(chip.fill(Semantic.raisedSurface))
                .overlay(chip.strokeBorder(Semantic.hairline, lineWidth: 1))
                .contentShape(chip)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(links.count == 1 ? "1 source" : "\(links.count) sources")
            .onChange(of: reveal, initial: true) { _, token in if token != nil { open = true } }
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open {
                VStack(alignment: .leading, spacing: textStyle.scaled(4)) {
                    ForEach(Array(links.enumerated()), id: \.offset) { index, link in
                        if let url = URL(string: link.url) {
                            Link(destination: url) {
                                HStack(spacing: textStyle.scaled(7)) {
                                    Text("\(index + 1)").font(textStyle.system(10.5, design: .monospaced))
                                        .foregroundStyle(Semantic.secondaryInk).frame(minWidth: textStyle.scaled(14), alignment: .trailing)
                                    Text(link.title).font(textStyle.system(12)).foregroundStyle(Semantic.ink).lineLimit(1)
                                    Text(link.host).font(textStyle.system(11)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain).help(link.url)
                            .accessibilityLabel(link.title + ", " + link.host)
                        }
                    }
                }
                .padding(.leading, textStyle.scaled(4))
            }
        }
    }

    private var hosts: String {
        var seen: [String] = []
        for link in links where !seen.contains(link.host) { seen.append(link.host) }
        return seen.prefix(3).joined(separator: " · ") + (seen.count > 3 ? " · …" : "")
    }
}

/// One tool call: the caller's glyph in their accent, a past-tense verb and
/// what it acted on ("Ran swift build", "Edited Model.swift"). Hovering lifts
/// the row and shows its disclosure beside the text; clicking opens the
/// recorded output in a well beneath the text.
struct ToolRow: View {
    var entry: ChatEntry
    var accent: Color
    @Binding var expanded: Bool
    var workspace: String?
    var onInspect: (() -> Void)? = nil
    /// A delegated helper is still working.
    var running = false
    /// The call itself has not recorded a result yet.
    var live = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatTextStyle) private var textStyle

    private var display: ChatToolDisplay { .describe(tool: entry.tool, summary: entry.summary ?? entry.text, live: live) }

    var body: some View {
        VStack(alignment: .leading, spacing: textStyle.scaled(6)) {
            HStack(spacing: 8) {
                header
                if let onInspect {
                    Button(action: onInspect) { Image(systemName: "arrow.up.right").font(.system(size: 10)).frame(width: 20, height: 22) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Inspect subagent transcript")
                        .accessibilityLabel("Inspect subagent transcript")
                }
            }
            if expanded { details }
        }
    }

    private var header: some View {
        let display = display
        let hint = [entry.tool ?? "", display.context].filter { !$0.isEmpty }.joined(separator: ", ")
        return Button {
            if reduceMotion { expanded.toggle() } else { withAnimation(.easeOut(duration: 0.16)) { expanded.toggle() } }
        } label: {
            toolLabel(display)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(String(((entry.tool ?? "tool") + (entry.summary.map { " · " + $0 } ?? "")).prefix(400)))
        .accessibilityLabel(display.verb + (display.subject.isEmpty ? "" : " " + display.subject))
        .accessibilityHint(hint)
        .accessibilityValue((expanded ? "Expanded" : "Collapsed") + (running || live ? ", Working" : "") + (entry.isError ? ", Failed" : ""))
    }

    private func toolLabel(_ display: ChatToolDisplay) -> some View {
        let showCount = entry.changedFiles.count > 1 || (entry.changedFiles.count == 1 && display.subject.isEmpty)
        return HStack(spacing: textStyle.scaled(7)) {
            ChatToolGlyph(name: ChatToolDisplay.glyph(entry.tool), size: textStyle.scaled(15)).foregroundStyle(accent)
            ChatShimmerText(text: display.verb, active: live, accent: accent, base: Semantic.ink)
                .font(textStyle.system(12, weight: .medium)).fixedSize()
            if !display.subject.isEmpty {
                Text(display.subject)
                    .font(display.code ? textStyle.system(11.5, design: .monospaced) : textStyle.system(12))
                    .foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.middle)
            }
            if expanded && !display.context.isEmpty {
                Text(display.context).font(textStyle.system(11)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            }
            if let stats = ChatPatchStats.count(chatPatchText(entry)) { ChatPatchStatsLabel(stats: stats, size: textStyle.scaled(11)) }
            if showCount {
                Text(entry.changedFiles.count == 1 ? "1 file" : "\(entry.changedFiles.count) files")
                    .font(textStyle.system(11)).foregroundStyle(Semantic.secondaryInk).fixedSize()
            }
            if running { ProgressView().controlSize(.mini).tint(accent).accessibilityHidden(true) }
            if entry.isError {
                Image(systemName: "exclamationmark.triangle.fill").font(textStyle.system(10)).foregroundStyle(Color(nsColor: .systemRed))
            }
            Image(systemName: "chevron.right").font(textStyle.system(8.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                .rotationEffect(.degrees(expanded ? 90 : 0)).opacity(hovering || expanded ? 1 : 0.6)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6).padding(.vertical, textStyle.scaled(4))
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(hovering ? Semantic.raisedSurface : .clear))
        .padding(.horizontal, -6)
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
    }

    @ViewBuilder private var details: some View {
        let detail = entry.detail?.isEmpty == false ? entry.detail! : entry.text
        let command = display.command
        let mono = textStyle.nsFont.pointSize * 0.9, pad = textStyle.scaled(10)
        let well = RoundedRectangle(cornerRadius: textStyle.scaled(HubTheme.Radius.row), style: .continuous)
        VStack(alignment: .leading, spacing: textStyle.scaled(6)) {
            if let attachments = entry.attachments, !attachments.isEmpty { ChatAttachmentStrip(attachments: attachments) }
            if entry.tool == "todo_write", let items = ChatTodoChecklist.parse(detail) {
                ChatSharedTodoChecklist(items: items, scale: textStyle.scaled(1), accent: accent, ink: Semantic.ink, secondary: Semantic.secondaryInk)
                    .padding(.horizontal, pad).padding(.vertical, textStyle.scaled(8))
                    .frame(maxWidth: .infinity, alignment: .leading).background(well.fill(Semantic.raisedSurface))
            } else if !detail.isEmpty || command != nil {
                VStack(alignment: .leading, spacing: 0) {
                    if let command {
                        Text("$ " + command).font(.system(size: mono, design: .monospaced)).foregroundStyle(Semantic.secondaryInk)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, pad).padding(.vertical, textStyle.scaled(8))
                        if !detail.isEmpty { Rectangle().fill(Semantic.hairline).frame(height: 1) }
                    }
                    if !detail.isEmpty {
                        // Output that fits the well scrolls only down; a longer line scrolls sideways too.
                        ViewThatFits(in: .horizontal) {
                            ScrollView(.vertical) { output(detail, size: mono, gutter: pad).frame(maxWidth: .infinity, alignment: .leading) }
                            ScrollView([.vertical, .horizontal]) { output(detail, size: mono, gutter: pad) }
                        }
                        .frame(maxHeight: textStyle.scaled(260))
                    }
                }
                .background(well.fill(Semantic.raisedSurface))
                .clipShape(well)
            }
            if !entry.changedFiles.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(entry.changedFiles, id: \.self) { path in
                        let isMesh = ChatMeshLoader.isSupported(path: path)
                        HStack(spacing: 6) {
                            Image(systemName: isMesh ? "cube" : "doc").font(textStyle.system(10)).foregroundStyle(Semantic.secondaryInk)
                            Text(path).font(textStyle.system(11, design: .monospaced)).foregroundStyle(Semantic.ink)
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            Spacer(minLength: 0)
                            if isMesh {
                                Button("Preview 3D") { ChatMeshViewer.shared.show(path: path, workspace: entry.workspace ?? workspace) }
                                    .buttonStyle(.plain).font(HubTheme.Typography.detail).foregroundStyle(accent)
                                    .accessibilityLabel("Preview \(path) in 3D viewer")
                            }
                            Button("Reveal") { chatReveal(path, in: entry.workspace ?? workspace) }
                                .buttonStyle(.plain).font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
                                .accessibilityLabel("Reveal \(path) in Finder")
                        }
                    }
                }
            }
        }
        // Under the row's text, past its glyph.
        .padding(.leading, textStyle.scaled(22))
    }

    private func output(_ text: String, size: CGFloat, gutter: CGFloat) -> some View {
        PatchText(text: text, size: size, gutter: gutter).padding(.vertical, textStyle.scaled(8))
    }
}

/// The header of a folded run of tool calls: the kinds of work as glyphs in
/// the speaker's accent, then "Worked · 4 commands, 2 edits".
struct ChatFoldHeader: View {
    var entries: [ChatEntry]
    var live: Bool
    var open: Bool
    var accent: Color
    var hovering: Bool
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        ChatSharedFoldHeader(summary: .collect(entries), live: live, open: open, accent: accent,
            ink: Semantic.ink, secondary: Semantic.secondaryInk, scale: textStyle.scaled(1), hovering: hovering)
        .padding(.horizontal, 6).padding(.vertical, textStyle.scaled(4))
        .padding(.horizontal, -6)
        .contentShape(Rectangle())
    }
}

/// Hover belongs to the whole fold, so its background follows expanded rows
/// and their details. The rows keep their own stronger hover treatment.
struct ChatFoldHoverGroup<Content: View>: View {
    @State private var hovering = false
    var open: Bool
    @ViewBuilder var content: (Bool) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content(hovering)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                    .fill(hovering ? Semantic.raisedSurface.opacity(open ? 0.55 : 1) : .clear)
                    .padding(.horizontal, -6)
            }
            .contentShape(Rectangle().inset(by: -6))
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
    }
}

/// Monospaced output as selectable lines that never wrap; the caller scrolls
/// them. When it reads as a patch, added and removed lines take the diff's
/// green and red with a faint band behind each, and headers recede. Selection
/// and copy return the plain text.
struct PatchText: View {
    var text: String
    var onDark = false
    var size: CGFloat = 11.5
    /// Room inside the view on both sides of every line, so a band reaches
    /// the edges of the well it sits in.
    var gutter: CGFloat = 0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let limit = ChatSharedPatchText.lineLimit
        let patch = lines.contains { $0.hasPrefix("@@") || $0.hasPrefix("+++ ") || $0.hasPrefix("--- ") || $0.hasPrefix("*** ") }
        VStack(alignment: .leading, spacing: 0) {
            ChatSelectableText(text: AttributedString(lines.count > limit ? lines.prefix(limit).joined(separator: "\n") : text),
                               font: .monospacedSystemFont(ofSize: size, weight: .regular), color: Semantic.nsInk,
                               code: patch ? "diff" : "", gutter: gutter, message: text, swatches: false)
            if lines.count > limit {
                Text("… \(lines.count - limit) more lines").font(.system(size: size, design: .monospaced))
                    .foregroundStyle(Semantic.secondaryInk).padding(.horizontal, gutter)
            }
        }
        // On a dark well every ink resolves as it does in the dark appearance.
        .environment(\.colorScheme, onDark ? .dark : scheme)
    }
}

/// A parked member's warning uses one line; attempt diagnostics are optional.
struct MemberFailureRow: View {
    var entry: ChatEntry
    @State private var expanded = false
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        VStack(alignment: .leading, spacing: textStyle.scaled(6)) {
            Button { expanded.toggle() } label: {
                HStack(spacing: textStyle.scaled(6)) {
                    Image(systemName: "exclamationmark.circle").font(textStyle.system(11))
                    Text(ChatNotice.failureLine(entry.text, member: entry.memberName))
                        .font(textStyle.system(11)).lineLimit(1).truncationMode(.tail)
                        .layoutPriority(1)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(textStyle.system(8.5, weight: .semibold))
                    Rectangle().fill(Semantic.hairline).frame(height: 1).frame(minWidth: 12)
                }.foregroundStyle(Semantic.contextCritical)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .help(ChatNotice.failureLine(entry.text, member: entry.memberName))
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                Text(entry.detail ?? entry.text).font(textStyle.system(10.5, design: .monospaced))
                    .foregroundStyle(Semantic.secondaryInk).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, textStyle.scaled(17))
            }
        }
    }
}

/// A notice as a quiet divider. A Team checkpoint reads as a handoff that
/// names the member who paused; the runtime's full wording stays in the tooltip.
struct NoticeRow: View {
    var entry: ChatEntry
    var member: String? = nil
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        if ChatNotice.style(entry.text) == .failure {
            MemberFailureRow(entry: entry)
        } else {
            divider
        }
    }

    private var divider: some View {
        let checkpoint = ChatNotice.style(entry.text) == .checkpoint
        return HStack(spacing: textStyle.scaled(10)) {
            rule
            HStack(spacing: textStyle.scaled(6)) {
                if checkpoint { ChatToolGlyph(name: "handoff", size: textStyle.scaled(14)) }
                Text(checkpoint ? ChatNotice.checkpointLine(entry.text, member: member) : entry.text)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .font(textStyle.system(11)).foregroundStyle(Semantic.secondaryInk)
            .layoutPriority(1)
            rule
        }
        .help(entry.text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.text)
    }

    private var rule: some View {
        Rectangle().fill(Semantic.hairline).frame(height: 1).frame(minWidth: 12, maxWidth: .infinity)
    }
}

/// The close of a Team's collective turn: one quiet table of the files its
/// members changed, with line counts and who touched each. A row opens its
/// diff; a long list shows the first few and offers the rest.
struct ChatTurnChangesRow: View {
    var entries: [ChatEntry]
    var workspace: String?
    @Binding var disclosure: Bool
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        let _ = chatEnsureMeshLinkOpener()
        ChatSharedTurnChanges(changes: ChatTurnChanges.collect(entries), scale: textStyle.scaled(1),
            ink: Semantic.ink, secondary: Semantic.secondaryInk, hairline: Semantic.hairline,
            fill: Semantic.cardFill, rim: Semantic.composerRim, disclosure: $disclosure) { path in
                HStack(spacing: 12) {
                    if ChatMeshLoader.isSupported(path: path) {
                        Button("Preview 3D") { ChatMeshViewer.shared.show(path: path, workspace: workspace) }
                            .buttonStyle(.plain).font(HubTheme.Typography.detail).foregroundStyle(Semantic.ink)
                            .accessibilityLabel("Preview \(path) in 3D viewer")
                    }
                    Button("Reveal in Finder") { chatReveal(path, in: workspace) }
                        .buttonStyle(.plain).font(HubTheme.Typography.detail).foregroundStyle(.secondary)
                }
            }
    }
}

private struct ChatTurnChangeFile: View {
    var file: ChatTurnChanges.File
    var workspace: String?
    @Binding var expanded: Bool
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        let name = (file.path as NSString).lastPathComponent
        let folder = (file.path as NSString).deletingLastPathComponent
        VStack(alignment: .leading, spacing: textStyle.scaled(6)) {
            Button {
                if reduceMotion { expanded.toggle() } else { withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() } }
            } label: {
                HStack(spacing: textStyle.scaled(6)) {
                    Text(name).font(textStyle.system(11.5, weight: .medium, design: .monospaced)).foregroundStyle(Semantic.ink)
                        .lineLimit(1).layoutPriority(1)
                    if !folder.isEmpty {
                        Text(folder).font(textStyle.system(11, design: .monospaced)).foregroundStyle(.tertiary)
                            .lineLimit(1).truncationMode(.head)
                    }
                    Spacer(minLength: 6)
                    Text(file.members.joined(separator: ", ")).font(textStyle.system(11)).foregroundStyle(Semantic.secondaryInk)
                        .lineLimit(1)
                    if file.added + file.removed > 0 {
                        ChatPatchStatsLabel(stats: ChatPatchStats(added: file.added, removed: file.removed), size: textStyle.scaled(11))
                    }
                    Image(systemName: "chevron.right").font(textStyle.system(8.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                        .rotationEffect(.degrees(expanded ? 90 : 0)).opacity(hovering || expanded ? 1 : 0.4)
                }
                .padding(.horizontal, 10).padding(.vertical, textStyle.scaled(5))
                .background(hovering ? Semantic.raisedSurface : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(file.path)
            .accessibilityLabel(file.path + ", changed by " + file.members.joined(separator: ", "))
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                VStack(alignment: .leading, spacing: textStyle.scaled(6)) {
                    if file.diff.isEmpty {
                        Text("No textual diff was recorded for this file.").font(textStyle.system(11.5)).foregroundStyle(Semantic.secondaryInk)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) { PatchText(text: file.diff, size: textStyle.scaled(11)) }
                    }
                    HStack(spacing: 12) {
                        if ChatMeshLoader.isSupported(path: file.path) {
                            Button("Preview 3D") { ChatMeshViewer.shared.show(path: file.path, workspace: workspace) }
                                .buttonStyle(.plain).font(HubTheme.Typography.detail).foregroundStyle(Semantic.ink)
                                .accessibilityLabel("Preview \(file.path) in 3D viewer")
                        }
                        Button("Reveal in Finder") { chatReveal(file.path, in: workspace) }
                            .buttonStyle(.plain).font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
                    }
                }
                .padding(.horizontal, 10).padding(.bottom, textStyle.scaled(8))
            }
        }
    }
}
