import SwiftUI
#if os(iOS)
import UIKit
#endif

/// A recorded streaming flag describes the row's transport state, not whether
/// that model round is still active. Match desktop's current-entry selection
/// so empty placeholders from previous rounds cannot split a tool fold.
enum CompanionTranscriptState {
    static func liveEntryIDs(entries: [RemoteEntry], runIsOpen: Bool, activities: [CompanionActivity]) -> Set<String> {
        guard runIsOpen else { return [] }
        if !activities.isEmpty {
            return Set(activities.filter { $0.description.live && !$0.entryID.isEmpty }.map(\.entryID))
        }
        // Solo hosts without activity metadata can still identify their last
        // row. Team liveness requires the member's current contribution.
        guard let last = entries.last, last.memberID.isEmpty, last.memberName.isEmpty else { return [] }
        return [last.id]
    }
}

struct CompanionTranscript: View {
    let model: CompanionModel
    let entries: [RemoteEntry]
    let chat: RemoteChat
    var connected = false
    var models: [RemoteValue] = []
    var members: [RemoteValue] = []
    var fallbackRoute = ""
    /// The Mac holds rows older than the first the phone has.
    var hasOlder = false
    /// The first row held without a gap, which the page before it ends at. An
    /// open question from before that stays on top until its own page comes.
    var firstInOrder: String?
    var loadingOlder = false
    var loadOlder: () -> Void = {}
    var turnSummaries: [RemoteValue] = []
    var runIsOpen = false
    var activities: [CompanionActivity] = []
    var jumpEntryID: String?
    var jumpToken = 0
    /// The chat's folder and whether a Team runs it, for the empty-chat invitation.
    var workspace = ""
    var teamEnabled = false
    /// A Panel's dispatch ledger (the team control's `dispatches`), which
    /// names each lane card's member, task and state.
    var dispatches: [RemoteValue] = []
    var answer: (RemoteQuestion, [String: [String]], Bool) -> Void = { _, _, _ in }
    @State private var followsLatest = true
    @State private var expanded = Set<String>()
    /// Each Fleet's shown lane (ChatTranscriptFleets.Member.encoded), by Fleet id.
    @State private var fleetSelections: [String: String] = [:]
    @State private var foldChoice: [String: Bool] = [:]
    /// The run of the outline the eager stack holds, as on the Mac
    /// (ChatTranscriptWindow): the latest page while following, held still
    /// and grown a chunk at a time as the reader nears either end.
    @State private var window = ChatTranscriptWindow()
    /// The phone's `firstInOrder` when it last asked the Mac for the page
    /// before it, so each page is asked for once.
    @State private var requestedBefore: String?
    /// That request ended without its page; the top row offers another try.
    @State private var olderFailed = false
    /// The tops of the rows on screen, for the probe that holds the one
    /// being read where it is.
    @State private var marks = CompanionRowMarks()
    @State private var cast = CompanionCast()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var textSize: CGFloat = 13

    private typealias Item = CompanionOutline.Item
    private typealias Segment = CompanionOutline.Segment
    private static let bottomID = "transcript-bottom"
    private var scale: CGFloat { textSize / 13 }
    private func outline(live: Set<String>) -> [Segment] {
        Self.outline(entries.map(Item.init), open: runIsOpen, live: live, leads: Self.leads(dispatches))
    }
    /// Each Panel lane's lead, from the dispatch ledger: a Fleet of lanes is
    /// one lead's (docs/chat-fleet.md).
    static func leads(_ dispatches: [RemoteValue]) -> [String: String] {
        Dictionary(dispatches.compactMap { row -> (String, String)? in
            let lane = row["id"].text, lead = row["from"].text
            return lane.isEmpty || lead.isEmpty ? nil : (lane, lead)
        }, uniquingKeysWith: { first, _ in first })
    }
    static func outline(_ items: [RemoteTranscriptItem], open: Bool, live: Set<String>,
                        leads: [String: String]) -> [ChatTranscriptSegment<RemoteTranscriptItem>] {
        CompanionOutline.segments(items, open: open, live: live, leads: leads)
    }
    private var liveEntryIDs: Set<String> {
        CompanionTranscriptState.liveEntryIDs(entries: entries, runIsOpen: runIsOpen, activities: activities)
    }
    /// Members' words interleave in a Team's transcript, where an instruction
    /// was once read as the previous member's. Only there does the user's
    /// bubble carry its speaker label.
    private var interleaved: Bool { teamEnabled || entries.contains { !$0.memberName.isEmpty } }

