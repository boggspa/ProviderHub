import AppKit
import SwiftUI

// The Chat window's transcript, the window's one main scroll: an eager stack
// over a paged window of the chat's segments that follows the latest by
// intent (ChatTranscriptScroll.swift), with its find bar and the row a failed
// turn leaves. It lives apart from ChatWindow.swift so the transcript and the
// composer can change independently.

private typealias Semantic = HubTheme.Semantic

/// Find in transcript. The typed text lives here rather than on the
/// transcript, so a keystroke redraws this bar instead of the whole eager
/// transcript. A search waits for typing to pause and needs two characters
/// unless Return asks for it; it scans a snapshot off the main thread, and
/// only a changed query jumps.
@MainActor
private struct ChatTranscriptFindBar: View {
    let model: ChatModel
    /// New rows refresh the matches without moving the reader.
    let entryCount: Int
    let focusRequest: Int
    let jump: (String) -> Void
    let close: () -> Void
    @State private var text = ""
    @State private var matches: [String] = []
    @State private var index = 0
    @State private var searchedQuery = ""
    @FocusState private var focused: Bool
    private static let minimumLength = 2

    private struct Key: Equatable { var query: String; var entryCount: Int }

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in transcript", text: $text).textFieldStyle(.plain)
                .focused($focused).onSubmit(submit)
            Text(status).font(.system(size: 11)).foregroundStyle(.secondary)
            Button { move(-1) } label: { Image(systemName: "chevron.up") }
                .disabled(matches.isEmpty).help("Previous match")
            Button { move(1) } label: { Image(systemName: "chevron.down") }
                .disabled(matches.isEmpty).help("Next match")
            Button { close() } label: { Image(systemName: "xmark") }
                .help("Close transcript search")
        }.buttonStyle(.plain).padding(10)
        .onExitCommand { close() }
        .onAppear { focused = true }
        .onChange(of: focusRequest) { _, _ in focused = true }
        .task(id: Key(query: query, entryCount: entryCount)) {
            let query = query
            guard !query.isEmpty, query.count >= Self.minimumLength || query == searchedQuery else {
                matches = []; index = 0; searchedQuery = ""
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await search(query)
        }
    }

    private var status: String {
        if query != searchedQuery {
            return !query.isEmpty && query.count < Self.minimumLength ? "Return to search" : ""
        }
        return matches.isEmpty ? "0 results" : "\(min(index + 1, matches.count)) of \(matches.count)"
    }

    private func submit() {
        let query = query
        guard !query.isEmpty else { return }
        if query == searchedQuery { move(1) } else { Task { await search(query) } }
    }

    private func move(_ amount: Int) {
        guard !matches.isEmpty else { return }
        index = (index + amount + matches.count) % matches.count
        jump(matches[index])
    }

    private func search(_ query: String) async {
        let snapshot = model.entries.map { entry in
            (entry.id, [entry.text, entry.summary ?? "", entry.detail ?? "", entry.memberName ?? ""])
        }
        let scan = Task.detached(priority: .userInitiated) { () -> [String]? in
            var found: [String] = []
            for (offset, (id, fields)) in snapshot.enumerated() {
                if offset % 64 == 0, Task.isCancelled { return nil }
                if fields.contains(where: { $0.localizedCaseInsensitiveContains(query) }) { found.append(id) }
            }
            return found
        }
        let result = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        guard let found = result, !Task.isCancelled, query == self.query else { return }
        if query == searchedQuery {
            // Same words, new rows: stay on the current match.
            let current = matches.indices.contains(index) ? matches[index] : nil
            matches = found
            index = current.flatMap { found.firstIndex(of: $0) } ?? min(index, max(found.count - 1, 0))
        } else {
            matches = found; searchedQuery = query; index = 0
            if let first = found.first { jump(first) }
        }
    }
}

