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
        .onAppear {
            focused = true
            if model.hasEarlierEntries { model.loadEarlierEntries(all: true) }
        }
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
private final class ChatTranscriptOutlineCache: ObservableObject {
    struct Entry {
        var version: UInt64
        var entryCount: Int
        var busy: Bool
        var live: Set<String>
        var segments: [ChatTranscriptSegment<ChatEntry>]
        var liveSpeakers: Set<String>
        var hasMemberNames: Bool
    }
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private static let limit = 8

    func cachedHasMemberNames(chatID: String?, version: UInt64) -> Bool? {
        guard let cached = entries[chatID ?? ""], cached.version == version else { return nil }
        return cached.hasMemberNames
    }

    private static func computeLiveSpeakers(in segments: [ChatTranscriptSegment<ChatEntry>], live: Set<String>) -> Set<String> {
        guard !live.isEmpty else { return [] }
        var speakers: Set<String> = []
        var currentSpeaker: String?
        for segment in segments {
            switch segment.content {
            case .speaker: currentSpeaker = segment.id
            case .entry(let entry):
                if live.contains(entry.id), let currentSpeaker { speakers.insert(currentSpeaker) }
            case .fold(let rows):
                if rows.contains(where: { live.contains($0.id) }), let currentSpeaker { speakers.insert(currentSpeaker) }
            case .changes: currentSpeaker = nil
            }
        }
        return speakers
    }

    private static func structurallyEquivalentForTextDelta(_ old: ChatEntry, _ updated: ChatEntry) -> Bool {
        old.id == updated.id
            && old.kind == updated.kind
            && old.route == updated.route
            && old.memberID == updated.memberID
            && old.memberName == updated.memberName
            && old.tool == updated.tool
            && old.recorded == updated.recorded
            && old.isError == updated.isError
            && old.changedFiles == updated.changedFiles
            && old.hasAttachments == updated.hasAttachments
            && old.reasoningSummary == updated.reasoningSummary
            && old.detail == updated.detail
            && old.summary == updated.summary
            && (old.reactions?.count ?? 0) == (updated.reactions?.count ?? 0)
            && old.text.isEmpty == updated.text.isEmpty
    }

    func resolve(chatID: String?, entries items: [ChatEntry], version: UInt64, busy: Bool,
                 live: Set<String>, deltaEntryID: String? = nil, deltaVersion: UInt64 = 0)
        -> (segments: [ChatTranscriptSegment<ChatEntry>], liveSpeakers: Set<String>, hasMemberNames: Bool) {
        let key = chatID ?? ""
        if var cached = entries[key], cached.busy == busy, cached.live == live {
            if cached.version == version {
                if let index = order.firstIndex(of: key), index != order.count - 1 {
                    order.remove(at: index); order.append(key)
                }
                return (cached.segments, cached.liveSpeakers, cached.hasMemberNames)
            }
            // Only the last delta is identified. If a render skipped versions,
            // other speakers or a snapshot may also have changed.
            if !key.isEmpty, cached.version &+ 1 == version, deltaVersion == version, cached.entryCount == items.count,
               let deltaID = deltaEntryID,
               let itemIndex = items.lastIndex(where: { $0.id == deltaID }),
               let segIndex = cached.segments.lastIndex(where: {
                   if case .entry(let e) = $0.content { return e.id == deltaID }
                   return false
               }),
               case .entry(let existing) = cached.segments[segIndex].content,
               Self.structurallyEquivalentForTextDelta(existing, items[itemIndex]) {
                // Release the dictionary's copy so the buffer can be edited in place.
                entries[key] = nil
                let seg = cached.segments[segIndex]
                cached.segments[segIndex] = ChatTranscriptSegment(content: .entry(items[itemIndex]),
                                                                  spacing: seg.spacing,
                                                                  previousSpeaker: seg.previousSpeaker)
                cached.version = version
                entries[key] = cached
                return (cached.segments, cached.liveSpeakers, cached.hasMemberNames)
            }
        }
        let segments = ChatTranscriptSegment<ChatEntry>.outline(items, open: busy) { live.contains($0.id) }
        let liveSpeakers = Self.computeLiveSpeakers(in: segments, live: live)
        let hasMemberNames = items.contains { $0.memberName?.isEmpty == false }
        if !key.isEmpty {
            entries[key] = Entry(version: version, entryCount: items.count, busy: busy, live: live,
                                 segments: segments, liveSpeakers: liveSpeakers, hasMemberNames: hasMemberNames)
            order.removeAll { $0 == key }
            order.append(key)
            while order.count > Self.limit {
                let oldest = order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
        }
        return (segments, liveSpeakers, hasMemberNames)
    }
}

/// Session-local disclosure choices outlive row regrouping, paging and chat switches.
@MainActor
final class ChatTranscriptDisclosures: ObservableObject {
    struct Choices {
        var expanded: Set<String> = []
        var openFolds: Set<String> = []
        // Children already expanded when the user explicitly collapsed the fold.
        var hiddenChildren: [String: Set<String>] = [:]