    var body: some View {
        // One outline per update: every row reads these instead of rebuilding them.
        let live = liveEntryIDs
        let outlined = CompanionOutline(entries, open: runIsOpen, live: live, leads: Self.leads(dispatches), window: window)
        let page = Page(textSize: textSize, still: reduceMotion, downloads: model.extendedControlsAvailable,
                        cast: cast.follow(members, chat: chat, fallbackRoute: fallbackRoute, models: models),
                        day: Calendar.current.startOfDay(for: Date()))
        let labelled = interleaved
        return ScrollViewReader { proxy in
            ScrollView {
                // Eager, not lazy: a lazy stack only estimates rows it has not
                // drawn, so when a section above the viewport shrinks or leaves,
                // the viewport can land past the rows it drew and stay blank
                // until a scroll, and it jumps as estimates correct while
                // scrolling. The window is paged, so every row it holds is exact.
                VStack(alignment: .leading, spacing: 0) {
                    if entries.isEmpty && !hasOlder && !runIsOpen { invitation }
                    // Every row the phone holds is laid out and the Mac has
                    // more: the next page is on its way, or why it is not.
                    if hasOlder && !outlined.hasEarlier { olderRow }
                    ForEach(outlined.shown) { segment in
                        drawn(segment, in: outlined, live: live, page: page, labelled: labelled).id(segment.id)
                    }
                    if runIsOpen && activities.isEmpty && live.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small).tint(chat.providerAccent)
                            Text("Thinking…").font(.system(size: textSize)).foregroundStyle(CompanionTheme.secondary)
                        }.padding(.top, 6 * scale)
                    }
                    Color.clear.frame(height: 36 * scale).id(Self.bottomID)
                }
                .modifier(CompanionColumn())
                .padding(.top, 16)
                .background(CompanionScrollProbe(following: followsLatest, marks: marks, earlier: earlier(outlined.segments, hasEarlier: outlined.hasEarlier),
                                                 later: outlined.hasLater ? { if let grown = window.later(in: outlined.segments) { window = grown } } : nil) {
                    placed($0, proxy: proxy, atLatest: !outlined.hasLater)
                })
            }
            .modifier(CompanionKeyboardDismissal())
            .onAppear { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            .onChange(of: entries) { old, new in
                if followsLatest { proxy.scrollTo(Self.bottomID, anchor: .bottom); return }
                // Older rows from the Mac land above the window, which holds
                // still, and come into it as it grows; the probe keeps the row
                // being read where it is meanwhile. When the top row was
                // waiting for them, a chunk comes in with them, so the row's
                // place never shows empty for a frame.
                guard old.first?.id != new.first?.id, window.start != .tail else { return }
                let current = liveEntryIDs
                let before = Self.outline(old.map(Item.init), open: runIsOpen, live: current, leads: Self.leads(dispatches))
                guard window.range(in: before).lowerBound == 0, let grown = window.earlier(in: outline(live: current)) else { return }
                window = grown
            }
            .onChange(of: followsLatest) { _, follows in
                // Back at the latest activity, history paged in for reading
                // goes again. Away from it the window holds still: rows that
                // arrive below never push one out of the top being read.
                if follows {
                    window = ChatTranscriptWindow()
                    DispatchQueue.main.async { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                } else { window = window.held(in: outline(live: liveEntryIDs)) }
            }
            .onChange(of: loadingOlder) { _, loading in
                // The request ended and the phone's first row is still the one
                // it asked before: the Mac did not answer, or refused.
                if !loading, hasOlder, let requestedBefore, firstInOrder == requestedBefore { olderFailed = true }
            }
            .onChange(of: connected) { _, _ in olderFailed = false; requestedBefore = nil }
            .onChange(of: jumpToken) { _, _ in
                guard let jumpEntryID else { return }
                let segments = outline(live: liveEntryIDs)
                // A Panel lane's row lands on its card, opened to every row,
                // or on the Fleet holding that card, opened on its lane.
                let jumped = entries.first { $0.id == jumpEntryID }.map(Item.init)
                let card = jumped.flatMap { ChatTranscriptLanes.card($0) }
                let fleet = jumped.flatMap { ChatTranscriptFleets.fleet(holding: $0, in: segments) }
                guard let index = segments.firstIndex(where: { segment in
                    if let fleet { return segment.id == fleet }
                    if let card { return segment.id == card }
                    switch segment.content {
                    case .entry(let item): return item.id == jumpEntryID
                    case .fold(let items), .changes(let items): return items.contains { $0.id == jumpEntryID }
                    case .speaker: return false
                    }
                }) else { return }
                let target = segments[index].id
                if case .fold = segments[index].content { foldChoice[target] = true }
                if let fleet, let lane = jumped?.dispatchID {
                    fleetSelections[fleet] = ChatTranscriptFleets.Member(kind: .lane, ref: lane).encoded
                    expanded.formUnion([fleet, fleet + "/all"])
                } else if card != nil { expanded.insert(target) }
                expanded.insert(jumpEntryID)
                // The rows around it, which grow as the reader moves either way.
                window = window.around(index, in: segments)
                followsLatest = false
                // After the window and fold have laid out.
                DispatchQueue.main.async {
                    proxy.scrollTo(target, anchor: .center)
                    if target != jumpEntryID {
                        DispatchQueue.main.async { proxy.scrollTo(jumpEntryID, anchor: .center) }
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if !followsLatest {
                    Button { followsLatest = true; proxy.scrollTo(Self.bottomID, anchor: .bottom) } label: {
                        Image(systemName: "arrow.down").font(.system(size: 14, weight: .semibold)).foregroundStyle(CompanionTheme.ink)
                            .frame(width: 36, height: 36).modifier(CompanionElevation(cornerRadius: 18))
                            .frame(width: 44, height: 44).contentShape(Circle())
                    }.buttonStyle(.plain).companionHover(cornerRadius: 22).padding(.bottom, 4)
                        .accessibilityLabel("Go to latest activity").transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: followsLatest)
        }
    }

    /// Following is the reader's choice, as on the Mac: reaching the end
    /// resumes it and scrolling away pauses it, while rows growing or
    /// leaving under a following viewport only bring the end back into view.
    /// The end of a window that stops above the latest rows (a jump's) is
    /// not the end: there the window grows instead.
    private func placed(_ placement: CompanionScrollPlacement, proxy: ScrollViewProxy, atLatest: Bool) {
        if placement.distanceFromEnd <= 36 * scale + 6, atLatest {
            if !followsLatest { followsLatest = true }
        } else if placement.interacting || placement.scrolled {
            if followsLatest { followsLatest = false }
        } else if placement.resized, followsLatest {
            proxy.scrollTo(Self.bottomID, anchor: .bottom)
        }
    }

    /// Near the window's top: a chunk more of the rows the phone holds and,
    /// before those run out, the Mac's page before its first. A page is asked
    /// for once; after a failure only the top row's Try Again asks again.
    private func earlier(_ segments: [Segment], hasEarlier: Bool) -> (() -> Void)? {
        let fetches = hasOlder && connected && !loadingOlder && !olderFailed && requestedBefore != firstInOrder
        // The latest page grows only once held. All the phone holds and too
        // short to scroll, it still asks the Mac for the page before it (the
        // probe asks while following only then), until the screen is full.
        guard window.start != .tail else { return fetches && !hasEarlier ? { askOlder() } : nil }
        guard hasEarlier || fetches else { return nil }
        return {
            let grown = window.earlier(in: segments)
            if let grown { window = grown }
            if fetches, (grown ?? window).range(in: segments).lowerBound <= Self.prefetch { askOlder() }
        }
    }

    /// Segments the phone keeps in hand above the window: fewer, and it asks
    /// the Mac for the page before its first.
    private static let prefetch = ChatTranscriptWindow.page / 2

    private func askOlder() {
        guard let firstInOrder else { return }
        requestedBefore = firstInOrder; olderFailed = false
        loadOlder()
    }

    /// The top of what the phone holds while the Mac has more: a quiet
    /// spinner while the page before it is on its way, and a way to ask again
    /// when it did not come. One height throughout, so nothing below moves.
    private var olderRow: some View {
        Group {
            if !connected {
                Text("Earlier messages load when your Mac is connected.")
            } else if olderFailed && !loadingOlder {
                HStack(spacing: 8) {
                    Text("Earlier messages did not load.")
                    Button("Try Again") { askOlder() }.font(.system(size: 12 * scale, weight: .semibold))
                        .foregroundStyle(chat.providerAccent).buttonStyle(.plain).companionHover(cornerRadius: 8)
                }
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Loading earlier messages")
            }
        }
        .font(.system(size: 12 * scale)).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: 44)
        .padding(.bottom, 8)
    }

    /// A chat with no turns yet says who it will talk to, as the Mac does.
    private var invitation: some View {
        VStack(spacing: 6) {
            Text(chat.invitation(workspace: workspace, team: teamEnabled)).font(.system(size: textSize, weight: .medium))
            Text("Tools run on your Mac inside that folder and ask before changing files, unless the chat allows them.")
                .font(.system(size: 12 * scale)).foregroundStyle(CompanionTheme.secondary)
        }.multilineTextAlignment(.center).frame(maxWidth: 460).frame(maxWidth: .infinity).padding(.top, 60)
    }

    // MARK: Rows

    /// What every row on the page is drawn from besides its own records.
    private struct Page: Equatable {
        var textSize: CGFloat
        /// Motion is reduced.
        var still: Bool
        /// The Mac can send an attachment's picture.
        var downloads: Bool
        /// Who the members are (CompanionCast.version).
        var cast: Int
        /// Today, which decides whether a header's time names its day.
        var day: Date
    }

    /// All that one row is drawn from. The stack is eager, so every update of
    /// the transcript passes every row on the page; a row whose key has not
    /// changed is left as it is. Whatever else a row comes to read belongs here.
    private struct RowKey: Equatable {
        var page: Page
        /// The space above it, and whether the reader can be held by it (CompanionRowMark).
        var space: CGFloat = 0
        var holds = true
        /// The records it draws, a card's own first.
        var records: [[Item]]
        /// Those still being written, and what the reader has opened or closed.
        var live: Set<String> = []
        var opened: [String: Bool] = [:]
        /// The lane a Fleet was asked to show.
        var lane: String?
        /// What it takes from the Mac's panels: a turn's summary, a lane's dispatch and member.
        var panels: [RemoteValue] = []
        var labelled = false
        /// For what can be answered or stopped: the Mac is there to take it, and the run and Team are on.
        var connected = false
        var running = false
        var team = false
    }

    /// A header shows none of its record's text, which may still be growing.
    private struct SpeakerKey: Equatable {
        var page: Page
        var space: CGFloat
        var holds: Bool
        var member: String?
        var name: String?
        var route: String
        var time: Double?
        var live: Bool
        var repeatsModel: Bool
    }

    private func drawn(_ segment: Segment, in outline: CompanionOutline, live: Set<String>, page: Page, labelled: Bool) -> some View {
        let space = gap(segment.spacing), holds = !outline.borrowed.contains(segment.id)
        return Group {
            switch segment.content {
            case .speaker(let item):
                let live = outline.liveSpeakers.contains(segment.id), repeats = outline.repeatedModels.contains(segment.id)
                CompanionKept(key: SpeakerKey(page: page, space: space, holds: holds, member: item.memberID, name: item.memberName,
                                              route: item.route, time: item.time, live: live, repeatsModel: repeats)) {
                    speaker(item, live: live, repeatsModel: repeats).modifier(CompanionRowPlace(marks: marks, space: space, holds: holds))
                }.equatable()
            case .entry(let item) where item.kind == ChatTranscriptLanes.kind:
                let rows = outline.lanes[item.dispatchID ?? ""] ?? [], ledger = ledger(card: item)
                kept(RowKey(page: page, space: space, holds: holds, records: [[item], rows], live: written(rows, live), opened: opened(rows, [item.id]),
                            panels: [ledger.record ?? .null, ledger.member ?? .null], connected: connected, running: runIsOpen, team: teamEnabled)) {
                    laneCard(item, rows: rows, ledger: ledger, live: live, page: page)
                }
            case .entry(let item) where item.kind == ChatTranscriptFleets.kind:
                let lanes = ChatTranscriptFleets.members(of: item).filter { $0.kind == .lane }.map { lane in
                    let rows = outline.lanes[lane.ref] ?? []
                    return FleetLane(member: lane, rows: rows, ledger: ledger(lane: lane.ref, member: rows.first?.entry.memberID ?? ""))
                }
                let lead = ledger(lead: item.entry.memberID), rows = lanes.map(\.rows)
                kept(RowKey(page: page, space: space, holds: holds, records: [[item]] + rows, live: written(rows.joined(), live),
                            opened: opened(rows.joined(), [item.id, item.id + "/all"]), lane: fleetSelections[item.id],
                            panels: [lead.record ?? .null, lead.member ?? .null] + lanes.flatMap { [$0.ledger.record ?? .null, $0.ledger.member ?? .null] },
                            connected: connected, running: runIsOpen, team: teamEnabled)) {
                    fleetCard(item, lanes: lanes, lead: lead, live: live, page: page)
                }
            case .entry(let item):
                kept(key(item, live: live, page: page, space: space, holds: holds, labelled: labelled)) { row(item, live: live, labelled: labelled) }
            case .fold(let items):
                kept(key(items, live: live, page: page, space: space, holds: holds)) { fold(items, live: live, page: page) }
            case .changes(let items):
                let summary = summary(of: items)
                kept(RowKey(page: page, space: space, holds: holds, records: [items], panels: [summary ?? .null])) { changes(items, summary: summary) }
            }
        }
    }

    private func kept<Content: View>(_ key: RowKey, @ViewBuilder content: @escaping () -> Content) -> some View {
        CompanionKept(key: key) { content().modifier(CompanionRowPlace(marks: marks, space: key.space, holds: key.holds)) }.equatable()
    }
    private func key(_ item: Item, live: Set<String>, page: Page, space: CGFloat = 0, holds: Bool = true, labelled: Bool = false) -> RowKey {
        RowKey(page: page, space: space, holds: holds, records: [[item]], live: live.contains(item.id) ? [item.id] : [],
               opened: expanded.contains(item.id) ? [item.id: true] : [:], labelled: labelled, connected: connected && item.kind == "question")
    }
    private func key(_ items: [Item], live: Set<String>, page: Page, space: CGFloat = 0, holds: Bool = true) -> RowKey {
        RowKey(page: page, space: space, holds: holds, records: [items], live: written(items, live), opened: opened(items),
               connected: connected && items.contains { $0.kind == "question" })
    }
    private func written(_ items: some Sequence<Item>, _ live: Set<String>) -> Set<String> {
        live.isEmpty ? [] : Set(items.lazy.map(\.id).filter(live.contains))
    }
    /// The rows and cards among these the reader opened, and the folds they opened or closed.
    private func opened(_ items: some Sequence<Item>, _ cards: [String] = []) -> [String: Bool] {
        guard !expanded.isEmpty || !foldChoice.isEmpty else { return [:] }
        var result: [String: Bool] = [:]
        for id in cards where expanded.contains(id) { result[id] = true }
        for item in items {
            if expanded.contains(item.id) { result[item.id] = true }
            let fold = "fold-" + item.id
            if let choice = foldChoice[fold] { result[fold] = choice }
        }
        return result
    }

    /// A lane's dispatch in the Panel's ledger, and the member it went to.
    private struct Ledger { var record: RemoteValue?; var member: RemoteValue?; var memberID = "" }
    private struct FleetLane { var member: ChatTranscriptFleets.Member; var rows: [Item]; var ledger: Ledger }
    private func ledger(card: Item) -> Ledger { ledger(lane: card.dispatchID ?? "", member: card.entry.memberID) }
    private func ledger(lane: String, member fallback: String) -> Ledger {
        let record = dispatches.first { $0["id"].text == lane }
        let memberID = record.map { $0["to"].text }.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        return Ledger(record: record, member: members.first { $0["id"].text == memberID }, memberID: memberID)
    }
    /// A Fleet's caller, and any dispatch of theirs for the name it gives them.
    private func ledger(lead: String) -> Ledger {
        Ledger(record: dispatches.first { $0["from"].text == lead }, member: members.first { $0["id"].text == lead }, memberID: lead)
    }

    private func presentation(_ item: Item) -> CompanionPresentation { cast.presentation(of: item) }
    private func speaker(_ item: Item, live: Bool, repeatsModel: Bool) -> some View {
        let brand = presentation(item)
        return ChatSharedSpeakerHeader(member: item.memberName, label: repeatsModel ? "" : brand.label, timestamp: ChatSectionTime.label(item.time),
            accent: brand.accent, ink: CompanionTheme.ink, secondary: CompanionTheme.secondary, live: live, scale: scale) {
                CompanionProviderMark(presentation: brand, size: 15 * scale)
            }.accessibilityValue(repeatsModel ? brand.label : "")
    }
    @ViewBuilder private func row(_ item: Item, live: Set<String>, labelled: Bool = false) -> some View {
        let entry = item.entry
        let brand = presentation(item)
        switch entry.role {
        case "question":
            if let question = entry.question {
                CompanionQuestionCard(question: question, accent: brand.accent, enabled: connected) { values, dismiss in answer(question, values, dismiss) }
            }
        case "user":
            VStack(alignment: .trailing, spacing: 6) {
                attachmentStrip(entry)
                CompanionBubbleLayout {
                    CompanionMentionText(text: entry.text, mentions: entry.mentions, models: models, size: textSize, labelled: labelled)
                        .lineSpacing(textSize * 0.16)
                        .companionCopyMenu(entry.text)
                        .padding(.horizontal, 14 * scale).padding(.vertical, 9 * scale)
                        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(CompanionTheme.selection))
                }
                CompanionScheduledMeta(entry: entry, size: textSize)
                CompanionFromTasksMeta(entry: entry, size: textSize)
            }.accessibilityLabel((entry.fromTasks ? "From Tasks: " : "You: ") + entry.text)
        case "assistant":
            let reply = ChatReplySources.split(entry.text)
            VStack(alignment: .leading, spacing: 8 * scale) {
                if ChatReplySources.isBlank(reply.body), !item.hasAttachments, live.contains(item.id) {
                    ChatSharedShimmerText(text: "Thinking…", active: runIsOpen, accent: brand.accent, base: CompanionTheme.secondary)
                        .font(.system(size: textSize))
                } else if !ChatReplySources.isBlank(reply.body) {
                    CompanionMessageText(text: reply.body, size: textSize, streaming: live.contains(item.id)).equatable()
                }
                attachmentStrip(entry)
                if !reply.links.isEmpty {
                    HStack { ForEach(reply.links) { link in if let url = URL(string: link.url) { Link(link.title, destination: url).font(.system(size: 11 * scale)) } } }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).companionCopyMenu(entry.text)
        case "tool": tool(item, brand: brand, live: live)
        default:
            Text(entry.text).font(.system(size: 11.5 * scale)).foregroundStyle(entry.isError ? CompanionTheme.yolo : CompanionTheme.secondary).textSelection(.enabled)
        }
    }
    private func tool(_ item: Item, brand: CompanionPresentation, live liveIDs: Set<String>) -> some View {
        let live = liveIDs.contains(item.id) && item.detail == "Running…"
        let display = ChatToolDisplay.describe(tool: item.tool, summary: item.summary ?? item.text, live: live)
        // Output nearly always ends in a newline, which a Text draws as an empty last line.
        var text = item.detail ?? item.text
        while text.last?.isNewline == true { text.removeLast() }
        return VStack(alignment: .leading, spacing: 2 * scale) {
            Button { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { toggle(item.id) } } label: {
                HStack(spacing: 7 * scale) {
                    ChatToolGlyph(name: ChatToolDisplay.glyph(item.tool), size: 15 * scale).foregroundStyle(brand.accent)
                    ChatSharedShimmerText(text: display.verb, active: live, accent: brand.accent, base: CompanionTheme.ink)
                        .font(.system(size: 12 * scale, weight: .medium)).fixedSize()
                    if !display.subject.isEmpty {
                        Text(display.subject).font(.system(size: 11.5 * scale, design: display.code ? .monospaced : .default))
                            .foregroundStyle(CompanionTheme.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                    if item.isError { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10 * scale)).foregroundStyle(CompanionTheme.yolo) }
                    Image(systemName: "chevron.right").font(.system(size: 8.5 * scale, weight: .semibold)).rotationEffect(.degrees(expanded.contains(item.id) ? 90 : 0))
                        .foregroundStyle(CompanionTheme.secondary).opacity(expanded.contains(item.id) ? 1 : 0.4)
                }.padding(.horizontal, 6).padding(.vertical, 4 * scale)
                    .contentShape(Rectangle()).padding(.horizontal, -6)
            }.buttonStyle(.plain).companionHover()
                .accessibilityValue(expanded.contains(item.id) ? "Expanded" : "Collapsed")
            if expanded.contains(item.id) {
                attachmentStrip(item.entry)
                if item.tool == "todo_write", let todos = ChatTodoChecklist.parse(item.detail ?? "") {
                    ChatSharedTodoChecklist(items: todos, scale: scale, accent: brand.accent, ink: CompanionTheme.ink, secondary: CompanionTheme.secondary)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading).companionCard(cornerRadius: CompanionTheme.blockRadius, accent: brand.accent)
                } else if !text.isEmpty || display.command != nil {
                    // The shared patch text stays one selectable Text; a recorded
                    // patch only gains the bands behind its lines.
                    let output = ChatSharedPatchText(text: text, size: 11.5 * scale, ink: CompanionTheme.ink, secondaryInk: CompanionTheme.secondary)
                        .padding(.horizontal, 10)
                        .background { if ChatPatchStats.count(text) != nil { CompanionDiffBands(text: text, limit: ChatSharedPatchText.lineLimit) } }
                        .padding(.vertical, 10)
                    VStack(alignment: .leading, spacing: 0) {
                        // The row above shows one line of a command; here it is whole, over what it printed.
                        if let command = display.command {
                            Text("$ " + command).font(.system(size: 11.5 * scale, design: .monospaced)).foregroundStyle(CompanionTheme.secondary)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 8)
                            if !text.isEmpty { CompanionTheme.hairline.frame(height: 1) }
                        }
                        if !text.isEmpty {
                            ViewThatFits(in: .horizontal) {
                                output
                                ScrollView(.horizontal, showsIndicators: false) { output }
                            }
                        }
                    }.clipShape(RoundedRectangle(cornerRadius: CompanionTheme.blockRadius, style: .continuous))
                        .companionCard(cornerRadius: CompanionTheme.blockRadius, accent: brand.accent)
                }
            }
        }
    }
    private func summary(of items: [Item]) -> RemoteValue? {
        guard !turnSummaries.isEmpty else { return nil }
        let entryIDs = Set(items.map(\.id))
        return turnSummaries.last { !$0["files"].rows.isEmpty && $0["entryIDs"].rows.contains { entryIDs.contains($0.text) } }
    }
    private func changes(_ items: [Item], summary: RemoteValue?) -> some View {
        var changes = ChatTurnChanges.collect(items)
        if let summary {
            changes.files = summary["files"].rows.map { row in
                ChatTurnChanges.File(path: row["path"].text, members: row["members"].rows.map(\.text), added: row["added"].int, removed: row["removed"].int, diff: row["diff"].text)
            }
        }
        return ChatSharedTurnChanges(changes: changes, scale: scale,
            ink: CompanionTheme.ink, secondary: CompanionTheme.secondary, hairline: CompanionTheme.hairline,
            fill: CompanionTheme.cardFill, rim: CompanionTheme.cardRim) { _ in EmptyView() }
    }
    /// What a message brought with it, over its bubble and against the same
    /// edge. A row too long for the column scrolls sideways.
    @ViewBuilder private func attachmentStrip(_ entry: RemoteEntry) -> some View {
        if !entry.attachments.isEmpty {
            let files = HStack {
                ForEach(entry.attachments) { file in
                    if file.kind == "image", model.extendedControlsAvailable {
                        CompanionFileTile(model: model, file: .object(["id": .string(file.id), "name": .string(file.name),
                            "kind": .string(file.kind), "size": .number(Double(file.size))]), chat: chat.id)
                    } else {
                        Label(file.name + " · " + ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file),
                              systemImage: file.kind == "image" ? "photo" : "doc")
                            .font(.system(size: 11 * scale)).padding(8).companionCard(cornerRadius: 8)
                    }
                }
            }
            ViewThatFits(in: .horizontal) {
                files
                ScrollView(.horizontal, showsIndicators: false) { files }
            }
        }
    }
    private func gap(_ spacing: Segment.Spacing) -> CGFloat {
        switch spacing { case .none: return 0; case .speaker: return 26 * scale; case .header, .item: return 6 * scale }
    }
    private func toggle(_ id: String) { if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) } }

    /// A Panel lane (docs/chat-panel.md): the member's rows for one dispatched
    /// task, in a card in its provider's accent where the lane began.
    private func laneCard(_ card: Item, rows: [Item], ledger: Ledger, live: Set<String>, page: Page) -> some View {
        let record = ledger.record, member = ledger.member, memberID = ledger.memberID
        let brand = presentation(card)
        let dispatchStatus = record.map { $0["status"].text }
        let streaming = rows.contains { live.contains($0.id) }
        let running = runIsOpen && (dispatchStatus.map(ChatTranscriptLanes.running) ?? (streaming || member?["status"].text == "working"))
        let title = [member?["name"].text ?? "", card.entry.memberName, record?["toName"].text ?? ""].first { !$0.isEmpty } ?? "Member"
        let canStop = running && connected && teamEnabled && !memberID.isEmpty
        return CompanionLaneCard(title: title, model: brand.label, accent: brand.accent, task: record?["taskTitle"].text ?? "",
                                 lead: record?["fromName"].text ?? "",
                                 status: ChatTranscriptLanes.status(dispatch: dispatchStatus, member: member?["status"].text, running: running),
                                 running: running, revision: rows.count &+ (rows.last?.text.count ?? 0) &+ (rows.last?.detail?.count ?? 0),
                                 expanded: Binding(get: { expanded.contains(card.id) },
                                                   set: { if $0 { expanded.insert(card.id) } else { expanded.remove(card.id) } }),
                                 stop: canStop ? { model.control("team_member_stop", ["member": .string(memberID)]) } : nil,
                                 scale: scale) {
            CompanionProviderMark(presentation: brand, size: 16 * scale)
        } content: {
            laneRows(rows, live: live, page: page)
        }
    }
    /// A lane's rows inside its card or a Fleet.
    private func laneRows(_ rows: [Item], live: Set<String>, page: Page) -> some View {
        let segments = CompanionOutline.lane(rows, live: live)
        return VStack(alignment: .leading, spacing: 6 * scale) {
            ForEach(segments) { segment in
                switch segment.content {
                case .speaker:
                    // A later contribution on the same task.
                    if segment.spacing != .none { CompanionTheme.hairline.frame(height: 1).padding(.vertical, 2) }
                case .entry(let item): within(key(item, live: live, page: page)) { row(item, live: live) }.id(item.id)
                case .fold(let items): within(key(items, live: live, page: page)) { fold(items, live: live, page: page) }
                case .changes: EmptyView()
                }
            }
        }
    }

    /// A Fleet (docs/chat-fleet.md): more than one lane one lead
    /// dispatched in a turn, in one card where the first of them stood.
    private func fleetCard(_ fleet: Item, lanes: [FleetLane], lead: Ledger, live: Set<String>, page: Page) -> some View {
        let id = fleet.id
        let shown = lanes.map { fleetMember($0, fleet: fleet, live: live) }
        var caller = fleet.entry
        caller.route = ""
        let callerBrand = presentation(Item(entry: caller))
        let callerName = [lead.member?["name"].text ?? "", lead.record?["fromName"].text ?? "", fleet.entry.memberName]
            .first { !$0.isEmpty } ?? callerBrand.label
        return CompanionFleetCard(caller: callerName, callerAccent: callerBrand.accent, members: shown,
                                  selection: Binding(get: { fleetSelections[id] }, set: { fleetSelections[id] = $0 }),
                                  open: disclosure(id), showsAll: disclosure(id + "/all"), scale: scale) { member in
            laneRows(lanes.first { $0.member.encoded == member.id }?.rows ?? [], live: live, page: page)
        }
    }

    private func disclosure(_ id: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) }, set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } })
    }

    /// One lane as its Fleet draws it, from the Panel's ledger as its card would.
    private func fleetMember(_ lane: FleetLane, fleet: Item, live: Set<String>) -> CompanionFleetMember {
        let rows = lane.rows, record = lane.ledger.record, teammate = lane.ledger.member, memberID = lane.ledger.memberID
        let title = [teammate?["name"].text ?? "", rows.first?.entry.memberName ?? "", record?["toName"].text ?? ""].first { !$0.isEmpty } ?? "Member"
        var stand = fleet.entry
        stand.memberID = memberID; stand.memberName = title; stand.route = rows.first?.route ?? ""
        let brand = presentation(Item(entry: stand))
        let dispatchStatus = record.map { $0["status"].text }
        let streaming = rows.contains { live.contains($0.id) }
        let running = runIsOpen && (dispatchStatus.map(ChatTranscriptLanes.running) ?? (streaming || teammate?["status"].text == "working"))
        let canStop = running && connected && teamEnabled && !memberID.isEmpty
        return CompanionFleetMember(id: lane.member.encoded, name: title, model: brand.label, brand: brand, task: record?["taskTitle"].text ?? "",
                                    lead: record?["fromName"].text ?? "",
                                    status: ChatTranscriptLanes.status(dispatch: dispatchStatus, member: teammate?["status"].text, running: running),
                                    running: running, failed: !running && dispatchStatus == "error",
                                    revision: rows.count &+ (rows.last?.text.count ?? 0) &+ (rows.last?.detail?.count ?? 0),
                                    stop: canStop ? { model.control("team_member_stop", ["member": .string(memberID)]) } : nil)
    }

    /// A row inside a fold or a card, which places it and holds the reader itself.
    private func within<Content: View>(_ key: RowKey, @ViewBuilder content: @escaping () -> Content) -> some View {
        CompanionKept(key: key, content: content).equatable()
    }

    private func fold(_ items: [Item], live liveIDs: Set<String>, page: Page) -> some View {
        let id = Segment.foldID(items)
        let open = foldChoice[id] ?? items.contains { expanded.contains($0.id) || foldChoice["fold-" + $0.id] == true }
        let live = items.contains { liveIDs.contains($0.id) }
        let summary = ChatToolFoldSummary.collect(items)
        return VStack(alignment: .leading, spacing: 4 * scale) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { foldChoice[id] = !open }
            } label: {
                ChatSharedFoldHeader(summary: summary, live: live, open: open,
                    accent: items.first.map(presentation)?.accent ?? chat.providerAccent,
                    ink: CompanionTheme.ink, secondary: CompanionTheme.secondary, scale: scale)
                    .padding(.horizontal, 6).padding(.vertical, 4 * scale)
                    .contentShape(Rectangle()).padding(.horizontal, -6)
            }.buttonStyle(.plain).companionHover()
                .accessibilityLabel((live ? "Working, " : "Worked, ") + summary.activity + (summary.failed ? ", contains a failure" : ""))
                .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(items, id: \.id) { item in
                        within(key(item, live: liveIDs, page: page)) { row(item, live: liveIDs) }.id(item.id)
                    }
                }.padding(.leading, 18 * scale)
                    .overlay(alignment: .leading) {
                        CompanionTheme.hairline.frame(width: 1).padding(.leading, 7 * scale).padding(.vertical, 2)
                    }
            }
        }
    }
}