@MainActor
struct ChatTranscript: View {
    @ObservedObject var model: ChatModel
    @State private var searching = false
    /// Bumped by Cmd-F so an open find bar takes focus again.
    @State private var searchFocusRequest = 0
    @State private var expanded: Set<String> = []
    /// Explicit open/closed choices per fold; a fold without one stays closed
    /// unless it holds a row the user expanded.
    @State private var foldChoice: [String: Bool] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatTextStyle) private var textStyle
    @StateObject private var follow = ChatTranscriptFollow()
    @State private var visibleSegmentLimit = 100
    /// Set by a jump to a row far above the tail: the rows around it, so the
    /// eager stack never lays out everything from there to the bottom.
    @State private var jumpWindow: JumpWindow?
    private struct JumpWindow: Equatable { var anchor: String; var before = 60; var after = 60 }
    private let bottomID = "chat-transcript-bottom"
    /// How far back a jump may still page the tail rather than open a window.
    private static let jumpPagingReach = 200
    /// The transcript as it stood when following paused, so Latest can say
    /// that more has arrived since.
    @State private var pausedVersion: UInt64 = 0
    @Environment(\.chatScrollerInset) private var scrollerInset
    /// The scroll view's own frame, scroller included, for the inset probe.
    fileprivate static let viewport = "chat-transcript-viewport"

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
            if searching {
                ChatTranscriptFindBar(model: model, entryCount: model.entries.count, focusRequest: searchFocusRequest,
                                      jump: { jump(to: $0, proxy: proxy) }, close: { searching = false })
            }
            ScrollView {
                content(proxy).background(ChatTranscriptScrollObserver(follow: follow))
                    .background(ChatScrollerInsetProbe())
            }
            .coordinateSpace(.named(Self.viewport))
            .onChange(of: model.transcriptVersion) { _, _ in scrollToEnd(proxy) }
            // Back at the latest activity, history paged in for reading goes
            // again, so the eager stack stays one page tall while it streams.
            .onChange(of: follow.followsLatest) { _, follows in if follows { visibleSegmentLimit = 100; jumpWindow = nil } }
            .onChange(of: follow.followsLatest) { _, follows in if !follows { pausedVersion = model.transcriptVersion } }
            .onChange(of: jumpWindow) { _, window in follow.holdsAboveLatest = window != nil }
            .onChange(of: model.jumpRequest) { _, request in
                if let request { jump(to: request.id, proxy: proxy) }
            }
            .onChange(of: model.selectedID) { _, _ in
                visibleSegmentLimit = 100; jumpWindow = nil; follow.resume()
                scrollToEnd(proxy)
            }
            .onAppear {
                if let request = model.jumpRequest {
                    DispatchQueue.main.async { jump(to: request.id, proxy: proxy) }
                } else { scrollToEnd(proxy) }
            }
            .onDisappear { follow.cancel() }
            // A chat with no turns yet says what it would do, in the middle
            // of the room above the composer.
            .overlay {
                if model.entries.isEmpty {
                    ChatInvitation(model: model).padding(.trailing, scrollerInset.wrappedValue).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) { latest(proxy) }
            }
            .background {
                Button("Find in transcript") { searching = true; searchFocusRequest += 1 }
                    .keyboardShortcut(model.hasPaneFocus ? KeyboardShortcut("f", modifiers: .command) : nil)
                    .frame(width: 0, height: 0).opacity(0)
            }
        }
    }

    /// Back to the latest activity, while following is paused: a round button
    /// over the foot of the column, with a dot in the chat's accent once more
    /// has arrived than was there when the reader left.
    private func latest(_ proxy: ScrollViewProxy) -> some View {
        let unseen = model.transcriptVersion != pausedVersion
        return ZStack {
            if !follow.followsLatest {
                Button {
                    jumpWindow = nil; follow.resume(); scrollToEnd(proxy)
                } label: {
                    Image(systemName: "arrow.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(Semantic.ink)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(.regularMaterial).chatElevation())
                        .overlay(Circle().strokeBorder(Semantic.hairline, lineWidth: 1))
                        .overlay(alignment: .topTrailing) {
                            if unseen { Circle().fill(model.activeAccent).frame(width: 7, height: 7).offset(x: -2, y: 2) }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain).help("Latest")
                .accessibilityLabel("Go to latest activity").accessibilityValue(unseen ? "New activity" : "")
                .transition(.opacity)
            }
        }
        .padding(.bottom, 10).padding(.trailing, scrollerInset.wrappedValue)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: follow.followsLatest)
    }

    private func content(_ proxy: ScrollViewProxy) -> some View {
        let liveEntryIDs = model.streamingEntryIDs()
        // While a turn runs its close-out waits; it appears once the turn ends.
        let segments = ChatTranscriptSegment<ChatEntry>.outline(model.entries, open: model.busy) {
            liveEntryIDs.contains($0.id)
        }
        // Streaming belongs to a member's current section, which can sit
        // above sections opened by peers. Do not assume the bottom row is live.
        var liveSpeakers: Set<String> = []
        var currentSpeaker: String?
        for segment in segments {
            switch segment.content {
            case .speaker: currentSpeaker = segment.id
            case .entry(let entry):
                if liveEntryIDs.contains(entry.id), let currentSpeaker { liveSpeakers.insert(currentSpeaker) }
            case .fold(let entries):
                if entries.contains(where: { liveEntryIDs.contains($0.id) }), let currentSpeaker { liveSpeakers.insert(currentSpeaker) }
            case .changes: currentSpeaker = nil
            }
        }
        if model.team?.enabled != true, model.busy, let speaker = segments.last(where: \.isSpeaker) {
            liveSpeakers.insert(speaker.id)
        }
        let anchor = jumpWindow.flatMap { window in segments.firstIndex { $0.id == window.anchor } }
        let visible: [ChatTranscriptSegment<ChatEntry>], hasEarlier: Bool, hasLater: Bool
        if let jumpWindow, let anchor {
            (visible, hasEarlier, hasLater) = ChatTranscriptSegment<ChatEntry>.visibleWindow(
                segments, around: anchor, before: jumpWindow.before, after: jumpWindow.after, liveEntryIDs: liveEntryIDs)
        } else {
            visible = ChatTranscriptSegment<ChatEntry>.visibleTail(segments, limit: visibleSegmentLimit, liveEntryIDs: liveEntryIDs)
            (hasEarlier, hasLater) = (segments.count > visibleSegmentLimit, false)
        }
        // Eager, not lazy: a lazy stack only estimates the height of rows it
        // has not drawn, so when a Team member's section above the viewport
        // shrinks or leaves the tail, the viewport can land past the rows it
        // drew and show nothing until a scroll makes it measure again, and a
        // follow aimed at the estimated end stops short of it. The tail is
        // paged, so every row it holds is measured exactly.
        return VStack(alignment: .leading, spacing: 0) {
            if hasEarlier {
                Button("Load earlier messages") {
                    follow.pause()
                    if jumpWindow != nil { jumpWindow?.before += 100 } else { visibleSegmentLimit += 100 }
                    // Rows arrive above the one being read; keep it in place.
                    if let first = visible.first?.id { DispatchQueue.main.async { proxy.scrollTo(first, anchor: .top) } }
                }
                .frame(maxWidth: .infinity).padding(.bottom, 16)
            }
            ForEach(visible) { segment in
                Group {
                    switch segment.content {
                    case .speaker(let entry):
                        ChatSpeakerHeader(member: entry.memberName, time: entry.time, label: model.label(for: entry.route),
                                          presentation: model.route(named: entry.route)?.presentation,
                                          accent: model.accent(for: entry.route), live: liveSpeakers.contains(segment.id))
                    case .entry(let entry): row(entry, after: segment.previousSpeaker, liveEntryIDs: liveEntryIDs)
                    case .fold(let entries):
                        fold(entries, live: model.team?.enabled == true
                             ? entries.contains { liveEntryIDs.contains($0.id) }
                             : model.busy && segment.id == segments.last?.id, liveEntryIDs: liveEntryIDs)
                    case .changes(let entries):
                        ChatTurnChangesRow(entries: entries, workspace: model.selected?.workspace) { expandedBinding($0) }
                    }
                }
                .padding(.top, gap(segment.spacing))
            }
            if hasLater {
                // Rows arrive below the one being read, so nothing moves. A
                // window that would reach the bottom becomes the tail again,
                // so scrolling to the end can resume following.
                Button("Load later messages") {
                    guard let window = jumpWindow, let anchor else { return }
                    if anchor + window.after + 101 >= segments.count {
                        visibleSegmentLimit = segments.count - max(0, anchor - window.before)
                        jumpWindow = nil
                    } else { jumpWindow?.after += 100 }
                }
                    .frame(maxWidth: .infinity).padding(.top, 16)
            }
            // Headroom: the follow target is this spacer's bottom edge, so the
            // newest row sits a little above the composer instead of against
            // it. Growing the spacer moves nothing else: scrollToEnd still
            // anchors the same id, and the observer still measures the
            // document's end, so following engages and disengages as before.
            Color.clear.frame(height: textStyle.scaled(36)).id(bottomID)
        }
        .frame(maxWidth: textStyle.scaled(760)).frame(maxWidth: .infinity)
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 4)
        .environment(\.chatLabelsUser, labelsUser)
    }

    /// The user's bubble names its speaker wherever members' words interleave
    /// with it: while a Team is on, and over turns a Team took before it went
    /// off. A solo chat's bubble is only the message.
    private var labelsUser: Bool {
        model.team?.enabled == true || model.entries.contains { $0.memberName?.isEmpty == false }
    }

    /// Wide between speakers, tight inside one speaker's block.
    private func gap(_ spacing: ChatTranscriptSegment<ChatEntry>.Spacing) -> CGFloat {
        switch spacing {
        case .none: return 0
        case .speaker: return textStyle.scaled(26)
        case .header: return textStyle.scaled(6)
        case .item: return textStyle.scaled(6)
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        follow.request { proxy.scrollTo(bottomID, anchor: .bottom) }
    }

    /// Show the segment holding an entry: its own row, or the fold it sits
    /// in, which opens so the row is visible. A row within reach of the tail
    /// pages the tail out to it; one further back gets a window of its own
    /// rather than everything below it. The user asked for this position, so
    /// following pauses as it does for a manual scroll; Latest resumes it.
    private func jump(to entryID: String, proxy: ScrollViewProxy) {
        let liveEntryIDs = model.streamingEntryIDs()
        let segments = ChatTranscriptSegment<ChatEntry>.outline(model.entries, open: model.busy) { liveEntryIDs.contains($0.id) }
        guard let index = segments.firstIndex(where: { segment in
            switch segment.content {
            case .entry(let entry): return entry.id == entryID
            case .fold(let entries): return entries.contains { $0.id == entryID }
            case .changes(let entries): return entries.contains { $0.id == entryID }
            default: return false
            }
        }) else { return }
        let target = segments[index].id
        var inFold = false
        follow.pause()
        expanded.insert(entryID)
        if case .fold = segments[index].content { foldChoice[target] = true; inFold = true }
        if let window = jumpWindow, let anchor = segments.firstIndex(where: { $0.id == window.anchor }),
           (anchor - window.before)...(anchor + window.after) ~= index {
            // Already on screen in the current window.
        } else if segments.count - index <= max(visibleSegmentLimit, Self.jumpPagingReach) {
            jumpWindow = nil
            visibleSegmentLimit = max(visibleSegmentLimit, segments.count - index + 20)
        } else {
            jumpWindow = JumpWindow(anchor: target)
        }
        func scroll(to id: String) {
            if reduceMotion { proxy.scrollTo(id, anchor: .center) }
            else { withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) } }
        }
        // After the paging and fold state above have laid out: the segment
        // first, then, once an opened fold has its rows, the row itself, so a
        // tall fold never leaves the current row off screen.
        DispatchQueue.main.async {
            scroll(to: target)
            if inFold { DispatchQueue.main.async { scroll(to: entryID) } }
        }
    }

    @ViewBuilder private func row(_ entry: ChatEntry, after speaker: ChatEntry? = nil, liveEntryIDs: Set<String>) -> some View {
        let last = entry.id == model.entries.last?.id
        let live = model.busy && entry.detail == "Running…"
        let canPin = model.team?.enabled == true && model.connected && ["user", "assistant", "tool"].contains(entry.kind)
            && !live && (!entry.text.isEmpty || entry.detail?.isEmpty == false)
        let canReact = model.connected && ["user", "assistant"].contains(entry.kind) && !liveEntryIDs.contains(entry.id)
            && (!entry.text.isEmpty || entry.attachments?.isEmpty == false)
        let react: ((String, Bool) -> Void)? = canReact ? { emoji, mine in model.react(entry, emoji: emoji, remove: mine) } : nil
        Group {
        switch entry.kind {
        case "user":
            UserRow(entry: entry, accent: { model.accent(for: $0) }, onReact: react)
        case "assistant":
            AssistantRow(entry: entry, accent: model.accent(for: entry.route), streaming: liveEntryIDs.contains(entry.id),
                         onReact: react, mentionAccent: { model.accent(for: $0) })
        case "question":
            // A pending question is drawn by the pinned stack above the
            // composer, so it is not drawn twice. The answered ones stay in
            // the transcript: they are the record of what was asked.
            if let question = entry.question, question.status != "pending" {
                ChatQuestionCard(question: question, accent: model.accent(for: entry.route), enabled: model.connected) { answers, dismiss in
                    model.answerQuestion(question, answers: answers, dismiss: dismiss)
                }
            }
        case "tool":
            if let ids = entry.agentIDs, !ids.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ToolRow(entry: entry, accent: model.accent(for: entry.route), expanded: expandedBinding(entry.id), workspace: entry.workspace ?? model.selected?.workspace, onInspect: {
                        model.inspectedAgentID = nil; model.showInspector(.agents)
                    }, running: model.agents.contains { ids.contains($0.id) && $0.busy }, live: live)
                    // Under the tool row's text, past its glyph, as its details are.
                    ChatParallelLanes(model: model, agentIDs: ids).padding(.leading, textStyle.scaled(22))
                }
            } else if let agentID = entry.agentID {
                ToolRow(entry: entry, accent: model.accent(for: entry.route), expanded: expandedBinding(entry.id), workspace: model.selected?.workspace, onInspect: {
                    model.inspectedAgentID = agentID; model.showInspector(.agents)
                }, running: model.agents.first { $0.id == agentID }?.busy == true, live: live)
            } else {
                ToolRow(entry: entry, accent: model.accent(for: entry.route), expanded: expandedBinding(entry.id),
                        workspace: entry.workspace ?? model.selected?.workspace, live: live)
            }
        case "error":
            ErrorRow(entry: entry, canRetry: last && !model.busy && model.connected) { model.retry() }
        default:
            NoticeRow(entry: entry, member: speaker?.memberName)
        }
        }
        .environment(\.chatBlackboardPin, canPin ? { pinEntry(entry) } : nil)
        .environment(\.chatReact, canReact ? { emoji in model.react(entry, emoji: emoji) } : nil)
        .environment(\.chatWorkspace, entry.workspace ?? model.selected?.workspace)
        .contextMenu {
            if canReact {
                Menu("React") {
                    ForEach(chatReactionTapbacks, id: \.self) { emoji in
                        Button(emoji) { model.react(entry, emoji: emoji) }
                    }
                }
            }
            if canPin {
                Button("Pin to Blackboard") { pinEntry(entry) }
            }
        }
    }

    private func pinEntry(_ entry: ChatEntry) {
        let source = entry.kind == "tool" ? (entry.detail?.isEmpty == false ? entry.detail! : entry.text) : entry.text
        // Keep an exact bounded prefix; the worker retains the source ID.
        var body = ""
        for character in source {
            if (body + String(character)).utf8.count > 1500 { break }
            body.append(character)
        }
        model.postToBlackboard(key: "quote-" + entry.id.lowercased(), body: body, category: "note", quote: entry.id)
    }

    private func expandedBinding(_ id: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) }, set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } })
    }

    /// A run of local tool rows behind one disclosure. It opens only by hand
    /// (or a jump to a row inside it): opening a live run on each call and
    /// closing it between rounds made busy Team transcripts jump. Collapsed
    /// and live, the header carries the counts and latest step, so progress
    /// updates in place. A row the user expanded before the run folded keeps
    /// it open. Open, the steps hang from a hairline under the header's glyphs.
    @ViewBuilder private func fold(_ entries: [ChatEntry], live: Bool, liveEntryIDs: Set<String>) -> some View {
        let id = ChatTranscriptSegment<ChatEntry>.foldID(entries)
        let open = foldChoice[id] ?? entries.contains { expanded.contains($0.id) }
        ChatFoldHoverGroup(open: open) { hovering in
            VStack(alignment: .leading, spacing: textStyle.scaled(4)) {
                Button {
                    if reduceMotion { foldChoice[id] = !open } else { withAnimation(.easeInOut(duration: 0.15)) { foldChoice[id] = !open } }
                } label: {
                    ChatFoldHeader(entries: entries, live: live, open: open, accent: model.accent(for: entries.first?.route ?? ""), hovering: hovering)
                }
                .buttonStyle(.plain)
                .accessibilityLabel((live ? "Working, " : "Worked, ") + ChatToolDisplay.activity(entries.map(\.tool)))
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                if open {
                    // Each row is a scroll target of its own, so a jump from the
                    // activity strip lands on the row, not the fold's centre.
                    VStack(alignment: .leading, spacing: textStyle.scaled(2)) { ForEach(entries) { entry in row(entry, liveEntryIDs: liveEntryIDs).id(entry.id) } }
                        .padding(.leading, textStyle.scaled(18))
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Semantic.hairline).frame(width: 1).padding(.leading, textStyle.scaled(7)).padding(.vertical, 2)
                        }
                }
            }
        }
    }
}

/// Measures the room a legacy scroller takes beside the transcript's rows:
/// the scroll view's own width less the width its content is laid out in.
/// Nothing with an overlay scroller, about 15 points with "Always" showing.
private struct ChatScrollerInsetProbe: View {
    @Environment(\.chatScrollerInset) private var inset
    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.bounds(of: .named(ChatTranscript.viewport))?.width ?? proxy.size.width
            Color.clear.onChange(of: max(0, (viewport - proxy.size.width).rounded()), initial: true) { _, value in
                inset.wrappedValue = value
            }
        }
    }
}

private struct ErrorRow: View {
    var entry: ChatEntry
    var canRetry: Bool
    var retry: () -> Void
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(textStyle.system(11)).foregroundStyle(Semantic.approvalYolo).padding(.top, 2)
            Text(entry.text).font(textStyle.system(13)).foregroundStyle(Semantic.ink).textSelection(.enabled)
            Spacer(minLength: 0)
            if canRetry {
                Button("Retry", action: retry).controlSize(.small)
                    .help("Resume from the last recorded result")
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }
}