        mutating func setExpanded(_ child: String, open: Bool, inFold fold: String? = nil) {
            // Toggling a visible child leaves its enclosing disclosure open.
            if let fold { openFolds.insert(fold) }
            if open { expanded.insert(child) } else { expanded.remove(child) }
        }

        func isOpen(_ fold: String, children: [String]) -> Bool {
            openFolds.contains(fold) || children.contains {
                expanded.contains($0) && hiddenChildren[fold]?.contains($0) != true
            }
        }

        mutating func setFold(_ fold: String, open: Bool, children: [String]) {
            if open {
                openFolds.insert(fold)
                hiddenChildren.removeValue(forKey: fold)
            } else {
                openFolds.remove(fold)
                hiddenChildren[fold] = expanded.intersection(children)
            }
        }
    }
    @Published var chats: [String: Choices] = [:]
}

@MainActor
struct ChatTranscript: View {
    @ObservedObject var model: ChatModel
    @ObservedObject private var textUpdates: ChatModel.TranscriptTextUpdates
    @State private var searching = false
    /// Bumped by Cmd-F so an open find bar takes focus again.
    @State private var searchFocusRequest = 0
    @ObservedObject private var disclosures: ChatTranscriptDisclosures
    private var chatKey: String { model.stateChatID ?? "" }
    private var choices: ChatTranscriptDisclosures.Choices { disclosures.chats[chatKey] ?? .init() }