/// A part of the transcript that is built again only when its key changes.
private struct CompanionKept<Key: Equatable, Content: View>: View, Equatable {
    /// Never written after the view is made, so SwiftUI may compare it on any thread.
    nonisolated(unsafe) let key: Key
    @ViewBuilder let content: () -> Content
    nonisolated static func == (old: Self, new: Self) -> Bool { old.key == new.key }
    var body: some View { content() }
}

/// The space above a row of the transcript, and the mark behind it that says where it is.
private struct CompanionRowPlace: ViewModifier {
    let marks: CompanionRowMarks
    var space: CGFloat
    var holds: Bool
    func body(content: Content) -> some View {
        content.padding(.top, space).background(alignment: .top) { CompanionRowMark(marks: marks, holds: holds) }
    }
}

/// Who wrote each row: their provider's mark, colour and model, from the Team
/// and the Mac's models. A working Team's panel changes all the time and who
/// is in it seldom does, so rows go by `version`, which only the second moves.
final class CompanionCast {
    private struct Source: Equatable {
        var members: [[String]] = []
        var route = "", model = ""
        var models: [RemoteValue] = []
    }
    private struct Author: Hashable { var id: String?; var name: String?; var route: String }
    private static let fields = ["id", "name", "route", "choice", "label"]
    private var source = Source()
    private var known: [Author: CompanionPresentation] = [:]
    private(set) var version = 0

    /// The version after taking in what the Mac says now.
    func follow(_ members: [RemoteValue], chat: RemoteChat, fallbackRoute: String, models: [RemoteValue]) -> Int {
        let next = Source(members: members.map { row in Self.fields.map { row[$0].text } }, route: chat.route ?? fallbackRoute,
                          model: chat.displayModel, models: models)
        if next != source || version == 0 { source = next; known = [:]; version += 1 }
        return version
    }

    func presentation(of item: RemoteTranscriptItem) -> CompanionPresentation {
        let author = Author(id: item.memberID, name: item.memberName, route: item.route)
        if let known = known[author] { return known }
        let member = source.members.first { $0[0] == author.id || $0[1] == author.name }
        let chosen = member.flatMap { $0[3].split(separator: "|").first.map(String.init) } ?? ""
        let fallback = member.flatMap { $0[2].isEmpty ? nil : $0[2] } ?? (chosen.isEmpty ? source.route : chosen)
        let made = CompanionBranding.presentation(route: author.route.isEmpty ? fallback : author.route,
                                                  label: member?[4] ?? source.model, models: source.models)
        known[author] = made
        return made
    }
}

/// One Panel lane as a card, as on the Mac: the member's mark, name and model
/// over its task, then a window of its rows, rimmed in its provider's accent
/// (stronger while it runs). The window grows with the rows up to a cap,
/// then scrolls and follows the newest row, so a settled lane shows how it
/// ended. A tap on the header shows every row; Stop stops this member only.
private struct CompanionLaneCard<Mark: View, Content: View>: View {
    var title: String
    var model: String
    var accent: Color
    var task: String
    var lead: String
    var status: String
    var running: Bool
    var revision: Int
    @Binding var expanded: Bool
    var stop: (() -> Void)?
    var scale: CGFloat
    @ViewBuilder var mark: () -> Mark
    @ViewBuilder var content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: CompanionTheme.blockRadius + 2, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(accent.opacity(running ? 0.30 : 0.16)).frame(height: 0.5)
            if expanded {
                content().padding(10 * scale)
            } else {
                CompanionFollowingWindow(revision: revision, scale: scale, content: content)
            }
        }
        .background(shape.fill(accent.opacity(running ? 0.06 : 0.03)))
        .background(shape.fill(CompanionTheme.raised))
        .overlay(shape.strokeBorder(accent.opacity(running ? 0.55 : 0.22), lineWidth: running ? 1.1 : 0.75))
        .clipShape(shape)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(spacing: 8 * scale) {
            mark()
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5 * scale) {
                    Text(title).font(.system(size: 13 * scale, weight: .semibold)).foregroundStyle(CompanionTheme.ink).lineLimit(1)
                        .layoutPriority(1)
                    Text(model).font(.system(size: 11.5 * scale)).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
                }
                if !task.isEmpty {
                    Text(task).font(.system(size: 11.5 * scale, weight: .medium)).foregroundStyle(CompanionTheme.ink.opacity(0.85))
                        .lineLimit(1).truncationMode(.tail)
                }
            }
            Spacer(minLength: 4 * scale)
            HStack(spacing: 5 * scale) {
                if running { ChatSharedSpinner(accent: accent, size: 10 * scale).accessibilityHidden(true) }
                Text(status).font(.system(size: 11 * scale, weight: .medium)).foregroundStyle(running ? accent : CompanionTheme.secondary)
                    .lineLimit(1).fixedSize()
            }
            if let stop {
                Button(action: stop) {
                    Image(systemName: "stop.fill").font(.system(size: 10 * scale, weight: .semibold))
                        .frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(CompanionTheme.secondary)
                .accessibilityLabel("Stop " + title)
                .accessibilityHint("The rest of the Panel carries on.")
            }
            Image(systemName: "chevron.down").font(.system(size: 10 * scale, weight: .semibold)).foregroundStyle(CompanionTheme.secondary)
                .rotationEffect(.degrees(expanded ? 180 : 0))
                .frame(width: 24, height: 32)
                .accessibilityHidden(true)
        }
        .padding(.leading, 10 * scale).padding(.trailing, 6 * scale).padding(.vertical, 6 * scale)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title + ", " + model + (task.isEmpty ? "" : ", " + task) + ", " + status
                            + (lead.isEmpty ? "" : ", dispatched by " + lead))
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(expanded ? "Every row" : "Latest rows")
        .accessibilityAction(named: expanded ? "Show the latest rows" : "Show every row", toggle)
        .accessibilityActions { if let stop { Button("Stop " + title, action: stop) } }
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { expanded.toggle() }
    }
}

/// A lane's rows up to a cap, then a window onto the newest of them that
/// follows each new row, so a settled lane shows how it ended. Shared by the
/// lane card and the Fleet.
private struct CompanionFollowingWindow<Content: View>: View {
    var revision: Int
    var scale: CGFloat
    @ViewBuilder var content: () -> Content
    @State private var height: CGFloat = 0

    private var cap: CGFloat { 220 * scale }

    var body: some View {
        let tall = height > cap + 1
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: tall) {
                VStack(alignment: .leading, spacing: 0) {
                    content()
                        .padding(10 * scale)
                        .background(GeometryReader { geometry in
                            Color.clear.onChange(of: geometry.size.height, initial: true) { _, value in height = value }
                        })
                    Color.clear.frame(height: 0).id("lane-end")
                }
            }
            .scrollDisabled(!tall)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: max(min(height, cap), 36 * scale))
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(tall ? 0 : 1), .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 22 * scale)
                    Color.black
                }
            }
            .onChange(of: revision, initial: true) { _, _ in proxy.scrollTo("lane-end", anchor: .bottom) }
            .onChange(of: tall) { _, _ in proxy.scrollTo("lane-end", anchor: .bottom) }
        }
    }
}

/// One Panel lane as its Fleet draws it.
struct CompanionFleetMember: Identifiable {
    /// ChatTranscriptFleets.Member.encoded.
    var id: String
    var name: String
    var model: String
    var brand: CompanionPresentation
    var task: String
    /// Who dispatched it.
    var lead: String
    var status: String
    var running: Bool
    var failed: Bool
    /// Changes as the lane's rows do, so its window follows them.
    var revision: Int
    var stop: (() -> Void)?
    /// Settled without finishing: stopped, interrupted, set aside.
    var dimmed: Bool { !running && !failed && status != "Done" && !status.isEmpty }
}