    init(model: ChatModel) {
        self.model = model
        self.textUpdates = model.transcriptTextUpdates
        self.disclosures = model.transcriptDisclosures
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatTextStyle) private var textStyle
    @StateObject private var follow = ChatTranscriptFollow()
    @StateObject private var outlineCache = ChatTranscriptOutlineCache()
    /// The run of the outline the eager stack holds: the latest page while
    /// following, held still while the reader reads history and grown as they
    /// near either end of it, or around a row they jumped to, so the stack
    /// never lays out everything from there to the bottom.
    @State private var window = ChatTranscriptWindow()
    private let bottomID = "chat-transcript-bottom"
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
                content().background(ChatScrollerInsetProbe())
            }
            .coordinateSpace(.named(Self.viewport))
            .onChange(of: model.transcriptVersion) { _, _ in scrollToEnd(proxy) }
            // Back at the latest activity, history paged in for reading goes
            // again, so the eager stack stays one page tall while it streams.
            // Away from it the window holds still: rows that arrive below
            // never push one out of the top of what is being read.
            .onChange(of: follow.followsLatest) { _, follows in window = follows ? ChatTranscriptWindow() : window.held(in: outline()) }
            .onChange(of: follow.followsLatest) { _, follows in if !follows { pausedVersion = model.transcriptVersion } }
            .onChange(of: model.jumpRequest) { _, request in
                if let request { jump(to: request.id, proxy: proxy) }
            }
            .onChange(of: model.selectedID) { _, _ in
                window = ChatTranscriptWindow(); follow.resume()
                scrollToEnd(proxy)
            }
            .onChange(of: model.entries.first?.id) { oldID, newID in
                // Older server-paged rows prepended above a held window stay out of
                // the viewport until the window grows; if the window was pinned at the
                // top waiting for them, pull the next chunk in smoothly.
                guard oldID != nil, oldID != newID, window.start != .tail else { return }
                let segs = outline()
                if let grown = window.earlier(in: segs), window.range(in: segs).lowerBound > 0 {
                    window = grown
                }
            }
            .onAppear {
                if let request = model.jumpRequest {
                    DispatchQueue.main.async { jump(to: request.id, proxy: proxy) }
                } else { scrollToEnd(proxy) }
            }
            .onDisappear { follow.cancel() }
            // A chat with no turns yet says what it would do, in the middle
            // of the room above the composer. The New Thread room keeps the
            // transcript off screen and centres its own welcome, so this
            // only shows while history is still on its way.
            .overlay {
                if model.entries.isEmpty, !model.isNewThread {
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
                    follow.resume(); scrollToEnd(proxy)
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

    /// The chat's rows as the transcript draws them. While a turn runs its
    /// close-out waits; it appears once the turn ends.
    private func outline(_ liveEntryIDs: Set<String>? = nil) -> [ChatTranscriptSegment<ChatEntry>] {
        let live = liveEntryIDs ?? model.streamingEntryIDs()
        return outlineCache.resolve(chatID: model.stateChatID, entries: model.entries,
                                    version: model.transcriptVersion, busy: model.busy, live: live,
                                    deltaEntryID: model.lastDeltaEntryID, deltaVersion: model.lastDeltaVersion).segments
    }

    private func content() -> some View {
        let liveEntryIDs = model.streamingEntryIDs()
        let resolved = outlineCache.resolve(chatID: model.stateChatID, entries: model.entries,
                                            version: model.transcriptVersion, busy: model.busy, live: liveEntryIDs,
                                            deltaEntryID: model.lastDeltaEntryID, deltaVersion: model.lastDeltaVersion)
        let segments = resolved.segments
        // Streaming belongs to a member's current section, which can sit
        // above sections opened by peers. Do not assume the bottom row is live.
        var liveSpeakers = resolved.liveSpeakers
        if model.team?.enabled != true, model.busy, let speaker = segments.last(where: \.isSpeaker) {
            liveSpeakers.insert(speaker.id)
        }
        let shown = window.visible(segments, liveEntryIDs: liveEntryIDs)
        // Grown only once held; the probe asks while the reader is away from
        // the latest and nears either end. Also prefetch older server pages
        // ahead of the top of the currently loaded slice.
        let canFetchEarlier = model.hasEarlierEntries && !model.loadingEarlierEntries
        let earlier: (() -> Void)?
        if window.start == .tail {
            earlier = (!shown.hasEarlier && canFetchEarlier) ? { model.loadEarlierEntries() } : nil
        } else if shown.hasEarlier || canFetchEarlier {
            earlier = {
                let grown = window.earlier(in: segments)
                if let grown { window = grown }
                let targetWindow = grown ?? window
                if canFetchEarlier && targetWindow.range(in: segments).lowerBound <= 50 {
                    model.loadEarlierEntries()
                }
            }
        } else {
            earlier = nil
        }
        let later: (() -> Void)? = shown.hasLater ? { if let grown = window.later(in: segments) { window = grown } } : nil
        // Eager, not lazy: a lazy stack only estimates the height of rows it
        // has not drawn, so when a Team member's section above the viewport
        // shrinks or leaves the tail, the viewport can land past the rows it
        // drew and show nothing until a scroll makes it measure again, and a
        // follow aimed at the estimated end stops short of it. The window is
        // paged, so every row it holds is measured exactly.
        let lastEntryID = model.entries.last?.id
        let lastSegmentID = segments.last?.id
        var shared = ChatTranscriptRowKey.Shown()
        shared.chatID = model.stateChatID
        shared.busy = model.busy; shared.connected = model.connected; shared.team = model.team?.enabled == true
        shared.workspace = model.selected?.workspace
        shared.style = [textStyle.size, textStyle.zoom]; shared.font = textStyle.selection + "\u{1F}" + textStyle.customName
        shared.reduceMotion = reduceMotion
        let common = shared
        let disclosureChoices = choices
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(shown.segments) { segment in
                Group {
                    switch segment.content {
                    case .speaker(let entry):
                        // Values only, so SwiftUI passes over it while they hold.
                        ChatSpeakerHeader(member: entry.memberName, time: entry.time, label: model.label(for: entry.route),
                                          presentation: model.route(named: entry.route)?.presentation,
                                          accent: model.accent(for: entry.route), live: liveSpeakers.contains(segment.id))
                    case .entry(let entry):
                        ChatTranscriptRowBox(key: rowKey([entry], common, disclosureChoices, after: segment.previousSpeaker, liveEntryIDs: liveEntryIDs, last: lastEntryID)) {
                            row(entry, after: segment.previousSpeaker, liveEntryIDs: liveEntryIDs)
                        }.equatable()
                    case .fold(let entries):
                        let live = common.team
                            ? entries.contains { liveEntryIDs.contains($0.id) }
                            : common.busy && segment.id == lastSegmentID
                        ChatTranscriptRowBox(key: rowKey(entries, common, disclosureChoices, liveEntryIDs: liveEntryIDs, last: lastEntryID, fold: segment.id, live: live)) {
                            fold(entries, live: live, liveEntryIDs: liveEntryIDs)
                        }.equatable()
                    case .changes(let entries):
                        ChatTranscriptRowBox(key: rowKey(entries, common, disclosureChoices, liveEntryIDs: liveEntryIDs, last: lastEntryID)) {
                            ChatTurnChangesRow(entries: entries, workspace: common.workspace) { expandedBinding($0) }
                        }.equatable()
                    }
                }
                .padding(.top, gap(segment.spacing))
                .background(alignment: .top) {
                    ChatTranscriptRowMark(follow: follow, holds: !shown.borrowed.contains(segment.id)).frame(height: 0)
                }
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
        .background(ChatTranscriptScrollObserver(follow: follow, earlier: earlier, later: later))
    }

    /// What a segment's rows draw from the model and from this view, beside
    /// their entries: ChatTranscriptRowBox redraws them only when it changes.
    private func rowKey(_ entries: [ChatEntry], _ common: ChatTranscriptRowKey.Shown, _ choices: ChatTranscriptDisclosures.Choices,
                        after speaker: ChatEntry? = nil, liveEntryIDs: Set<String>, last: String?,
                        fold: String? = nil, live: Bool = false) -> ChatTranscriptRowKey {
        var shown = common
        shown.speaker = speaker?.memberName
        for entry in entries {
            // Its own route's colour, then those of routes its @mentions and reactions name.
            shown.accents.append(model.accent(for: entry.route))
            for route in (entry.mentions ?? []).map(\.route) + (entry.reactions ?? []).compactMap(\.route) {
                shown.accents.append(model.accent(for: route))
            }
            if liveEntryIDs.contains(entry.id) { shown.streaming.insert(entry.id) }
            if choices.expanded.contains(entry.id) { shown.expanded.insert(entry.id) }
            if let ids = entry.agentIDs, !ids.isEmpty {
                shown.running.append(model.agents.contains { ids.contains($0.id) && $0.busy })
            } else if let agentID = entry.agentID {
                shown.running.append(model.agents.first { $0.id == agentID }?.busy == true)
            }
        }
        shown.last = entries.contains { $0.id == last }
        shown.foldChoice = fold.map { choices.isOpen($0, children: entries.map(\.id)) }
        shown.live = live
        return ChatTranscriptRowKey(entries: entries, shown: shown)
    }

    /// The user's bubble names its speaker wherever members' words interleave
    /// with it: while a Team is on, and over turns a Team took before it went
    /// off. A solo chat's bubble is only the message.
    private var labelsUser: Bool {
        if let cached = outlineCache.cachedHasMemberNames(chatID: model.stateChatID, version: model.transcriptVersion) {
            return model.team?.enabled == true || cached
        }
        return model.team?.enabled == true || model.entries.contains { $0.memberName?.isEmpty == false }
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
    /// rather than everything below it, which grows as the reader moves. The
    /// user asked for this position, so following pauses as it does for a
    /// manual scroll; Latest resumes it.
    private func jump(to entryID: String, proxy: ScrollViewProxy) {
        let segments = outline()
        guard let index = segments.firstIndex(where: { segment in
            switch segment.content {
            case .entry(let entry): return entry.id == entryID
            case .fold(let entries): return entries.contains { $0.id == entryID }
            case .changes(let entries): return entries.contains { $0.id == entryID }
            default: return false
            }
        }) else {
            if model.hasEarlierEntries { model.loadEarlierEntries(target: entryID) }
            return
        }
        let target = segments[index].id
        var inFold = false
        follow.pause()
        disclosures.chats[chatKey, default: .init()].expanded.insert(entryID)
        if case .fold(let entries) = segments[index].content {
            disclosures.chats[chatKey, default: .init()].setFold(target, open: true, children: entries.map(\.id))
            inFold = true
        }
        window = window.around(index, in: segments)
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

    @ViewBuilder private func row(_ entry: ChatEntry, after speaker: ChatEntry? = nil, liveEntryIDs: Set<String>, inFold fold: String? = nil) -> some View {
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
                         reasoningExpansion: expandedBinding(entry.id, inFold: fold), onReact: react, mentionAccent: { model.accent(for: $0) })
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
                    ToolRow(entry: entry, accent: model.accent(for: entry.route), expanded: expandedBinding(entry.id, inFold: fold), workspace: entry.workspace ?? model.selected?.workspace, onInspect: {
                        model.inspectedAgentID = nil; model.showInspector(.agents)
                    }, running: model.agents.contains { ids.contains($0.id) && $0.busy }, live: live)
                    // Under the tool row's text, past its glyph, as its details are.
                    ChatParallelLanes(model: model, agentIDs: ids).padding(.leading, textStyle.scaled(22))
                }
            } else if let agentID = entry.agentID {
                ToolRow(entry: entry, accent: model.accent(for: entry.route), expanded: expandedBinding(entry.id, inFold: fold), workspace: model.selected?.workspace, onInspect: {
                    model.inspectedAgentID = agentID; model.showInspector(.agents)
                }, running: model.agents.first { $0.id == agentID }?.busy == true, live: live)
            } else {
                ToolRow(entry: entry, accent: model.accent(for: entry.route), expanded: expandedBinding(entry.id, inFold: fold),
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

    private func expandedBinding(_ id: String, inFold fold: String? = nil) -> Binding<Bool> {
        let key = chatKey
        return Binding(get: { disclosures.chats[key]?.expanded.contains(id) == true }, set: { open in
            disclosures.chats[key, default: .init()].setExpanded(id, open: open, inFold: fold)
        })
    }

    /// A run of local tool rows behind one disclosure. It opens only by hand
    /// (or a jump to a row inside it): opening a live run on each call and
    /// closing it between rounds made busy Team transcripts jump. Collapsed
    /// and live, the header carries the counts and latest step, so progress
    /// updates in place. A row the user expanded before the run folded keeps
    /// it open. Open, the steps hang from a hairline under the header's glyphs.
    @ViewBuilder private func fold(_ entries: [ChatEntry], live: Bool, liveEntryIDs: Set<String>) -> some View {
        let id = ChatTranscriptSegment<ChatEntry>.foldID(entries)
        let children = entries.map(\.id)
        let open = choices.isOpen(id, children: children)
        ChatFoldHoverGroup(open: open) { hovering in
            VStack(alignment: .leading, spacing: textStyle.scaled(4)) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                        disclosures.chats[chatKey, default: .init()].setFold(id, open: !open, children: children)
                    }
                } label: {
                    ChatFoldHeader(entries: entries, live: live, open: open, accent: model.accent(for: entries.first?.route ?? ""), hovering: hovering)
                }
                .buttonStyle(.plain)
                .accessibilityLabel((live ? "Working, " : "Worked, ") + ChatToolFoldSummary.activity(entries))
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                if open {
                    // Each row is a scroll target of its own, so a jump from the
                    // activity strip lands on the row, not the fold's centre.
                    VStack(alignment: .leading, spacing: textStyle.scaled(2)) { ForEach(entries) { entry in row(entry, liveEntryIDs: liveEntryIDs, inFold: id).id(entry.id) } }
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

/// One segment's rows, redrawn only when what they show changes. The rows
/// take closures, which never compare equal, so without this every update of
/// the transcript (each streamed word, each step the window grows) rebuilt
/// every row the window holds and updated every text view in them: four
/// times the work of a streamed word on the latest page, and more the more
/// the window held (docs/transcript-scroll-profiling.md).
private struct ChatTranscriptRowBox<Content: View>: View, Equatable {
    let key: ChatTranscriptRowKey
    @ViewBuilder let content: () -> Content
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
    var body: some View { content() }
}

/// What one segment's rows show: its entries, compared field by field, and
/// all else they read (`Shown`).
private struct ChatTranscriptRowKey: Equatable {
    struct Shown: Equatable {
        var chatID: String?
        var speaker: String?
        var accents: [Color] = []
        var streaming: Set<String> = []
        var expanded: Set<String> = []
        var running: [Bool] = []
        var last = false
        var foldChoice: Bool?
        var live = false
        var busy = false, connected = false, team = false
        var workspace: String?
        var style: [Double] = []
        var font = ""
        var reduceMotion = false
    }
    let entries: [ChatEntry]
    let shown: Shown

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.shown == rhs.shown && lhs.entries.count == rhs.entries.count && zip(lhs.entries, rhs.entries).allSatisfy { same($0, $1) }
    }

    /// Every field of an entry, as ChatEntry is not Equatable. A field added
    /// to it belongs here too; test_chat_transcript_scroll.py checks.
    static func same(_ a: ChatEntry, _ b: ChatEntry) -> Bool {
        guard a.id == b.id, a.time == b.time, a.kind == b.kind, a.text == b.text, a.route == b.route else { return false }
        guard a.tool == b.tool, a.summary == b.summary, a.detail == b.detail, a.recorded == b.recorded, a.isError == b.isError else { return false }
        guard a.changedFiles == b.changedFiles, a.agentID == b.agentID, a.agentIDs == b.agentIDs, a.workspace == b.workspace else { return false }
        guard a.memberID == b.memberID, a.memberName == b.memberName, a.contributionID == b.contributionID else { return false }
        guard a.clientRequest == b.clientRequest, a.textOffset == b.textOffset, a.reasoningSummary == b.reasoningSummary,
              a.reasoningSeconds == b.reasoningSeconds,
              a.mentions == b.mentions, a.scheduledFor == b.scheduledFor,
              a.tasks == b.tasks else { return false }
        return same(a.attachments, b.attachments) && same(a.question, b.question) && same(a.reactions, b.reactions)
    }
    private static func same(_ a: [ChatAttachment]?, _ b: [ChatAttachment]?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.count == b.count && zip(a, b).allSatisfy { a, b in
            a.id == b.id && a.name == b.name && a.path == b.path && a.kind == b.kind && a.size == b.size && a.extractedText == b.extractedText
        }
    }
    private static func same(_ a: ChatQuestionRecord?, _ b: ChatQuestionRecord?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        guard a.id == b.id, a.status == b.status, a.mode == b.mode, a.asker == b.asker, a.answers == b.answers,
              a.questions.count == b.questions.count else { return false }
        return zip(a.questions, b.questions).allSatisfy { a, b in
            a.id == b.id && a.header == b.header && a.question == b.question && a.multiSelect == b.multiSelect
                && a.options.map(\.label) == b.options.map(\.label) && a.options.map(\.description) == b.options.map(\.description)
        }
    }
    private static func same(_ a: [ChatReaction]?, _ b: [ChatReaction]?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.count == b.count && zip(a, b).allSatisfy { a, b in
            a.emoji == b.emoji && a.author == b.author && a.authorName == b.authorName && a.route == b.route && a.time == b.time
        }
    }
}

private struct ErrorRow: View {
    var entry: ChatEntry
    var canRetry: Bool
    var retry: () -> Void
    @State private var expanded = false
    @Environment(\.chatTextStyle) private var textStyle

    /// A provider error can be a JSON body or a stack trace. The row leads
    /// with its first line; the rest is one click away, selectable in full.
    static func summary(_ text: String) -> (line: String, more: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let first = lines.first ?? trimmed
        let limit = 200
        if first.count > limit { return (String(first.prefix(limit)) + "…", true) }
        return (first, lines.count > 1)
    }

    var body: some View {
        let summary = Self.summary(entry.text)
        VStack(alignment: .leading, spacing: textStyle.scaled(6)) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(textStyle.system(11)).foregroundStyle(Semantic.approvalYolo).padding(.top, 2)
                VStack(alignment: .leading, spacing: textStyle.scaled(3)) {
                    Text(expanded ? entry.text : summary.line).font(textStyle.system(13)).foregroundStyle(Semantic.ink)
                        .lineLimit(expanded ? nil : 2).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if summary.more {
                        Button(expanded ? "Hide details" : "Show details") { expanded.toggle() }
                            .buttonStyle(.plain).font(textStyle.system(11, weight: .medium)).foregroundStyle(Semantic.secondaryInk)
                            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    }
                }
                Spacer(minLength: 0)
                if canRetry {
                    Button("Retry", action: retry).controlSize(.small)
                        .help("Resume from the last recorded result")
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }
}