/// A Fleet on the phone, as on the Mac: the Fleet's own row (its caller, how
/// it is doing, a provider mark per lane), closed by default. A tap on a mark
/// shows that lane below, as its lane card would: the member's mark, name,
/// model and task, its status and Stop, over the same capped, self-following
/// window, or every row after a tap on that header. The shown lane's mark, or
/// the chevron, closes the Fleet again. The rim takes the shown lane's
/// accent, or the caller's while closed, and is stronger while the Fleet runs.
private struct CompanionFleetCard<Content: View>: View {
    var caller: String
    var callerAccent: Color
    var members: [CompanionFleetMember]
    @Binding var selection: String?
    @Binding var open: Bool
    @Binding var showsAll: Bool
    var scale: CGFloat
    @ViewBuilder var content: (CompanionFleetMember) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var running: Bool { members.contains(where: \.running) }
    private var shown: CompanionFleetMember? {
        guard open else { return nil }
        return members.first { $0.id == selection } ?? members.first(where: \.running) ?? members.first
    }
    private var summary: String {
        ChatTranscriptFleets.summary(total: members.count, running: members.filter(\.running).count,
                                     failed: members.filter(\.failed).count, done: members.filter { $0.status == "Done" }.count)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: CompanionTheme.blockRadius + 2, style: .continuous)
        let member = shown
        let accent = member?.brand.accent ?? callerAccent
        VStack(alignment: .leading, spacing: 0) {
            top
            if let member {
                Rectangle().fill(accent.opacity(running ? 0.30 : 0.16)).frame(height: 0.5)
                header(member)
                Rectangle().fill(accent.opacity(member.running ? 0.30 : 0.16)).frame(height: 0.5)
                if showsAll {
                    content(member).padding(10 * scale)
                } else {
                    CompanionFollowingWindow(revision: member.revision, scale: scale) { content(member) }.id(member.id)
                }
            }
        }
        .background(shape.fill(accent.opacity(running ? 0.06 : 0.03)))
        .background(shape.fill(CompanionTheme.raised))
        .overlay(shape.strokeBorder(accent.opacity(running ? 0.55 : 0.22), lineWidth: running ? 1.1 : 0.75))
        .clipShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Fleet, " + caller + ", \(members.count) lanes, " + summary)
    }

    // MARK: The Fleet's row

    /// One line where it fits (iPad), otherwise the marks under the title,
    /// and on a narrow phone the Fleet's state on a line of its own.
    private var top: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8 * scale) {
                title
                marks.fixedSize()
                Spacer(minLength: 4 * scale)
                state
                chevron
            }
            VStack(alignment: .leading, spacing: 2 * scale) {
                HStack(spacing: 6 * scale) {
                    title
                    Spacer(minLength: 4 * scale)
                    state
                    chevron
                }
                scrollingMarks
            }
            VStack(alignment: .leading, spacing: 2 * scale) {
                HStack(spacing: 6 * scale) {
                    title
                    Spacer(minLength: 4 * scale)
                    chevron
                }
                state
                scrollingMarks
            }
        }
        .padding(.leading, 10 * scale).padding(.trailing, 6 * scale).padding(.vertical, 5 * scale)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
    }

    private var title: some View {
        HStack(spacing: 5 * scale) {
            Image(systemName: "square.stack.3d.up.fill").font(.system(size: 11 * scale, weight: .semibold))
                .foregroundStyle(callerAccent).accessibilityHidden(true)
            Text("Fleet").font(.system(size: 13 * scale, weight: .semibold)).foregroundStyle(CompanionTheme.ink).lineLimit(1).fixedSize()
            Text(caller).font(.system(size: 11.5 * scale)).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
        }
    }

    private var state: some View {
        HStack(spacing: 5 * scale) {
            if running { ChatSharedSpinner(accent: callerAccent, size: 10 * scale).accessibilityHidden(true) }
            Text(summary).font(.system(size: 11 * scale, weight: .medium))
                .foregroundStyle(running ? callerAccent : CompanionTheme.secondary).lineLimit(1).truncationMode(.middle)
        }
        // The caller's name gives way first on a narrow phone.
        .layoutPriority(1)
    }

    private var chevron: some View {
        Button(action: toggle) {
            Image(systemName: "chevron.down").font(.system(size: 10 * scale, weight: .semibold)).foregroundStyle(CompanionTheme.secondary)
                .rotationEffect(.degrees(open ? 180 : 0))
                .frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(open ? "Collapse the Fleet" : "Expand the Fleet")
    }

    private var scrollingMarks: some View {
        ScrollView(.horizontal, showsIndicators: false) { marks }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private var marks: some View {
        HStack(spacing: 4 * scale) {
            ForEach(members) { member in mark(member) }
        }
    }

    private func mark(_ member: CompanionFleetMember) -> some View {
        let chosen = shown?.id == member.id
        let corner = RoundedRectangle(cornerRadius: 7 * scale, style: .continuous)
        return Button { choose(member) } label: {
            CompanionProviderMark(presentation: member.brand, size: 16 * scale)
                .opacity(member.dimmed ? 0.45 : 1)
                .frame(width: 30 * scale, height: 30 * scale)
                .background(corner.fill(chosen ? member.brand.accent.opacity(0.18) : Color.clear))
                .overlay(corner.strokeBorder(chosen ? member.brand.accent.opacity(0.75) : member.running ? member.brand.accent.opacity(0.35) : .clear,
                                             lineWidth: chosen ? 1.1 : 0.75))
                .overlay(alignment: .bottomTrailing) {
                    if member.running || member.failed {
                        Circle().fill(member.failed ? CompanionTheme.yolo : member.brand.accent)
                            .frame(width: 7 * scale, height: 7 * scale)
                            .overlay(Circle().strokeBorder(CompanionTheme.raised, lineWidth: 1))
                            .offset(x: 1, y: 1)
                    }
                }
                .frame(minWidth: 34, minHeight: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(member.name + ", " + member.model + (member.status.isEmpty ? "" : ", " + member.status)
                            + (member.task.isEmpty ? "" : ", " + member.task))
        .accessibilityHint(chosen ? "Closes the Fleet." : "Shows this lane.")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    // MARK: The shown lane

    private func header(_ member: CompanionFleetMember) -> some View {
        HStack(spacing: 8 * scale) {
            CompanionProviderMark(presentation: member.brand, size: 16 * scale)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5 * scale) {
                    Text(member.name).font(.system(size: 13 * scale, weight: .semibold)).foregroundStyle(CompanionTheme.ink).lineLimit(1)
                        .layoutPriority(1)
                    Text(member.model).font(.system(size: 11.5 * scale)).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
                }
                if !member.task.isEmpty {
                    Text(member.task).font(.system(size: 11.5 * scale, weight: .medium)).foregroundStyle(CompanionTheme.ink.opacity(0.85))
                        .lineLimit(1).truncationMode(.tail)
                }
            }
            Spacer(minLength: 4 * scale)
            HStack(spacing: 5 * scale) {
                if member.running { ChatSharedSpinner(accent: member.brand.accent, size: 10 * scale).accessibilityHidden(true) }
                Text(member.status).font(.system(size: 11 * scale, weight: .medium))
                    .foregroundStyle(member.running ? member.brand.accent : member.failed ? CompanionTheme.yolo : CompanionTheme.secondary)
                    .lineLimit(1).fixedSize()
            }
            if let stop = member.stop {
                Button(action: stop) {
                    Image(systemName: "stop.fill").font(.system(size: 10 * scale, weight: .semibold))
                        .frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(CompanionTheme.secondary)
                .accessibilityLabel("Stop " + member.name)
                .accessibilityHint("The rest of the Fleet carries on.")
            }
            Image(systemName: showsAll ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 10 * scale, weight: .semibold)).foregroundStyle(CompanionTheme.secondary)
                .frame(width: 24, height: 32)
                .accessibilityHidden(true)
        }
        .padding(.leading, 10 * scale).padding(.trailing, 6 * scale).padding(.vertical, 6 * scale)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggleAll)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(member.name + ", " + member.model + (member.task.isEmpty ? "" : ", " + member.task) + ", " + member.status
                            + (member.lead.isEmpty ? "" : ", dispatched by " + member.lead))
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(showsAll ? "Every row" : "Latest rows")
        .accessibilityAction(named: showsAll ? "Show the latest rows" : "Show every row", toggleAll)
        .accessibilityActions { if let stop = member.stop { Button("Stop " + member.name, action: stop) } }
    }

    // MARK: Choosing

    /// A mark shows its lane; the shown lane's mark closes the Fleet again.
    private func choose(_ member: CompanionFleetMember) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            if open && shown?.id == member.id {
                open = false
            } else {
                selection = member.id
                open = true
            }
        }
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            if !open, selection == nil { selection = (members.first(where: \.running) ?? members.first)?.id }
            open.toggle()
        }
    }

    private func toggleAll() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { showsAll.toggle() }
    }
}

/// The user's bubble hugs its text up to 85% of the reading column and sits
/// against the trailing edge.
private struct CompanionBubbleLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width.map { $0 * 0.85 }, height: proposal.height))
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let size = subviews[0].sizeThatFits(ProposedViewSize(width: bounds.width * 0.85, height: nil))
        subviews[0].place(at: CGPoint(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing, proposal: ProposedViewSize(size))
    }
}

/// A reply laid out as the Mac lays it out: headings that step down, lists
/// that hang, quotes behind a bar, tables and fenced code. Each block is
/// Equatable, so a piece of a reply sets only the block it lands in again.
private struct CompanionMessageText: View, Equatable {
    let text: String
    var size: CGFloat = 13
    var streaming = false
    var body: some View {
        let blocks = CompanionMarkdown.blocks(text, streaming: streaming)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                CompanionMessageBlock(block: block, size: size).equatable()
                    .padding(.top, index == 0 ? 0 : gap(blocks[index - 1], block))
            }
        }.lineSpacing(size * 0.16)
    }

    /// Space above a block: list items sit close, a heading keeps more above
    /// it than below, and everything else stands a paragraph apart.
    private func gap(_ previous: CompanionMarkdown.Block, _ block: CompanionMarkdown.Block) -> CGFloat {
        switch (previous, block) {
        case (.item, .item): return size * 0.3
        case (_, .heading): return size * 1.2
        case (.heading, _): return size * 0.5
        default: return size * 0.75
        }
    }
}

private struct CompanionMessageBlock: View, Equatable {
    let block: CompanionMarkdown.Block
    let size: CGFloat

    var body: some View {
        switch block {
        case .paragraph(let source): prose(source)
        case .heading(let level, let source):
            let scaled = size * (level == 1 ? 1.38 : level == 2 ? 1.2 : level == 3 ? 1.08 : 1)
            inline(source, size: scaled).font(.system(size: scaled, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
        case .item(let marker, let first, let content, let source):
            // The marker ends a gap before the column the text hangs from, so
            // wrapped lines and nested lists line up under the text above them.
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(marker).font(.system(size: size)).monospacedDigit().foregroundStyle(CompanionTheme.secondary)
                    .frame(minWidth: (content - first - CompanionMarkdown.markerGap) * size, alignment: .trailing).fixedSize()
                    .padding(.trailing, CompanionMarkdown.markerGap * size)
                prose(source)
            }.padding(.leading, first * size).accessibilityElement(children: .combine)
        case .continuation(let indent, let source): prose(source).padding(.leading, indent * size)
        case .quote(let source):
            prose(source).foregroundStyle(CompanionTheme.secondary).padding(.leading, 12)
                .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 1).fill(CompanionTheme.secondary.opacity(0.45)).frame(width: 2) }
        case .rule: CompanionTheme.hairline.frame(height: 1).accessibilityHidden(true)
        case .table(let headers, let rows, let alignments): table(headers, rows, alignments)
        case .code(let language, let source): CompanionCodeBlock(language: language, code: source, size: size)
        }
    }

    private func prose(_ source: String) -> some View {
        inline(source, size: size).font(.system(size: size)).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Selectable, with a swatch after each colour code and inline code on a
    /// soft chip; fenced code above stays plain.
    private func inline(_ source: String, size: CGFloat) -> some View {
        ChatSharedHexText(text: (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            .map(Self.chipped) ?? AttributedString(source), size: size)
    }

    private static func chipped(_ text: AttributedString) -> AttributedString {
        var chipped = text
        for range in text.runs.filter({ $0.inlinePresentationIntent?.contains(.code) == true }).map(\.range) {
            chipped[range].backgroundColor = CompanionTheme.selection
        }
        return chipped
    }

    private func table(_ headers: [String], _ rows: [[String]], _ alignments: [CompanionMarkdown.Alignment]) -> some View {
        let cells = [headers] + rows, columns = headers.count
        func grid(natural: Bool) -> some View {
            CompanionTableLayout(columns: columns, minimum: size * 5.5, maximum: size * 20, natural: natural) {
                ForEach(0..<cells.count * columns, id: \.self) { index in
                    let row = index / columns, column = index % columns
                    inline(cells[row][column], size: size).font(.system(size: size, weight: row == 0 ? .semibold : .regular))
                        .multilineTextAlignment(alignments[column].text)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignments[column].frame)
                        .background(row == 0 ? CompanionTheme.raised : .clear)
                        .overlay(alignment: .top) { if row > 0 { CompanionTheme.hairline.frame(height: 1) } }
                        .accessibilityAddTraits(row == 0 ? .isHeader : [])
                }
            }
        }
        let shape = RoundedRectangle(cornerRadius: CompanionTheme.blockRadius, style: .continuous)
        return ViewThatFits(in: .horizontal) {
            grid(natural: false)
            ScrollView(.horizontal, showsIndicators: false) { grid(natural: true).fixedSize() }
        }.clipShape(shape).overlay(shape.strokeBorder(CompanionTheme.hairline, lineWidth: 1))
            .accessibilityElement(children: .contain).accessibilityLabel("Table, \(columns) columns, \(rows.count) rows")
    }
}

/// A table sized by what it holds. A column's natural width is that of its
/// widest cell among the header and the first rows, up to `maximum`. Offered
/// more than the columns need, they share the room in proportion; offered
/// less, they give up width and their text wraps, down to `minimum` or their
/// natural width if that is smaller. The ideal width is those floors, so a
/// table scrolls sideways only when even they cannot fit; `natural` makes it
/// the natural width instead, for the table inside that scroll view.
private struct CompanionTableLayout: Layout {
    var columns: Int
    var minimum: CGFloat
    var maximum: CGFloat
    var natural = false
    struct Cache { var wanted: [CGFloat] = []; var widths: [CGFloat] = []; var heights: [CGFloat] = [] }
    func makeCache(subviews: Subviews) -> Cache { Cache() }
    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

    private func measure(_ width: CGFloat?, _ subviews: Subviews, _ cache: inout Cache) {
        if cache.wanted.isEmpty {
            cache.wanted = (0..<columns).map { column in
                stride(from: column, to: min(subviews.count, columns * 9), by: columns)
                    .map { min(maximum, ceil(subviews[$0].sizeThatFits(.unspecified).width)) }.max() ?? minimum
            }
        }
        let wanted = cache.wanted, floors = wanted.map { min($0, minimum) }
        let most = wanted.reduce(0, +), least = floors.reduce(0, +)
        let offered = width.flatMap { $0.isFinite ? $0 : nil } ?? (natural ? most : least)
        let widths = offered >= most ? wanted.map { $0 * offered / most }
            : offered > least ? zip(wanted, floors).map { $0 - ($0 - $1) * (most - offered) / (most - least) } : floors
        guard widths != cache.widths else { return }
        cache.widths = widths; cache.heights = []
        for index in subviews.indices {
            if index % widths.count == 0 { cache.heights.append(0) }
            let fitted = subviews[index].sizeThatFits(ProposedViewSize(width: widths[index % widths.count], height: nil))
            cache.heights[index / widths.count] = max(cache.heights[index / widths.count], ceil(fitted.height))
        }
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        measure(proposal.width, subviews, &cache)
        return CGSize(width: cache.widths.reduce(0, +), height: cache.heights.reduce(0, +))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        measure(bounds.width, subviews, &cache)
        var y = bounds.minY
        for row in cache.heights.indices {
            var x = bounds.minX
            for column in cache.widths.indices {
                subviews[row * cache.widths.count + column].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: cache.widths[column], height: cache.heights[row]))
                x += cache.widths[column]
            }
            y += cache.heights[row]
        }
    }
}

/// A fenced block: its language and a copy button over a hairline, then the
/// code in the shared syntax colours. Lines never wrap; a block wider than the
/// column scrolls sideways and fades at the edge it runs under. Long blocks
/// fold past ~20 lines and reveal the rest on demand while Copy keeps it all.
private struct CompanionCodeBlock: View {
    let language: String
    let code: String
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var expanded = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: CompanionTheme.blockRadius, style: .continuous)
        let preview = CompanionCode.preview(code)
        let collapsed = preview != nil && !expanded
        let displayed = collapsed ? (preview?.text ?? code) : code
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Text(language).font(.system(size: size * 0.85, weight: .medium)).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
                    if let preview {
                        Text(language.isEmpty ? "\(preview.totalLines) lines" : "· \(preview.totalLines) lines")
                            .font(.system(size: size * 0.8))
                            .foregroundStyle(CompanionTheme.secondary.opacity(0.8))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Button {
                    CompanionClipboard.copy(code)
                    CompanionHaptic.light.play()
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { copied = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { copied = false } }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                        .font(.system(size: size * 0.85, weight: .medium)).foregroundStyle(CompanionTheme.secondary)
                        .padding(.horizontal, 12).frame(minHeight: 36).contentShape(Rectangle())
                }.buttonStyle(.plain).companionHover().accessibilityLabel(copied ? "Copied" : "Copy code")
            }.padding(.leading, 12)
            CompanionTheme.hairline.frame(height: 1)
            ViewThatFits(in: .horizontal) {
                lines(displayed)
                ScrollView(.horizontal, showsIndicators: false) { lines(displayed).padding(.trailing, 14) }
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.93), .init(color: .clear, location: 1)],
                                         startPoint: .leading, endPoint: .trailing))
            }
            if let preview {
                CompanionTheme.hairline.frame(height: 1)
                Button {
                    CompanionHaptic.light.play()
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: size * 0.72, weight: .semibold))
                        Text(expanded ? "Show less" : preview.expandLabel)
                            .font(.system(size: size * 0.85, weight: .medium))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(CompanionTheme.secondary)
                    .padding(.horizontal, 12).frame(minHeight: 36).frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).companionHover()
                .accessibilityLabel(expanded ? "Show less code" : preview.expandLabel)
            }
        }
        .background(CompanionTheme.cardFill).clipShape(shape).overlay(shape.strokeBorder(CompanionTheme.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain).accessibilityLabel(language.isEmpty ? "Code block" : "Code block, \(language)")
    }

    private func lines(_ text: String) -> some View {
        let spacing = size * 0.14
        return Text(CompanionCode.painted(text, language: language, dark: scheme == .dark))
            .font(.system(size: size * 0.92, design: .monospaced)).lineSpacing(spacing).textSelection(.enabled).fixedSize()
            .padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading)
            .background { if CompanionCode.isDiff(language) { CompanionDiffBands(text: text, lineSpacing: spacing) } }
            .padding(.vertical, 10)
    }
}

/// Syntax colour for fenced code, built once per code, language and
/// appearance. A reply lays out again on every streamed token, and the blocks
/// it has finished should not be coloured again for it.
enum CompanionCode {
    struct Preview: Equatable {
        static let defaultVisibleLines = 20
        static let defaultMinimumHiddenLines = 3

        let text: String
        let totalLines: Int
        let hiddenLines: Int

        var expandLabel: String {
            hiddenLines == 1 ? "Show 1 more line" : "Show \(hiddenLines) more lines"
        }
    }

    private final class Painted: NSObject {
        let text: AttributedString
        init(_ text: AttributedString) { self.text = text }
    }
    private static let paintings: NSCache<NSString, Painted> = {
        let cache = NSCache<NSString, Painted>()
        cache.countLimit = 96
        return cache
    }()

    static func isDiff(_ language: String) -> Bool { ["diff", "patch"].contains(language.lowercased()) }

    /// Matches the Mac transcript's fold rule: cap tall blocks at ~20 lines
    /// only when hiding lines saves real vertical room.
    static func preview(_ code: String, visibleLines: Int = Preview.defaultVisibleLines,
                        minimumHidden: Int = Preview.defaultMinimumHiddenLines) -> Preview? {
        guard visibleLines > 0, !code.isEmpty else { return nil }
        let minHidden = max(1, minimumHidden)
        var lineCount = 1
        var cutIndex: String.Index?
        var index = code.startIndex
        while index < code.endIndex {
            let character = code[index]
            if character == "\n" || character == "\r\n" {
                if lineCount == visibleLines { cutIndex = index }
                lineCount += 1
            }
            code.formIndex(after: &index)
        }
        let hidden = lineCount - visibleLines
        guard let cutIndex, hidden >= minHidden else { return nil }
        return Preview(text: String(code[..<cutIndex]), totalLines: lineCount, hiddenLines: hidden)
    }

    static func painted(_ code: String, language: String, dark: Bool) -> AttributedString {
        let key = "\(dark ? 1 : 0)\u{1F}\(language)\u{1F}\(code)" as NSString
        if let known = paintings.object(forKey: key) { return known.text }
        var text = AttributedString(code)
        for token in ChatCodeHighlight.tokens(code, language: language) {
            guard let range = Range(token.range, in: text) else { continue }
            text[range].foregroundColor = colour(token.kind, dark: dark)
        }
        paintings.setObject(Painted(text), forKey: key)
        return text
    }

    static func colour(_ kind: ChatCodeHighlight.Kind, dark: Bool) -> Color {
        let rgb = ChatCodeHighlight.colour(kind, dark: dark)
        return Color(.sRGB, red: Double(rgb >> 16 & 255) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255, opacity: 1)
    }

    /// Each line of a diff as the shared highlighter reads it: added, removed
    /// or, for context and headers, neither.
    static func diffLines(_ text: String) -> [ChatCodeHighlight.Kind?] {
        let tokens = ChatCodeHighlight.tokens(text, language: "diff")
        var kinds: [ChatCodeHighlight.Kind?] = [], offset = 0, next = 0
        // Split as the tokens are counted, in UTF-16, where a CRLF ends a line too.
        for line in text.utf16.split(separator: 10, omittingEmptySubsequences: false) {
            while next < tokens.count, tokens[next].range.location < offset { next += 1 }
            let kind = next < tokens.count && tokens[next].range.location == offset ? tokens[next].kind : nil
            kinds.append(kind == .added || kind == .removed ? kind : nil)
            offset += line.count + 1
        }
        return kinds
    }
}

/// Faint green and red behind a diff's added and removed lines. The text in
/// front is one selectable Text of unwrapped lines, so each line takes an
/// equal share of its height; `limit` is where that text stops and says how
/// many lines it left out.
struct CompanionDiffBands: View {
    var text: String
    var lineSpacing: CGFloat = 0
    var limit: Int?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geometry in
            let all = CompanionCode.diffLines(text)
            let kinds = limit.map { all.count > $0 ? Array(all.prefix($0)) + [nil] : all } ?? all
            let pitch = (geometry.size.height + lineSpacing) / CGFloat(max(1, kinds.count))
            ForEach([ChatCodeHighlight.Kind.added, .removed], id: \.self) { kind in
                Path { path in
                    for index in kinds.indices where kinds[index] == kind {
                        path.addRect(CGRect(x: 0, y: CGFloat(index) * pitch - lineSpacing / 2, width: geometry.size.width, height: pitch))
                    }
                }.fill(CompanionCode.colour(kind, dark: scheme == .dark).opacity(scheme == .dark ? 0.14 : 0.10))
            }
        }.accessibilityHidden(true)
    }
}

/// Small, bounded block grammar for the companion, reading what the desktop's
/// ChatTableParser and ChatMarkdownBlocks read: fenced code, tables with
/// their column alignment, ATX headings, bullet and numbered lists with their
/// nesting, quotes and rules. Inline emphasis and links use Foundation's
/// Markdown parser; the blocks get native SwiftUI structure without a WebView
/// or third-party dependency.
enum CompanionMarkdown {
    enum Alignment: Equatable {
        case leading, center, trailing
        var frame: SwiftUI.Alignment { self == .trailing ? .topTrailing : self == .center ? .top : .topLeading }
        var text: TextAlignment { self == .trailing ? .trailing : self == .center ? .center : .leading }
    }

    enum Block: Equatable {
        case paragraph(String)
        case heading(Int, String)
        /// A list item: its marker as drawn, the column the marker's space
        /// starts in and the column its text hangs from, then the text. The
        /// columns are in ems of the reading size, as on the Mac.
        case item(String, Double, Double, String)
        /// A paragraph under a list item, hanging from that item's text column.
        case continuation(Double, String)
        case quote(String)
        case rule
        case table([String], [[String]], [Alignment])
        case code(String, String)
    }

    /// A numbered marker's room, a bullet's, and the gap before the text, in ems.
    static let orderedWidth = 1.9, bulletWidth = 1.4, markerGap = 0.45

    private struct Level { let indent: Int; let content: Double; let bullet: Bool }
    /// The prose block lines are joining: one block ends where the next kind begins.
    private enum Open: Equatable { case paragraph, item(String, Double, Double), continuation(Double), quote }

    /// While a reply streams its last line is still being written, so that
    /// line cannot open a code block or join a table until its newline
    /// arrives: unfinished Markdown stays readable as it is.
    static func blocks(_ source: String, streaming: Bool = false) -> [Block] {
        guard source.utf8.count <= 256 * 1024 else { return [.paragraph(source)] }
        let lines = source.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        func complete(_ index: Int) -> Bool { !streaming || index < lines.count - 1 }
        var result: [Block] = [], index = 0, tableCount = 0
        var open: Open?, text: [String] = [], levels: [Level] = []
        func flush() {
            defer { open = nil; text.removeAll(keepingCapacity: true) }
            let value = text.joined(separator: "\n")
            switch open {
            case .paragraph:
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(.paragraph(trimmed)) }
            case .item(let marker, let first, let content): result.append(.item(marker, first, content, value))
            case .continuation(let indent): result.append(.continuation(indent, value))
            case .quote: result.append(.quote(value))
            case nil: break
            }
        }
        func join(_ kind: Open, _ line: String) {
            if open != kind { flush(); open = kind }
            text.append(line)
        }
        while index < lines.count {
            let line = lines[index]
            // A backtick info string cannot hold backticks: ```x``` is inline code.
            if let opener = fence(line), opener.marker == "~" || !opener.info.contains("`"), complete(index) {
                flush(); levels = []
                let indent = line.prefix(while: { $0 == " " }).count
                let language = String(opener.info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first ?? "")
                index += 1
                var code: [String] = [], closed = false
                while index < lines.count {
                    let body = lines[index]
                    index += 1
                    // Only the opener's character, at least as many times and
                    // with nothing after it, closes the block; anything shorter
                    // or followed by text is part of the code.
                    if let end = fence(body), end.marker == opener.marker, end.count >= opener.count, end.info.isEmpty {
                        closed = true; break
                    }
                    code.append(String(body.dropFirst(min(indent, body.prefix(while: { $0 == " " }).count))))
                }
                // An unfinished block keeps everything after its opener except
                // the empty line a trailing newline leaves and, while it
                // streams, a closing fence that is only half typed.
                if !closed, let last = code.last,
                   last.isEmpty || (streaming && last.trimmingCharacters(in: .whitespaces).allSatisfy { $0 == opener.marker }) {
                    code.removeLast()
                }
                result.append(.code(language, code.joined(separator: "\n")))
                continue
            }
            if tableCount < 16, index + 1 < lines.count, complete(index + 1),
               let header = cells(lines[index]), let separators = cells(lines[index + 1]),
               header.count <= 12, header.count == separators.count, let alignments = alignments(separators) {
                flush(); levels = []; index += 2
                var rows: [[String]] = []
                // A row wider than the header ends the table, as on the desktop,
                // so its text stays visible instead of losing the extra cells.
                while index < lines.count, rows.count < 128, complete(index), let row = cells(lines[index]), row.count <= header.count {
                    rows.append(row + Array(repeating: "", count: header.count - row.count))
                    index += 1
                }
                result.append(.table(header, rows, alignments)); tableCount += 1; continue
            }
            index += 1
            // A blank line ends a paragraph but keeps a list open; an
            // unindented paragraph closes it. Nesting follows the leading
            // indentation, a tab counting to the next four.
            var indent = 0
            for character in line {
                if character == " " { indent += 1 } else if character == "\t" { indent += 4 - indent % 4 } else { break }
            }
            let value = line.drop { $0 == " " || $0 == "\t" }
            guard !value.isEmpty else { flush(); continue }
            if indent <= 3 {
                let hashes = value.prefix { $0 == "#" }.count
                if (1...6).contains(hashes), value.dropFirst(hashes).first.map({ $0 == " " || $0 == "\t" }) ?? true {
                    flush(); levels = []
                    var title = value.dropFirst(hashes).trimmingCharacters(in: .whitespaces)
                    if title.allSatisfy({ $0 == "#" }) { title = "" }
                    else if let close = title.range(of: #"\s+#+$"#, options: .regularExpression) { title.removeSubrange(close) }
                    if !title.isEmpty { result.append(.heading(hashes, title)) }
                    continue
                }
                let compact = value.filter { $0 != " " && $0 != "\t" }
                if compact.count >= 3, let mark = compact.first, "-*_".contains(mark), compact.allSatisfy({ $0 == mark }) {
                    flush(); levels = []
                    result.append(.rule); continue
                }
                if value.first == ">" {
                    levels = []
                    let quoted = value.dropFirst()
                    join(.quote, String(quoted.first == " " ? quoted.dropFirst() : quoted)); continue
                }
            }
            if let (marker, ordered, rest) = listMarker(value) {
                while let last = levels.last, last.indent >= indent { levels.removeLast() }
                let parent = levels.last?.content ?? 0, content = parent + (ordered ? orderedWidth : bulletWidth)
                // System fonts draw ◦ filled at text size; a dash reads as nested.
                let symbol = ordered ? marker : levels.contains { $0.bullet } ? "–" : "•"
                levels.append(Level(indent: indent, content: content, bullet: !ordered))
                flush(); open = .item(symbol, parent, content); text = [rest]
            } else if indent > 0 {
                while let last = levels.last, last.indent >= indent { levels.removeLast() }
                guard let owner = levels.last else { join(.paragraph, line); continue }
                // Straight after its item the line is more of that item's
                // text; after a blank line it is a paragraph of its own.
                if case .item(_, _, let content) = open, content == owner.content { text.append(String(value)) }
                else { join(.continuation(owner.content), String(value)) }
            } else {
                levels = []
                join(.paragraph, line)
            }
        }
        flush()
        return result.isEmpty ? [.paragraph(source)] : result
    }

    private static func listMarker(_ value: Substring) -> (String, Bool, String)? {
        func spaced(_ rest: Substring) -> String? {
            guard let first = rest.first, first == " " || first == "\t" else { return nil }
            return String(rest.drop { $0 == " " || $0 == "\t" })
        }
        if let first = value.first, "-*+".contains(first) {
            return spaced(value.dropFirst()).map { (String(first), false, $0) }
        }
        let digits = value.prefix { $0.isASCII && $0.isNumber }
        guard (1...9).contains(digits.count) else { return nil }
        let after = value.dropFirst(digits.count)
        guard let delimiter = after.first, delimiter == "." || delimiter == ")" else { return nil }
        return spaced(after.dropFirst()).map { (digits + String(delimiter), true, $0) }
    }

    /// Four-space indentation is code, and quoted lines are outside the fence
    /// and table grammar.
    private static func unindented(_ line: String) -> Substring? {
        let spaces = line.prefix(while: { $0 == " " }).count
        guard spaces <= 3, !line.hasPrefix("\t") else { return nil }
        let value = line.dropFirst(spaces)
        guard !value.hasPrefix(">"), !value.hasPrefix("\t") else { return nil }
        return value
    }

    private static func fence(_ line: String) -> (marker: Character, count: Int, info: String)? {
        guard let value = unindented(line), let first = value.first, first == "`" || first == "~" else { return nil }
        let count = value.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        return (first, count, value.dropFirst(count).trimmingCharacters(in: .whitespaces))
    }

    /// Unescaped pipes outside matching backtick runs split columns. An
    /// escaped pipe is cell text, inside code spans too, so `a\|b` is one cell
    /// reading a|b; other escapes stay for the inline renderer.
    private static func cells(_ line: String) -> [String]? {
        guard let value = unindented(line) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        let characters = Array(trimmed)
        var parts: [String] = [], part = "", codeRun: Int?
        var index = 0, pipe = false, lastWasPipe = false
        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count {
                if characters[index + 1] != "|" { part.append(character) }
                part.append(characters[index + 1]); index += 2; lastWasPipe = false
            } else if character == "`" {
                var end = index + 1
                while end < characters.count, characters[end] == "`" { end += 1 }
                let count = end - index
                if codeRun == count { codeRun = nil } else if codeRun == nil { codeRun = count }
                part += String(repeating: "`", count: count); index = end; lastWasPipe = false
            } else if character == "|", codeRun == nil {
                parts.append(part.trimmingCharacters(in: .whitespaces)); part = ""
                pipe = true; lastWasPipe = true; index += 1
            } else {
                part.append(character); index += 1; lastWasPipe = false
            }
        }
        guard pipe, codeRun == nil else { return nil }
        parts.append(part.trimmingCharacters(in: .whitespaces))
        if trimmed.hasPrefix("|") { parts.removeFirst() }
        if lastWasPipe { parts.removeLast() }
        return parts.isEmpty ? nil : parts
    }

    /// A delimiter row: three or more dashes per cell, with a colon at either
    /// end setting that column's alignment.
    private static func alignments(_ cells: [String]) -> [Alignment]? {
        var result: [Alignment] = []
        for cell in cells {
            var dashes = cell[...]
            let leading = dashes.first == ":", trailing = dashes.last == ":"
            if leading { dashes = dashes.dropFirst() }
            if trailing, !dashes.isEmpty { dashes = dashes.dropLast() }
            guard dashes.count >= 3, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            result.append(leading && trailing ? .center : trailing ? .trailing : .leading)
        }
        return result
    }
}

/// Reading the thread puts the keyboard away: dragging it down, as in
/// Messages, or tapping it. Taps still reach the rows' own controls.
struct CompanionKeyboardDismissal: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(TapGesture().onEnded {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            })
        #else
        content
        #endif
    }
}

/// Where the transcript's viewport sits, and what moved it since the last report.
struct CompanionScrollPlacement: Equatable {
    /// How far the content runs below the viewport's bottom edge.
    var distanceFromEnd: CGFloat
    /// The viewport moved over unchanged content: a scroll, not growth.
    var scrolled: Bool
    /// The content or the viewport changed size.
    var resized: Bool
    /// A finger is on the content, or it is still gliding from one.
    var interacting: Bool
}

/// The tops of the transcript's rows on screen (CompanionRowMark), so the
/// probe can tell which row the reader is at and keep it where it is.
final class CompanionRowMarks {
    #if os(iOS)
    let views = NSHashTable<CompanionRowMark.Mark>.weakObjects()
    /// The probe, which a mark asks to look again when it stops or starts
    /// being a row the reader can be held by.
    weak var probe: UIView?
    #endif
}

#if os(iOS)
/// The top of one transcript row, behind it.
struct CompanionRowMark: UIViewRepresentable {
    let marks: CompanionRowMarks
    /// False for a row drawn above where it belongs (ChatTranscriptWindow's
    /// `borrowed`), which the reader is never held by.
    var holds = true
    func makeUIView(context: Context) -> Mark { Mark(marks: marks) }
    func updateUIView(_ view: Mark, context: Context) {
        guard view.holds != holds else { return }
        view.holds = holds
        // Which row the reader is at may have changed: look again.
        marks.probe?.setNeedsLayout()
    }

    final class Mark: UIView {
        let marks: CompanionRowMarks
        var holds = true
        init(marks: CompanionRowMarks) { self.marks = marks; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { marks.views.add(self) } else { marks.views.remove(self) }
        }
    }
}

/// Observes the transcript's own UIScrollView. SwiftUI reports no scroll
/// position before iOS 18, and preferences from inside the scroll view do not
/// reach it on current releases, so the viewport is read where it lives. The
/// probe never takes touches and adds no scroll view of its own.
///
/// It also pages history in, as the Mac's does: near either end of the
/// window it asks for a chunk more there, four screens ahead while the
/// reader is still and two while a finger or a glide moves the rows. And while
/// the reader is away from the latest, the row the viewport's top is in stays
/// where it is on screen whatever comes, goes or grows above it.
struct CompanionScrollProbe: UIViewRepresentable {
    /// The reader is at the latest row and means to stay there.
    var following: Bool
    var marks: CompanionRowMarks?
    /// Grow the window by a chunk above or below; nil when it cannot.
    var earlier: (() -> Void)?
    var later: (() -> Void)?
    let report: (CompanionScrollPlacement) -> Void
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {
        view.following = following; view.marks = marks; view.earlier = earlier; view.later = later; view.report = report
        marks?.probe = view
        view.attach()
        // Once this update is placed: hold the reader's row, then measure.
        view.setNeedsLayout(); view.queue()
    }
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.detach() }

    final class Probe: UIView {
        var following = false
        var marks: CompanionRowMarks?
        var earlier: (() -> Void)?
        var later: (() -> Void)?
        var report: (CompanionScrollPlacement) -> Void = { _ in }
        private weak var scroll: UIScrollView?
        private var observations: [NSKeyValueObservation] = []
        private var last: (offset: CGFloat, content: CGFloat, viewport: CGFloat)?
        private var queued = false
        private var growing = false
        /// The row the viewport's top edge was in, and where that row's top
        /// was in the content, when the layout or the reader last moved.
        private var spot: (row: UIView, y: CGFloat)?
        /// Screens of rows kept laid out beyond the viewport at either end of
        /// the window, as on the Mac (ChatTranscriptScrollObserver).
        static let stillReach: CGFloat = 4
        static let movingReach: CGFloat = 2

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { detach() } else { attach() }
        }

        // SwiftUI has placed every row by the time this view lays out, in the
        // same pass, before the frame is drawn: the window's change shows
        // with the reader's row already back where it was.
        override func layoutSubviews() {
            super.layoutSubviews()
            hold()
        }

        func attach() {
            guard window != nil else { return }
            var view = superview
            while let current = view, !(current is UIScrollView) { view = current.superview }
            guard let found = view as? UIScrollView, found !== scroll else { return }
            detach(); scroll = found
            let changed: (UIScrollView) -> Void = { [weak self] _ in self?.queue() }
            observations = [found.observe(\.contentOffset) { [weak self] scroll, _ in self?.note(); changed(scroll) },
                            found.observe(\.contentSize) { scroll, _ in changed(scroll) },
                            found.observe(\.bounds) { scroll, _ in changed(scroll) }]
            queue()
        }

        func detach() { observations.removeAll(); scroll = nil; last = nil; spot = nil }

        /// Rows the window gained or lost above the reader, or that grew
        /// there, moved the row the reader is at down or up the content. The
        /// offset moves by as much in the layout pass that moved it, measured
        /// from that row rather than the content's height, so rows growing at
        /// the bottom take no part, and from where it is in the content, so
        /// the reader's own scrolling never counts. Following, the end is held.
        private func hold() {
            defer { note() }
            guard !following, let scroll, let spot, spot.row.window != nil, spot.row.isDescendant(of: scroll) else { return }
            let moved = spot.row.convert(spot.row.bounds, to: scroll).minY - spot.y
            guard abs(moved) > 0.5 else { return }
            scroll.contentOffset.y += moved
        }

        /// The row the viewport's top edge is in, now: the last to start at
        /// or above it, or, above the first row, the first. A row drawn above
        /// where it belongs is passed over.
        private func note() {
            guard let scroll, let marks else { spot = nil; return }
            let top = scroll.contentOffset.y + scroll.adjustedContentInset.top
            var above: (row: UIView, y: CGFloat)?, below: (row: UIView, y: CGFloat)?
            for mark in marks.views.allObjects where mark.holds && mark.window != nil && mark.isDescendant(of: scroll) {
                let y = mark.convert(mark.bounds, to: scroll).minY
                if y <= top + 0.5 { if y > above?.y ?? -.infinity { above = (mark, y) } }
                else if y < below?.y ?? .infinity { below = (mark, y) }
            }
            spot = above ?? below
        }

        /// Near either end of the window while the reader is away from the
        /// latest, ask for a chunk more there: ahead while the rows are still,
        /// and while they move only once the end is near, since a step lays
        /// out every row the window holds again.
        private func reach() {
            guard !growing, let scroll else { return }
            let moving = scroll.isTracking || scroll.isDragging || scroll.isDecelerating
            let viewport = scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom
            // Following, only rows too few to fill the screen ask for more.
            guard !following || scroll.contentSize.height <= viewport else { return }
            let reach = max(1, viewport) * (moving ? Self.movingReach : Self.stillReach)
            let above = scroll.contentOffset.y + scroll.adjustedContentInset.top
            let below = scroll.contentSize.height - (scroll.contentOffset.y + scroll.bounds.height - scroll.adjustedContentInset.bottom)
            guard let grow = (above < reach ? earlier : nil) ?? (below < reach ? later : nil) else { return }
            growing = true
            // Never inside the update or layout pass this may be called from.
            DispatchQueue.main.async { [weak self] in self?.growing = false; grow() }
        }

        /// Offsets change inside UIKit and SwiftUI layout; report once, after it.
        func queue() {
            guard !queued else { return }
            queued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.queued = false
                self.measure()
            }
        }

        private func measure() {
            guard let scroll else { return }
            let content = scroll.contentSize.height, viewport = scroll.bounds.height
            let previous = last
            // The keyboard resizes the viewport inside its own animation. A
            // viewport that follows the latest row goes to the end on that
            // animation's curve, so the row rides up with the composer; left to
            // the report below, it would be scrolled there afterwards, at once.
            let end = max(-scroll.adjustedContentInset.top, content + scroll.adjustedContentInset.bottom - viewport)
            if following, let previous, abs(previous.viewport - viewport) > 0.5, abs(end - scroll.contentOffset.y) > 0.5,
               scroll.layer.animation(forKey: "bounds.origin") == nil,
               let ride = scroll.layer.animation(forKey: "bounds.size")?.copy() as? CABasicAnimation {
                ride.keyPath = "bounds.origin"
                ride.fromValue = CGPoint(x: 0, y: scroll.contentOffset.y - end)
                ride.toValue = CGPoint.zero
                ride.delegate = nil
                scroll.contentOffset.y = end
                scroll.layer.add(ride, forKey: "bounds.origin")
            }
            let offset = scroll.contentOffset.y
            let distance = content + scroll.adjustedContentInset.bottom - (offset + viewport)
            last = (offset, content, viewport)
            let resized = previous.map { abs($0.content - content) > 0.5 || abs($0.viewport - viewport) > 0.5 } ?? true
            let scrolled = !resized && previous.map { abs($0.offset - offset) > 0.5 } ?? false
            report(CompanionScrollPlacement(distanceFromEnd: distance, scrolled: scrolled, resized: resized,
                                            interacting: scroll.isTracking || scroll.isDragging || scroll.isDecelerating))
            reach()
            // Moving rows stop without a change to observe: look again once
            // they are still, to lay out what the next scroll will want.
            if !settling, scroll.isTracking || scroll.isDragging || scroll.isDecelerating {
                settling = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.settling = false; self?.queue() }
            }
        }
        private var settling = false
    }
}
#else
/// The package also builds for macOS tests, where the Mac app's own
/// transcript follows its viewport; nothing is observed here.
struct CompanionScrollProbe: View {
    var following: Bool
    var marks: CompanionRowMarks?
    var earlier: (() -> Void)?
    var later: (() -> Void)?
    let report: (CompanionScrollPlacement) -> Void
    var body: some View { Color.clear }
}
struct CompanionRowMark: View {
    let marks: CompanionRowMarks
    var holds = true
    var body: some View { Color.clear.frame(height: 0) }
}
#endif
