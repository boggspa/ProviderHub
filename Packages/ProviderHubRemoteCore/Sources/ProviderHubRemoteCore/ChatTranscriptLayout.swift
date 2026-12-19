import Foundation

// Canonical source shared with macOS through Source/ChatTranscriptLayout.swift.
// The transcript as it is drawn, kept free of views and of ChatModel so the
// native test harness can exercise it with its own records. Nothing here
// changes saved text: copy, recall and the runtime still see every entry.

/// What the outline needs from a recorded entry. ChatEntry conforms in the
/// app; tests supply a small record of their own.
public protocol ChatTranscriptItem {
    var id: String { get }
    var time: Double? { get }
    var kind: String { get }
    var text: String { get }
    var reasoningSummary: String? { get }
    var reasoningSeconds: Double? { get }
    var providerActivityLine: String? { get }
    var recorded: Bool? { get }
    var presentationRole: String? { get }
    var contributionID: String? { get }
    var hasReactions: Bool { get }
    var hasAttachments: Bool { get }
    var route: String { get }
    var tool: String? { get }
    var summary: String? { get }
    var detail: String? { get }
    var isError: Bool { get }
    var memberID: String? { get }
    var memberName: String? { get }
    var agentID: String? { get }
    var agentIDs: [String]? { get }
    /// Files a recorded patch changed; empty for every other record.
    var changedFiles: [String] { get }
    /// A Panel lane's row: the dispatch its member works on (ChatTranscriptLanes).
    var dispatchID: String? { get }
}

extension ChatTranscriptItem {
    public var isError: Bool { false }
    public var time: Double? { nil }
    public var changedFiles: [String] { [] }
    public var reasoningSummary: String? { nil }
    public var reasoningSeconds: Double? { nil }
    public var providerActivityLine: String? { nil }
    public var recorded: Bool? { nil }
    public var presentationRole: String? { nil }
    public var contributionID: String? { nil }
    public var hasReactions: Bool { false }
    public var dispatchID: String? { nil }
    public var thoughtLabel: String {
        guard let seconds = reasoningSeconds, seconds.isFinite, seconds >= 0 else { return "Thought" }
        if seconds < 1 { return "Thought for <1s" }
        let minutes = seconds >= 60
        let value = (minutes ? seconds / 60 : seconds).rounded(.down)
        return "Thought for " + String(format: "%.0f", value) + (minutes ? "m" : "s")
    }
    public var hasAttachments: Bool { false }
    fileprivate var hasReplyContent: Bool { hasAttachments || !ChatReplySources.isBlank(text) }
    public var isHiddenReaction: Bool { kind == "tool" && tool == "react_to_message" && !isError }
    fileprivate var hasReasoningSummary: Bool { reasoningSummary?.isEmpty == false }
    fileprivate var speakerKey: String {
        (memberID ?? "") + "\u{1F}" + route + "\u{1F}" + (contributionID ?? "")
    }

    /// A tool round can still contain a deliverable or a request. Only short
    /// plain updates with a later confirmed answer may recede into the work.
    fileprivate var isRoutineUpdate: Bool {
        guard presentationRole == "progress", !hasAttachments, !hasReactions,
              !isError, recorded != false, text.utf8.count <= 600 else { return false }
        let update = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !update.contains(where: { $0.isNewline || "?？؟⚠`".contains($0) }) else { return false }
        return !["warning", "caution", "important", "blocked", "failed", "error", "approval", "permission",
                 "risk", "cannot", "can't", "can’t", "need your", "]("].contains(where: update.contains)
    }
}

/// The visible attribution for one emoji, in the message's recorded arrival
/// order. Keep the first reactor on the chip and everyone in its help text.
public struct ChatReactionCluster: Identifiable {
    public var emoji: String
    public var names: [String]
    public var mine: Bool
    public var id: String { emoji }
    public var label: String {
        let first = names.first ?? "Team member"
        return names.count > 1 ? first + " + \(names.count - 1) more" : first
    }
    public var caption: String {
        let who = names.count <= 2 ? names.joined(separator: " and ")
            : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        return who + " reacted " + emoji
    }

    public static func group(_ reactions: [(emoji: String, author: String, name: String)]) -> [Self] {
        var result: [Self] = []
        for reaction in reactions {
            let recordedName = reaction.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = recordedName.isEmpty ? (reaction.author == "user" ? "You" : "Team member") : recordedName
            let mine = reaction.author == "user"
            if let index = result.firstIndex(where: { $0.emoji == reaction.emoji }) {
                result[index].names.append(name)
                result[index].mine = result[index].mine || mine
            } else {
                result.append(Self(emoji: reaction.emoji, names: [name], mine: mine))
            }
        }
        return result
    }
}

/// Recorded wall-clock time only; legacy rows deliberately have no label.
public enum ChatSectionTime {
    public static func label(_ time: Double?, now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard let time, time.isFinite else { return nil }
        let date = Date(timeIntervalSince1970: time)
        let format = DateFormatter()
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "d MMM yyyy HH:mm"
        return format.string(from: date)
    }
    public static func help(_ time: Double?) -> String? {
        guard let time, time.isFinite else { return nil }
        let format = DateFormatter()
        format.dateStyle = .full; format.timeStyle = .long
        return format.string(from: Date(timeIntervalSince1970: time))
    }
}

/// The conversation grouped by speaker. A completed contribution can collect
/// its progress updates, reasoning and tools in one inspectable work history.
/// Unmarked replies keep their own place in the conversation.
public struct ChatTranscriptSegment<Item: ChatTranscriptItem>: Identifiable {
    public enum Content {
        /// The header for a speaker block; the item is the block's first record.
        case speaker(Item)
        case entry(Item)
        case fold([Item])
        /// The recorded edits for a finished turn (see ChatTurnChanges).
        case changes([Item])
    }
    /// The space above a row: wide between speakers, tight inside a block.
    public enum Spacing: Equatable { case none, speaker, header, item }

    public let content: Content
    public let spacing: Spacing
    /// The speaker block this row follows, so a notice can say whose
    /// checkpoint it records. Nil when no speaker came before it.
    public let previousSpeaker: Item?

    public var id: String {
        switch content {
        case .speaker(let item): return "speaker-" + item.id
        case .entry(let item): return item.id
        case .fold(let items): return Self.foldID(items)
        case .changes(let items): return "changes-" + (items.first?.id ?? "")
        }
    }
    public var isSpeaker: Bool { if case .speaker = content { return true }; return false }

    public static var minimumFold: Int { 2 }
    public static func foldID(_ items: [Item]) -> String { "fold-" + (items.first?.id ?? "") }

    /// Repeat a member's model at the start of a visible page and when it changes.
    public static func repeatedModels(in page: [Self]) -> Set<String> {
        var routes: [String: String] = [:]
        return Set(page.compactMap { segment -> String? in
            guard case .speaker(let entry) = segment.content, let member = entry.memberID,
                  entry.memberName?.isEmpty == false else { return nil }
            return routes.updateValue(entry.route, forKey: member) == entry.route ? segment.id : nil
        })
    }

    /// Paging may cut into a member section. Keep its header with the visible
    /// tail so the first message still has an author and its recorded time.
    public static func visibleTail(_ segments: [Self], limit: Int, liveEntryIDs: Set<String> = []) -> [Self] {
        let start = max(0, segments.count - max(1, limit))
        // A member's new activity can join a section above the paged tail.
        // Include only its live segment and author header, not the entire
        // intervening history. Keep stable IDs/order and avoid duplicates.
        guard start > 0 else { return segments }
        let tail = Array(segments[start...])
        guard !liveEntryIDs.isEmpty else { return withSectionHeader(tail, start: start, in: segments) }
        var missing = liveEntryIDs
        var headers = Set<String>()
        var earlier: [Self] = []
        if let speaker = segments[start].sectionHeaderID { headers.insert(speaker) }
        for index in segments.indices.reversed() {
            if missing.isEmpty && headers.isEmpty { break }
            let segment = segments[index]
            switch segment.content {
            case .entry(let item):
                guard missing.remove(item.id) != nil else { continue }
            case .fold(let items):
                let previousCount = missing.count
                for item in items { missing.remove(item.id) }
                guard missing.count < previousCount else { continue }
            case .speaker(let item):
                guard headers.remove(item.id) != nil else { continue }
            case .changes: continue
            }
            if index < start {
                if let speaker = segment.sectionHeaderID { headers.insert(speaker) }
                earlier.append(segment)
            }
        }
        return earlier.isEmpty ? tail : earlier.reversed() + tail
    }

    private var sectionHeaderID: String? {
        switch content {
        case .entry(let item) where item.kind == "assistant" || item.kind == "tool": return previousSpeaker?.id
        case .fold: return previousSpeaker?.id
        default: return nil
        }
    }

    fileprivate static func withSectionHeader(_ slice: [Self], start: Int, in segments: [Self]) -> [Self] {
        guard start > 0, let speaker = slice.first?.sectionHeaderID else { return slice }
        let headerID = "speaker-" + speaker
        guard let header = segments[..<start].last(where: { $0.id == headerID }) else { return slice }
        return [header] + slice
    }

    /// Match work to a later answer in the same contribution. An interruption,
    /// a new instruction, or a different member's answer never completes it.
    private static func completedWork(_ items: [Item], open: Bool, isLive: (Item) -> Bool) -> Set<String> {
        var closed = !open
        var answers = Set<String>()
        var work = Set<String>()
        for item in items.reversed() {
            if item.kind == "user" { closed = true; answers.removeAll(); continue }
            guard closed else { continue }
            guard item.kind == "assistant" || item.kind == "tool" else {
                answers.removeAll(); continue
            }
            let key = item.speakerKey
            if item.isError || isLive(item) || item.recorded == false {
                answers.remove(key); continue
            }
            if item.kind == "assistant", item.hasReplyContent {
                if item.presentationRole == "answer" { answers.insert(key) }
                else if answers.contains(key), item.isRoutineUpdate { work.insert(item.id) }
                else { answers.remove(key) }
            } else if answers.contains(key) { work.insert(item.id) }
        }
        return work
    }

    /// Preserve first-arrival section order while routing later tools back to
    /// their member. Boundaries include hidden notices, so no work crosses a
    /// steer/checkpoint. Empty model rounds never open another section.
    private static func sections(_ items: [Item], work: Set<String>, isLive: (Item) -> Bool) -> (items: [Item], starts: Set<String>) {
        var output: [Item] = []
        var groups: [[Item]] = []
        var current: [String: Int] = [:]
        var starts: Set<String> = []
        func flush() {
            output.append(contentsOf: groups.flatMap { $0 })
            groups.removeAll(); current.removeAll()
        }
        for item in items {
            guard item.memberID != nil, item.kind == "assistant" || item.kind == "tool" else {
                flush(); output.append(item); continue
            }
            if item.kind == "assistant", !item.hasReplyContent, !item.hasReasoningSummary, !isLive(item) { continue }
            let key = item.speakerKey
            let reply = item.kind == "assistant" && item.hasReplyContent && !work.contains(item.id)
            if reply || current[key] == nil {
                current[key] = groups.count
                groups.append([])
                starts.insert(item.id)
            }
            groups[current[key]!].append(item)
        }
        flush()
        return (output, starts)
    }

    /// `open` says the last turn is still being worked, so its close-out waits.
    public static func outline(_ items: [Item], open: Bool = false, isLive: (Item) -> Bool) -> [ChatTranscriptSegment] {
        // Hide successful reactions before grouping, so a reaction
        // never creates a speaker header, reorders peers, or pads a tool fold.
        // Their records remain available to the runtime and saved history;
        // failed calls still explain why no reaction appeared on the message.
        let visible = items.filter { !$0.isHiddenReaction }
        let work = completedWork(visible, open: open, isLive: isLive)
        let grouped = sections(visible, work: work, isLive: isLive)
        let arrival = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var result: [ChatTranscriptSegment] = []
        var speaker: String?
        var lastSpeaker: Item?
        var opened = false
        var run: [Item] = []
        var turn: [Item] = []

        func push(_ content: Content, _ spacing: Spacing) {
            result.append(ChatTranscriptSegment(content: content, spacing: result.isEmpty ? .none : spacing,
                                                previousSpeaker: lastSpeaker))
        }
        func pushInBlock(_ content: Content) {
            push(content, opened ? .header : .item)
            opened = false
        }
        func flush() {
            guard let first = run.first else { return }
            // Keep a narrated call folded between completing it and the next
            // model round, even when the strip has moved to a different step.
            let narrated = run.count == 1 && first.kind == "tool" && result.last.map { segment in
                if case .entry(let previous) = segment.content { return previous.presentationRole == "progress" }
                return false
            } == true
            if run.count >= minimumFold || work.contains(first.id) || narrated || (first.kind == "tool" && isLive(first)) {
                pushInBlock(.fold(run))
            } else {
                run.forEach { pushInBlock(.entry($0)) }
            }
            run.removeAll()
        }
        /// The disclosure describes recorded edits only, independent of Git.
        func closeTurn() {
            defer { turn.removeAll() }
            let changed = turn.filter { !$0.changedFiles.isEmpty }.sorted { arrival[$0.id, default: 0] < arrival[$1.id, default: 0] }
            guard !changed.isEmpty else { return }
            flush()
            speaker = nil; opened = false
            push(.changes(changed), .speaker)
        }

        for item in grouped.items {
            if item.kind == "tool", ["request_user_input", "request_user_input_async", "wait_for_user_input"].contains(item.tool ?? ""), item.isError != true { continue }
            if item.kind == "user" { closeTurn() } else { turn.append(item) }
            switch item.kind {
            case "assistant", "tool":
                if item.kind == "assistant", !item.hasReplyContent, !item.hasReasoningSummary, !isLive(item) { continue }
                let key = item.speakerKey
                let followsWork = item.presentationRole == "answer" && run.last.map { work.contains($0.id) } == true
                if key != speaker || (grouped.starts.contains(item.id) && !followsWork) {
                    flush()
                    speaker = key
                    push(.speaker(item), .speaker)
                    lastSpeaker = item; opened = true
                }
                let completedThought = item.kind == "assistant" && item.hasReasoningSummary && !item.hasReplyContent
                    && (!isLive(item) || item.recorded == true || item.reasoningSeconds != nil)
                let localTool = item.kind == "tool" && item.agentID == nil && item.agentIDs?.isEmpty != false
                if !item.isError && !item.hasAttachments && (completedThought || localTool || (item.kind == "assistant" && work.contains(item.id))) {
                    run.append(item)
                } else {
                    flush(); pushInBlock(.entry(item))
                }
            default:
                if item.kind == "notice", ChatNotice.style(item.text) == .hidden { continue }
                flush()
                speaker = nil; opened = false
                push(.entry(item), .speaker)
            }
        }
        flush()
        if !open { closeTurn() }
        return result
    }
}

/// The run of the outline a transcript lays out. An eager stack measures
/// every row it holds on every update, so it holds a window rather than a
/// whole long chat: the latest page while the reader follows it, and while
/// they read history, a run held by the row it starts at, so rows that arrive
/// never push one out of it. It grows a chunk at a time at whichever end the
/// reader nears and lets go of the far end past `cap`; the view keeps what is
/// on screen where it is whenever the window changes above it.
public struct ChatTranscriptWindow: Equatable {
    public enum Start: Equatable {
        /// The latest page, which moves on as rows arrive.
        case tail
        /// A segment, by id. Rows that arrive above it, as an earlier page
        /// from the Mac does on the phone, stay out until the window grows.
        case segment(String)
    }

    /// Segments in the latest page.
    public static let page = 100
    /// Segments in each step the window grows by.
    public static let chunk = 25
    /// The most segments a held window lays out: updates cost what the
    /// window holds, so reading far back costs no more than twice following.
    public static let cap = 2 * page

    public var start = Start.tail
    /// The last segment, by id; nil runs to the latest row, or to `cap`.
    public var last: String?

    public init() {}

    /// Where the window starts and ends in this outline.
    public func range<Item>(in segments: [ChatTranscriptSegment<Item>]) -> Range<Int> {
        let tail = max(0, segments.count - Self.page)
        let lower: Int
        switch start {
        case .tail: lower = tail
        case .segment(let id): lower = Self.index(of: id, in: segments) ?? tail
        }
        var upper = last.flatMap { Self.index(of: $0, in: segments) }.map { $0 + 1 } ?? segments.count
        if start != .tail { upper = min(upper, lower + Self.cap) }
        return lower..<max(lower, upper)
    }

    /// The rows to draw, and whether there are rows beyond either end. The
    /// latest page also brings live rows from above it, as `visibleTail`
    /// does; a held window does not, so nothing above it grows while it is read.
    ///
    /// `borrowed` names the rows drawn above where they belong: the header of
    /// a section the window starts inside, so its first row keeps its author,
    /// and live rows above the latest page. Rows the window gains can arrive
    /// between one of them and the rest, so none is a row to hold the reader by.
    public func visible<Item>(_ segments: [ChatTranscriptSegment<Item>], liveEntryIDs: Set<String> = [])
        -> (segments: [ChatTranscriptSegment<Item>], hasEarlier: Bool, hasLater: Bool, borrowed: Set<String>) {
        let range = range(in: segments)
        let rows = start == .tail
            ? ChatTranscriptSegment.visibleTail(segments, limit: Self.page, liveEntryIDs: liveEntryIDs)
            : ChatTranscriptSegment.withSectionHeader(Array(segments[range]), start: range.lowerBound, in: segments)
        // Every row of the range is drawn, in order, after any from above it.
        let borrowed = Set(rows.prefix(max(0, rows.count - range.count)).map(\.id))
        return (rows, range.lowerBound > 0, range.upperBound < segments.count, borrowed)
    }

    /// Held where it is: from now on its first row stays first, whatever arrives.
    public func held<Item>(in segments: [ChatTranscriptSegment<Item>]) -> Self {
        guard start == .tail, !segments.isEmpty else { return self }
        var held = self
        held.start = Self.start(at: range(in: segments).lowerBound, in: segments)
        return held
    }

    /// A chunk more above, letting go of rows past `cap` at the far end;
    /// nil when the window starts at the first row, or is still the latest
    /// page, which grows only once it is held.
    public func earlier<Item>(in segments: [ChatTranscriptSegment<Item>]) -> Self? {
        let lower = range(in: segments).lowerBound
        guard start != .tail, lower > 0 else { return nil }
        var grown = self
        grown.start = Self.start(at: max(0, lower - Self.chunk), in: segments)
        return grown
    }

    /// A chunk more below, letting go of rows past `cap` at the top; nil
    /// when the window runs to the latest row.
    public func later<Item>(in segments: [ChatTranscriptSegment<Item>]) -> Self? {
        let range = range(in: segments)
        guard range.upperBound < segments.count else { return nil }
        let upper = min(segments.count, range.upperBound + Self.chunk)
        var grown = self
        grown.last = upper == segments.count ? nil : segments[upper - 1].id
        if upper - range.lowerBound > Self.cap { grown.start = Self.start(at: upper - Self.cap, in: segments) }
        return grown
    }

    /// What a jump to a segment shows: this window when the segment is in
    /// it; the latest rows out to it when they fit in a held window;
    /// otherwise a page around it, which grows as the reader moves.
    public func around<Item>(_ index: Int, in segments: [ChatTranscriptSegment<Item>]) -> Self {
        guard segments.indices.contains(index) else { return self }
        if range(in: segments).contains(index) { return held(in: segments) }
        var window = Self()
        if segments.count - max(0, index - 20) <= Self.cap {
            window.start = Self.start(at: max(0, index - 20), in: segments)
        } else {
            window.start = Self.start(at: max(0, index - Self.page / 2), in: segments)
            window.last = segments[min(segments.count - 1, index + Self.page / 2)].id
        }
        return window
    }

    private static func start<Item>(at index: Int, in segments: [ChatTranscriptSegment<Item>]) -> Start {
        .segment(segments[index].id)
    }

    /// A segment by id. The outline can regroup the rows it names: an entry
    /// joins a fold of tool rows, a fold or a speaker's section gains rows
    /// from an earlier page above its first. Then it is found by the row
    /// it started with, wherever that now sits.
    private static func index<Item>(of id: String, in segments: [ChatTranscriptSegment<Item>]) -> Int? {
        if let index = segments.firstIndex(where: { $0.id == id }) { return index }
        var entry = Substring(id)
        for prefix in ["speaker-", "fold-", "changes-"] where entry.hasPrefix(prefix) { entry = entry.dropFirst(prefix.count); break }
        return segments.firstIndex { segment in
            switch segment.content {
            case .entry(let item): return item.id == entry
            case .fold(let items), .changes(let items): return items.contains { $0.id == entry }
            case .speaker: return false
            }
        }
    }
}

/// The fixed patterns this file reads the host's own phrasing with. Swift's
/// Regex needs macOS 13; the old-Mac remote runs on macOS 11, so these are
/// NSRegularExpression, compiled once.
struct ChatLayoutPattern {
    static let read = ChatLayoutPattern(#"^Read (.+) \(line (\d+), limit (\d+)\)$"#)
    static let search = ChatLayoutPattern(#"^Search (.+) for (.+) \(glob (.+)\)$"#)
    static let todo = ChatLayoutPattern(#"^- \[(pending|in_progress|completed)(?: by (.+?))?\] ([A-Za-z0-9][A-Za-z0-9_.-]*): (.+)$"#)
    static let sourceLink = ChatLayoutPattern(#"\[((?:\\.|[^\]\\])*)\]\(<([^<>\s]+)>\)"#)

    private let regex: NSRegularExpression
    private init(_ pattern: String) { regex = try! NSRegularExpression(pattern: pattern) }

    /// Capture groups of the first match; a group that took no part is "".
    func groups(in text: String) -> [String]? {
        match(text, from: text.startIndex, anchored: false)?.groups
    }

    /// A match that must begin exactly at `start`, and where it ends.
    func prefix(of text: String, from start: String.Index) -> (groups: [String], end: String.Index)? {
        match(text, from: start, anchored: true)
    }

    private func match(_ text: String, from start: String.Index, anchored: Bool) -> (groups: [String], end: String.Index)? {
        guard let found = regex.firstMatch(in: text, options: anchored ? [.anchored] : [], range: NSRange(start..., in: text)),
              let range = Range(found.range, in: text) else { return nil }
        let groups = (1..<found.numberOfRanges).map { index in
            Range(found.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
        return (groups, range.upperBound)
    }
}

/// Added/removed counts from recorded patches; headers never count as edits.
public struct ChatPatchStats: Equatable {
    public init(added: Int = 0, removed: Int = 0) { self.added = added; self.removed = removed }
    public var added = 0
    public var removed = 0

    public static func count(_ text: String) -> ChatPatchStats? {
        var stats = ChatPatchStats()
        var isPatch = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("@@") || line.hasPrefix("*** ") || line.hasPrefix("+++ ") || line.hasPrefix("--- ") { isPatch = true; continue }
            if line.hasPrefix("+") { stats.added += 1 } else if line.hasPrefix("-") { stats.removed += 1 }
        }
        return isPatch && stats.added + stats.removed > 0 ? stats : nil
    }

    public static func + (lhs: ChatPatchStats, rhs: ChatPatchStats) -> ChatPatchStats {
        ChatPatchStats(added: lhs.added + rhs.added, removed: lhs.removed + rhs.removed)
    }
}

/// Shared summary of the exact records in a folded tool run. Keep glyph order,
/// counts, failures and the latest step identical on both shells.
public struct ChatToolFoldSummary: Equatable {
    public var glyphs: [String]
    public var activity: String
    public var steps: Int
    public var files: Int
    public var stats: ChatPatchStats?
    public var failed: Bool
    public var latest: String

    public static func activity<Item: ChatTranscriptItem>(_ items: [Item]) -> String {
        var tools: [String?] = []
        var thoughts = 0, updates = 0
        var thoughtLabel = ""
        for item in items {
            if item.kind != "assistant" { tools.append(item.tool) }
            else if item.hasReplyContent || item.providerActivityLine != nil { updates += 1 }
            else { thoughts += 1; thoughtLabel = item.thoughtLabel }
        }
        var parts: [String] = []
        if thoughts > 0 { parts.append(thoughts == 1 ? thoughtLabel : "\(thoughts) thoughts") }
        if updates > 0 { parts.append(updates == 1 ? "1 update" : "\(updates) updates") }
        if !tools.isEmpty { parts.append(ChatToolDisplay.activity(tools)) }
        return parts.joined(separator: ", ")
    }

    public static func collect<Item: ChatTranscriptItem>(_ items: [Item]) -> Self {
        var glyphs: [String] = []
        for item in items {
            let glyph: String
            if item.kind == "assistant" {
                glyph = item.hasReplyContent || item.providerActivityLine != nil ? "team_status" : "reasoning"
            } else {
                glyph = ChatToolDisplay.glyph(item.tool)
            }
            if !glyphs.contains(glyph) { glyphs.append(glyph) }
        }
        // Keep thinking visible even after three distinct kinds of tool have run.
        if let index = glyphs.firstIndex(of: "reasoning"), index >= 3 {
            glyphs.remove(at: index)
            glyphs.insert("reasoning", at: 2)
        }
        let patches = items.filter { $0.tool == "apply_patch" }.compactMap {
            ChatPatchStats.count($0.detail?.isEmpty == false ? $0.detail! : $0.text)
        }
        let latest = items.last.map { item in
            if item.kind == "assistant" { return item.providerActivityLine ?? "" }
            let step = ChatToolDisplay.describe(tool: item.tool, summary: item.summary ?? item.text, live: item.detail == "Running…")
            return step.verb + (step.subject.isEmpty ? "" : " " + step.subject)
        }
        return Self(glyphs: Array(glyphs.prefix(3)), activity: activity(items), steps: items.count,
            files: Set(items.flatMap(\.changedFiles)).count,
            stats: patches.isEmpty ? nil : patches.reduce(ChatPatchStats(), +),
            failed: items.contains(where: \.isError), latest: latest ?? "")
    }
}

/// What a turn did to files, read from its recorded patches:
/// one row per file, in first-touched order, with the members who changed it,
/// its line counts and its diff sections. Edits made through shell commands
/// are not seen here; the Changes tab reads the workspace itself.
public struct ChatTurnChanges: Equatable {
    public struct File: Equatable, Identifiable {
        public var path: String
        public var members: [String] = []
        public var added = 0
        public var removed = 0
        public var diff = ""
        public var id: String { path }
        public init(path: String, members: [String] = [], added: Int = 0, removed: Int = 0, diff: String = "") {
            self.path = path; self.members = members; self.added = added; self.removed = removed; self.diff = diff
        }
    }
    public var files: [File] = []
    public var added: Int { files.reduce(0) { $0 + $1.added } }
    public var removed: Int { files.reduce(0) { $0 + $1.removed } }

    public static func collect<Item: ChatTranscriptItem>(_ items: [Item]) -> ChatTurnChanges {
        var result = ChatTurnChanges()
        func index(_ path: String) -> Int {
            if let found = result.files.firstIndex(where: { $0.path == path }) { return found }
            result.files.append(File(path: path)); return result.files.count - 1
        }
        for item in items where !item.changedFiles.isEmpty {
            let member = item.memberName ?? "Chat"
            let sections = item.tool == "apply_patch" ? self.sections(item.detail ?? item.text) : []
            for path in item.changedFiles + sections.map(\.path) where !path.isEmpty {
                let at = index(path)
                if !result.files[at].members.contains(member) { result.files[at].members.append(member) }
            }
            for section in sections {
                let at = index(section.path)
                result.files[at].added += section.added; result.files[at].removed += section.removed
                result.files[at].diff += (result.files[at].diff.isEmpty ? "" : "\n") + section.text
            }
        }
        return result
    }

    /// Splits apply_patch's unified diff ("--- a/x" then "+++ b/x" per file)
    /// into per-file sections. A deleted file is named by its "--- a/" line.
    public static func sections(_ diff: String) -> [(path: String, text: String, added: Int, removed: Int)] {
        var result: [(path: String, text: String, added: Int, removed: Int)] = []
        let lines = diff.split(separator: "\n", omittingEmptySubsequences: false)
        func name(_ line: Substring, _ marker: String) -> String? {
            let value = line.dropFirst(4).split(separator: "\t").first.map(String.init) ?? ""
            if value == "/dev/null" { return nil }
            return value.hasPrefix(marker) ? String(value.dropFirst(marker.count)) : value
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("--- "), index + 1 < lines.count, lines[index + 1].hasPrefix("+++ "),
               let path = name(lines[index + 1], "b/") ?? name(line, "a/") {
                result.append((path, String(line) + "\n" + lines[index + 1], 0, 0))
                index += 2; continue
            }
            if !result.isEmpty {
                let at = result.count - 1
                result[at].text += "\n" + line
                if line.hasPrefix("+") { result[at].added += 1 } else if line.hasPrefix("-") { result[at].removed += 1 }
            }
            index += 1
        }
        return result
    }
}

/// How a tool call reads in its row: a past-tense verb ("Ran", "Edited"),
/// what it acted on, and any quieter context. The runtime's summaries are
/// written for approval prompts ("Run in /path:\ncommand"), so the row
/// leads with the command instead of the folder every call shares.
public struct ChatToolDisplay: Equatable {
    public var verb: String
    public var subject: String = ""
    /// Commands and search patterns draw monospaced.
    public var code = false
    public var context: String = ""
    /// The complete command for a shell row, shown above its output.
    public var command: String?
    public init(verb: String, subject: String = "", code: Bool = false, context: String = "", command: String? = nil) {
        self.verb = verb; self.subject = subject; self.code = code; self.context = context; self.command = command
    }

    public static func describe(tool: String?, summary: String?, live: Bool = false) -> ChatToolDisplay {
        let name = tool ?? "tool"
        let summary = summary ?? ""
        func verb(_ done: String, _ doing: String) -> String { live ? doing : done }
        func after(_ prefix: String) -> String? {
            summary.hasPrefix(prefix) ? String(summary.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines) : nil
        }
        switch name {
        case "run_shell":
            if summary.hasPrefix("Run in "), let newline = summary.firstIndex(of: "\n") {
                let command = String(summary[summary.index(after: newline)...])
                let lines = command.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let first = lines.first ?? ""
                return ChatToolDisplay(verb: verb("Ran", "Running"), subject: lines.count > 1 ? first + " …" : first,
                                       code: true, command: command)
            }
            return fallback(verb("Ran a command", "Running a command"), name, summary)
        case "apply_patch":
            guard summary.hasPrefix("Apply patch:") else { return fallback(verb("Edited files", "Editing files"), name, summary) }
            var kinds = Set<String>(), files: [String] = []
            for line in summary.split(separator: "\n").dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2 else { continue }
                kinds.insert(parts[0])
                let target = parts[1].components(separatedBy: " → Move to: ").last ?? parts[1]
                files.append((target as NSString).lastPathComponent)
            }
            let shown = files.prefix(3).joined(separator: ", ") + (files.count > 3 ? " +\(files.count - 3) more" : "")
            if kinds == ["Add"] { return ChatToolDisplay(verb: verb("Created", "Creating"), subject: shown) }
            if kinds == ["Delete"] { return ChatToolDisplay(verb: verb("Deleted", "Deleting"), subject: shown) }
            return ChatToolDisplay(verb: verb("Edited", "Editing"), subject: shown)
        case "read_file":
            if let match = ChatLayoutPattern.read.groups(in: summary),
               let line = Int(match[1]), let limit = Int(match[2]) {
                return ChatToolDisplay(verb: verb("Read", "Reading"), subject: match[0],
                                       context: line > 1 ? "lines \(line)–\(line + max(0, limit - 1))" : "")
            }
            return fallback(verb("Read a file", "Reading a file"), name, summary)
        case "search_files":
            if let match = ChatLayoutPattern.search.groups(in: summary) {
                var pattern = match[1]
                if pattern.count >= 2, let quote = pattern.first, quote == "'" || quote == "\"", pattern.last == quote {
                    pattern = String(pattern.dropFirst().dropLast())
                }
                let path = match[0], glob = match[2]
                var context = path == "." ? "" : "in " + path
                if glob != "*" { context += (context.isEmpty ? "" : " · ") + glob }
                return ChatToolDisplay(verb: verb("Searched for", "Searching for"), subject: pattern, code: true, context: context)
            }
            return fallback(verb("Searched files", "Searching files"), name, summary)
        case "web_search":
            return ChatToolDisplay(verb: verb("Searched the web", "Searching the web"), subject: after("Web search:") ?? "")
        case "search_history": return ChatToolDisplay(verb: verb("Searched chat history", "Searching chat history"))
        case "read_history": return ChatToolDisplay(verb: verb("Read chat history", "Reading chat history"))
        case "record_decision": return ChatToolDisplay(verb: verb("Saved a decision note", "Saving a decision note"))
        case "forget_decision": return ChatToolDisplay(verb: verb("Forgot a decision note", "Forgetting a decision note"))
        case "blackboard_post":
            return ChatToolDisplay(verb: verb("Pinned to the Blackboard", "Pinning to the Blackboard"), subject: after("Pinned") ?? "", code: true)
        case "blackboard_remove":
            return ChatToolDisplay(verb: verb("Removed a Blackboard post", "Removing a Blackboard post"), subject: after("Removed") ?? "", code: true)
        case "blackboard_read": return ChatToolDisplay(verb: verb("Read the Blackboard", "Reading the Blackboard"))
        case "blackboard_attach":
            return ChatToolDisplay(verb: verb("Added to the Blackboard", "Adding to the Blackboard"), subject: after("Added") ?? "")
        case "todo_write":
            // "To-dos: 2/5 done" or "Shared to-dos: …", then the item now in progress.
            let lines = summary.split(separator: "\n", maxSplits: 1).map(String.init)
            let shared = summary.hasPrefix("Shared to-dos") || summary == "Update shared to-dos"
            let progress = lines.first.flatMap { line in ["To-dos:", "Shared to-dos:"].first(where: line.hasPrefix).map {
                String(line.dropFirst($0.count)).trimmingCharacters(in: .whitespaces) } } ?? ""
            return ChatToolDisplay(verb: shared ? verb("Updated shared to-dos", "Updating shared to-dos") : verb("Updated to-dos", "Updating to-dos"),
                                   subject: progress, context: lines.count > 1 ? lines[1] : "")
        case "todo_read": return ChatToolDisplay(verb: verb("Read to-dos", "Reading to-dos"))
        case "delegate":
            if let task = after("Continue helper:") {
                return ChatToolDisplay(verb: verb("Continued a helper", "Continuing a helper"), subject: task)
            }
            return ChatToolDisplay(verb: verb("Delegated", "Delegating"), subject: after("Delegate:") ?? summary)
        case "team_status":
            return ChatToolDisplay(verb: "Team outcome", subject: after("Team:") ?? summary)
        case "team_call":
            return ChatToolDisplay(verb: verb("Called", "Calling"), subject: after("Team call:") ?? summary)
        // A Panel lead's tools (docs/chat-panel.md).
        case "panel_dispatch":
            return ChatToolDisplay(verb: verb("Dispatched", "Dispatching"), subject: after("Panel dispatch:") ?? "")
        case "panel_assign": return ChatToolDisplay(verb: verb("Assigned a task", "Assigning a task"))
        case "panel_await": return ChatToolDisplay(verb: verb("Checked the lanes", "Watching the lanes"))
        default:
            return fallback(name, name, summary)
        }
    }

    /// A summary the parser does not recognise (a validation failure, say)
    /// is still shown, never dropped; only a bare repeat of the tool is.
    private static func fallback(_ verb: String, _ name: String, _ summary: String) -> ChatToolDisplay {
        let first = summary.split(separator: "\n").first.map(String.init) ?? ""
        return ChatToolDisplay(verb: verb, subject: first == name || first.hasPrefix(name + " ") ? "" : first)
    }

    /// The glyph a tool draws in its row and in a fold's header.
    public static func glyph(_ tool: String?) -> String {
        switch tool {
        case "run_shell": return "run_shell"
        case "apply_patch": return "apply_patch"
        case "search_files": return "search_files"
        case "web_search": return "web_search"
        case "search_history", "read_history", "record_decision", "forget_decision": return "memory"
        case "blackboard_post", "blackboard_remove", "blackboard_read", "blackboard_attach": return "blackboard"
        case "todo_write", "todo_read": return "todo"
        case "delegate": return "delegate"
        case "team_status": return "team_status"
        case "team_call", "panel_dispatch": return "handoff"
        case "panel_assign": return "todo"
        case "panel_await": return "team_status"
        default: return "read_file"
        }
    }

    /// "4 commands, 2 edits, 3 reads": what a folded run did, by kind, in the
    /// order kinds first appear.
    public static func activity(_ tools: [String?]) -> String {
        let nouns: [String: (String, String)] = [
            "run_shell": ("command", "commands"), "apply_patch": ("edit", "edits"), "read_file": ("read", "reads"),
            "search_files": ("search", "searches"), "web_search": ("web search", "web searches"),
            "search_history": ("recall", "recalls"), "read_history": ("recall", "recalls"),
            "record_decision": ("note", "notes"), "forget_decision": ("note", "notes"), "team_status": ("outcome", "outcomes"), "team_call": ("call", "calls"),
            "blackboard_post": ("pin", "pins"), "blackboard_remove": ("pin", "pins"), "blackboard_read": ("board read", "board reads"),
            "blackboard_attach": ("board file", "board files"),
            "todo_write": ("to-do update", "to-do updates"), "todo_read": ("to-do read", "to-do reads"),
            "panel_dispatch": ("dispatch", "dispatches"), "panel_assign": ("assignment", "assignments"),
            "panel_await": ("lane check", "lane checks")]
        var order: [String] = [], counts: [String: Int] = [:], plural: [String: String] = [:]
        for tool in tools {
            let noun = nouns[tool ?? ""] ?? ("step", "steps")
            if counts[noun.0] == nil { order.append(noun.0); plural[noun.0] = noun.1 }
            counts[noun.0, default: 0] += 1
        }
        return order.map { "\(counts[$0]!) " + (counts[$0]! == 1 ? $0 : plural[$0]!) }.joined(separator: ", ")
    }
}

/// One to-do as the to-do tools and both inspectors show it.
public struct ChatTodoItem: Equatable, Identifiable {
    public enum Status: String { case pending, inProgress = "in_progress", completed }
    public var id: String
    public var content: String
    public var status: Status
    /// Who claimed or finished a shared item; empty in a lane's own list.
    public var owner = ""
    public init(id: String, content: String, status: Status, owner: String = "") {
        self.id = id; self.content = content; self.status = status; self.owner = owner
    }
}

/// The checklist a to-do tool result carries. The host writes one line per
/// item, "- [status] id: content", or "- [status by Owner] …" in the shared
/// list; the row draws those lines as a checklist instead of raw text.
public enum ChatTodoChecklist {
    public static func parse(_ text: String) -> [ChatTodoItem]? {
        let items = text.split(separator: "\n").compactMap { line -> ChatTodoItem? in
            guard let match = ChatLayoutPattern.todo.groups(in: String(line)),
                  let status = ChatTodoItem.Status(rawValue: match[0]) else { return nil }
            return ChatTodoItem(id: match[2], content: match[3], status: status, owner: match[1])
        }
        return items.isEmpty ? nil : items
    }

    public static func progress(_ items: [ChatTodoItem]) -> (done: Int, total: Int) {
        (items.filter { $0.status == .completed }.count, items.count)
    }
}

/// Source links the runtime appends to a reply as a final "Sources:" line.
/// The row draws them as a compact disclosure; the saved and copied text
/// keeps the line exactly as written.
public enum ChatReplySources {
    public struct Link: Equatable, Identifiable {
        public var title: String
        public var url: String
        public var host: String
        public var id: String { url }
    }

    public static let marker = "Sources: "

    public static func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The reply body and its links. Anything that is not exactly the
    /// runtime's link list stays in the body, so prose that happens to say
    /// "Sources:" is never hidden.
    public static func split(_ text: String) -> (body: String, links: [Link]) {
        let range: Range<String.Index>
        if let found = text.range(of: "\n\n" + marker, options: .backwards) { range = found }
        else if text.hasPrefix(marker) { range = text.startIndex..<text.index(text.startIndex, offsetBy: marker.count) }
        else { return (text, []) }
        let list = String(text[range.upperBound...])
        var links: [Link] = []
        var cursor = list.startIndex
        while cursor < list.endIndex {
            guard let found = ChatLayoutPattern.sourceLink.prefix(of: list, from: cursor) else { return (text, []) }
            let url = found.groups[1]
            guard let parsed = URL(string: url), let host = parsed.host, ["http", "https"].contains(parsed.scheme ?? "") else { return (text, []) }
            let title = found.groups[0].replacingOccurrences(of: #"\\([\\\[\]])"#, with: "$1", options: .regularExpression)
            links.append(Link(title: title, url: url, host: host.hasPrefix("www.") ? String(host.dropFirst(4)) : host))
            cursor = found.end
            let rest = list[cursor...]
            if rest.hasPrefix(", ") { cursor = list.index(cursor, offsetBy: 2) } else if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return (text, []) } else { break }
        }
        guard !links.isEmpty else { return (text, []) }
        return (String(text[..<range.lowerBound]), links)
    }
}

/// Transcript notices: most read as a quiet divider; a Team or turn
/// checkpoint becomes a handoff line naming the speaker; a few routine ones
/// are hidden, including a Team member's checkpoint that only continues later
/// or finished as planned. The member's sign-off says the same, and the
/// turn's close-out table carries what changed. A member whose requests kept
/// failing gets one red line that expands to the attempts.
public enum ChatNotice {
    public enum Style: Equatable { case hidden, checkpoint, divider, failure }

    /// Saved by earlier builds on nearly every round of a long turn. The
    /// runtime no longer writes it; older chats still contain it.
    public static let contextTrimmed = "Older model context trimmed. The full visible transcript is kept."
    public static let checkpointPrefix = "Team contribution checkpoint reached."
    public static let turnCheckpointPrefix = "Turn checkpoint reached."
    public static let routineCheckpoints = ["resume after other members", "finished its contribution"]
    public static let failurePrefix = "Team member stopped after "

    public static func style(_ text: String) -> Style {
        if text.hasPrefix(failurePrefix) { return .failure }
        if text == contextTrimmed { return .hidden }
        if text.hasPrefix(checkpointPrefix), routineCheckpoints.contains(where: text.contains) { return .hidden }
        if text.hasPrefix(checkpointPrefix) || text.hasPrefix(turnCheckpointPrefix) { return .checkpoint }
        return .divider
    }

    public static func failureLine(_ text: String, member: String?) -> String {
        guard text.hasPrefix(failurePrefix), let member else { return text }
        return member + " stopped after " + text.dropFirst(failurePrefix.count)
    }

    /// "Sol reached a checkpoint · round budget used · continues after the
    /// other members". Known runtime wording maps to short phrases; anything
    /// else is kept as written so a new outcome is never lost.
    public static func checkpointLine(_ text: String, member: String?) -> String {
        let prefix = [checkpointPrefix, turnCheckpointPrefix].first { text.hasPrefix($0) } ?? ""
        let rest = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        var parts: [String] = []
        if rest.contains("budget was used up") { parts.append("round budget used") }
        if rest.contains("resume after other members") { parts.append("continues after the other members") }
        else if rest.contains("finished its contribution") { parts.append("contribution finished") }
        else if rest.contains("needs your answer") { parts.append("needs your answer") }
        else if rest.contains("send a message") { parts.append("send a message to continue") }
        else if parts.isEmpty, !rest.isEmpty { parts.append(rest.hasSuffix(".") ? String(rest.dropLast()) : rest) }
        let head = (member.map { $0 + " reached a checkpoint" } ?? "Checkpoint reached")
        return ([head] + parts).joined(separator: " · ")
    }
}

// MARK: - Panel lanes

/// A Panel's dispatched lanes (docs/chat-panel.md). A client that draws lane
/// cards gathers each lane's segments into one card segment where the lane's
/// first row would stand. The outline itself is built as for any Team, so a
/// turn's changed files still list a lane's edits, and a client without
/// cards keeps the rows inline.
public enum ChatTranscriptLanes {
    /// The kind of the stand-in item a card segment carries.
    public static let kind = "panelLane"
    /// A card segment's id, which is also its stand-in item's.
    public static func segmentID(_ dispatchID: String) -> String { "panel-lane-" + dispatchID }

    /// The card a row is drawn in; nil outside a lane and for a card itself.
    public static func card<Item: ChatTranscriptItem>(_ item: Item) -> String? {
        guard item.kind != kind, let lane = item.dispatchID, !lane.isEmpty else { return nil }
        return segmentID(lane)
    }

    /// The cards holding a live row, which a paged window keeps in view as it would the rows.
    public static func liveCards<Item: ChatTranscriptItem>(_ items: [Item], live: Set<String>) -> Set<String> {
        guard !live.isEmpty else { return [] }
        return Set(items.lazy.filter { live.contains($0.id) }.compactMap { card($0) })
    }

    private static func lane<Item: ChatTranscriptItem>(of segment: ChatTranscriptSegment<Item>) -> String? {
        switch segment.content {
        case .speaker(let item), .entry(let item):
            return card(item) == nil ? nil : item.dispatchID
        case .fold(let items):
            guard let first = items.first, card(first) != nil, items.allSatisfy({ $0.dispatchID == first.dispatchID }) else { return nil }
            return first.dispatchID
        case .changes:
            return nil
        }
    }

    /// The outline with each lane's segments replaced by one card segment.
    /// `make` builds the card's stand-in from the lane's id and first row:
    /// kind `kind`, id `segmentID(lane)` and the lane as its dispatchID.
    public static func gather<Item: ChatTranscriptItem>(_ segments: [ChatTranscriptSegment<Item>],
                                                        make: (_ dispatchID: String, _ first: Item) -> Item) -> [ChatTranscriptSegment<Item>] {
        guard segments.contains(where: { lane(of: $0) != nil }) else { return segments }
        var gathered: [ChatTranscriptSegment<Item>] = []
        var placed = Set<String>()
        for segment in segments {
            guard let id = lane(of: segment) else { gathered.append(segment); continue }
            guard placed.insert(id).inserted else { continue }
            let first: Item? = {
                switch segment.content {
                case .speaker(let item), .entry(let item): return item
                case .fold(let items): return items.first
                case .changes: return nil
                }
            }()
            guard let first else { continue }
            gathered.append(ChatTranscriptSegment(content: .entry(make(id, first)), spacing: gathered.isEmpty ? .none : .speaker,
                                                  previousSpeaker: nil))
        }
        return gathered
    }

    /// The lane a card segment stands for; nil for every other segment.
    public static func lane<Item: ChatTranscriptItem>(ofCard segment: ChatTranscriptSegment<Item>) -> String? {
        guard case .entry(let item) = segment.content, item.kind == kind else { return nil }
        return item.dispatchID
    }

    /// Each shown card's rows, oldest first, with those of the lanes a shown
    /// Fleet holds; nothing when the page holds no card.
    public static func rows<Item: ChatTranscriptItem>(_ items: [Item], shown: [ChatTranscriptSegment<Item>]) -> [String: [Item]] {
        let cards = Set(shown.compactMap { lane(ofCard: $0) }
            + shown.flatMap { ChatTranscriptFleets.members(ofFleet: $0).filter { $0.kind == .lane }.map(\.ref) })
        guard !cards.isEmpty else { return [:] }
        var rows: [String: [Item]] = [:]
        for item in items where card(item) != nil {
            if let lane = item.dispatchID, cards.contains(lane) { rows[lane, default: []].append(item) }
        }
        return rows
    }

    /// A ledger status as a card says it.
    public static func statusLabel(_ status: String) -> String {
        switch status {
        case "queued": return "Starting"
        case "working": return "Working"
        case "done": return "Done"
        case "error": return "Failed"
        case "stopped": return "Stopped"
        case "limit_reached": return "Limit reached"
        case "superseded": return "Set aside"
        case "removed": return "Removed"
        case "interrupted": return "Interrupted"
        default: return status.isEmpty ? "Dispatched" : status.prefix(1).uppercased() + status.dropFirst()
        }
    }

    /// Still running: queued for its member or in its member's hands.
    public static func running(_ status: String) -> Bool { status == "queued" || status == "working" }

    /// The card's status word: the member's own state while its lane runs,
    /// otherwise how the lane ended.
    public static func status(dispatch: String?, member: String?, running: Bool) -> String {
        if running {
            switch member {
            case "waiting": return "Waiting"
            case "queued": return "Starting"
            case "continuing": return "Continuing"
            default: return "Working"
            }
        }
        if let dispatch { return self.running(dispatch) ? "Paused" : statusLabel(dispatch) }
        return ""
    }
}


// MARK: - Fleets

/// A Fleet (docs/chat-fleet.md): one caller's wide fan-out drawn as one card.
/// Within a turn, more than one Panel lane one lead dispatched, or more than
/// one helper one speaker delegated, gather into a card where the first of
/// them stood. Lanes are gathered into their cards first (ChatTranscriptLanes),
/// so a Fleet of lanes takes those cards' places; a Fleet of helpers takes the
/// places of the delegate rows that started them. Fewer stay as they were.
public enum ChatTranscriptFleets {
    /// The kind of the stand-in item a Fleet segment carries.
    public static let kind = "fleet"
    /// More than one lane from one lead makes a Fleet.
    public static let minimumLanes = 2
    /// More than one helper from one speaker makes a Fleet.
    public static let minimumHelpers = 2
    /// The most segments a Fleet reaches below the row it stands in. A lane
    /// or helper that would join further down starts the caller's next wave
    /// (a Fleet of its own, or its own card), so a Fleet never grows far
    /// above the rows the reader is following.
    public static let waveSpan = 30

    /// A Fleet segment's id, which is also its stand-in item's.
    public static func segmentID(_ first: String) -> String { "fleet-" + first }

    /// One of a Fleet's members: a Panel lane, by its dispatch, or a helper,
    /// by its agent id. A stand-in carries its members in `agentIDs`,
    /// each `encoded`.
    public struct Member: Hashable, Identifiable {
        public enum Kind: String { case lane, helper }
        public var kind: Kind
        public var ref: String
        public init(kind: Kind, ref: String) { self.kind = kind; self.ref = ref }
        public var id: String { encoded }
        public var encoded: String { kind.rawValue + ":" + ref }
        public init?(encoded: String) {
            guard let colon = encoded.firstIndex(of: ":"), let kind = Kind(rawValue: String(encoded[..<colon])) else { return nil }
            let ref = String(encoded[encoded.index(after: colon)...])
            guard !ref.isEmpty else { return nil }
            self.init(kind: kind, ref: ref)
        }
    }

    /// A delegate row that started helpers, with their ids; nil for every other row.
    public static func helpers<Item: ChatTranscriptItem>(of item: Item) -> [String]? {
        guard item.kind == "tool", item.tool == "delegate" else { return nil }
        let ids = (item.agentIDs?.isEmpty == false ? item.agentIDs! : item.agentID.map { [$0] } ?? []).filter { !$0.isEmpty }
        return ids.isEmpty ? nil : ids
    }

    /// The members a Fleet stand-in holds; nothing for every other item.
    public static func members<Item: ChatTranscriptItem>(of item: Item) -> [Member] {
        guard item.kind == kind else { return [] }
        return (item.agentIDs ?? []).compactMap(Member.init(encoded:))
    }

    /// The members a Fleet segment holds; nothing for every other segment.
    public static func members<Item: ChatTranscriptItem>(ofFleet segment: ChatTranscriptSegment<Item>) -> [Member] {
        guard case .entry(let item) = segment.content else { return [] }
        return members(of: item)
    }

    /// The lane cards (ChatTranscriptLanes.segmentID) a Fleet segment holds.
    public static func laneCards<Item: ChatTranscriptItem>(ofFleet segment: ChatTranscriptSegment<Item>) -> [String] {
        members(ofFleet: segment).filter { $0.kind == .lane }.map { ChatTranscriptLanes.segmentID($0.ref) }
    }

    /// The Fleets holding a card in `cards`, which a paged window keeps in view as it would the cards.
    public static func holding<Item: ChatTranscriptItem>(_ cards: Set<String>, in segments: [ChatTranscriptSegment<Item>]) -> Set<String> {
        guard !cards.isEmpty else { return [] }
        return Set(segments.compactMap { segment in
            laneCards(ofFleet: segment).contains(where: cards.contains) ? segment.id : nil
        })
    }

    /// The Fleet segment showing a row: its lane's card or the helper it
    /// started; nil when no Fleet holds it.
    public static func fleet<Item: ChatTranscriptItem>(holding item: Item, in segments: [ChatTranscriptSegment<Item>]) -> String? {
        let wanted: Set<String>
        if let lane = item.dispatchID, !lane.isEmpty, item.kind != ChatTranscriptLanes.kind {
            wanted = [Member(kind: .lane, ref: lane).encoded]
        } else if let ids = helpers(of: item) {
            wanted = Set(ids.map { Member(kind: .helper, ref: $0).encoded })
        } else {
            return nil
        }
        // A helper continued in a later wave sits in more than one Fleet: the
        // row belongs to the latest wave that began no later than it did.
        let holding = segments.filter { segment in members(ofFleet: segment).contains { wanted.contains($0.encoded) } }
        guard let time = item.time else { return holding.last?.id }
        return (holding.last { segment in
            guard case .entry(let stand) = segment.content, let start = stand.time else { return false }
            return start <= time
        } ?? holding.first)?.id
    }

    /// A Fleet's place among its caller's waves in its turn: 1 for the first,
    /// with the Fleet of the wave before (nil for the first). Waves of one
    /// caller are Fleets of the same kind (lanes or helpers) from the same
    /// caller between two of the user's messages; nil for every other segment.
    public static func wave<Item: ChatTranscriptItem>(of fleetID: String, in segments: [ChatTranscriptSegment<Item>])
        -> (number: Int, previous: String?)? {
        guard let index = segments.firstIndex(where: { $0.id == fleetID }),
              case .entry(let stand) = segments[index].content, stand.kind == kind,
              let noun = members(of: stand).first?.kind else { return nil }
        var number = 1
        var previous: String?
        for segment in segments[..<index].reversed() {
            guard case .entry(let item) = segment.content else { continue }
            if item.kind == "user" { break }
            guard item.kind == kind, item.memberID == stand.memberID, members(of: item).first?.kind == noun else { continue }
            number += 1
            if previous == nil { previous = segment.id }
        }
        return (number, previous)
    }

    /// The top row's summary: running while any member runs, otherwise how
    /// it ended ("Fleet running · 3 of 5", "Fleet finished · 4 done · 1 failed").
    public static func summary(total: Int, running: Int, failed: Int, done: Int) -> String {
        if running > 0 { return "Fleet running · \(running) of \(total)" }
        let other = total - failed - done
        let parts = [(done, "done"), (failed, "failed"), (other, "stopped")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return (["Fleet finished"] + parts).joined(separator: " · ")
    }

    /// One caller's lanes or helpers within a turn and wave, while gathering.
    private struct FleetGroup {
        var anchor: Int
        var indices: [Int] = []
        var members: [Member] = []
        var helpers: Bool
    }

    /// The outline with each Fleet's segments replaced by one Fleet segment.
    /// `lead` names the lead that dispatched a lane (nil when unknown, which
    /// leaves the lane's card as it is). `make` builds the stand-in from its
    /// id, the first gathered row and the members: kind `kind`, id the given
    /// id, the first row's route, member and name, and the members' `encoded`
    /// forms as its agentIDs. `helpers` false gathers lanes only, for a
    /// client that cannot show a helper's own rows (the companion).
    public static func gather<Item: ChatTranscriptItem>(_ segments: [ChatTranscriptSegment<Item>],
                                                        lead: (_ dispatchID: String) -> String?,
                                                        helpers gathersHelpers: Bool = true,
                                                        make: (_ id: String, _ first: Item, _ members: [Member]) -> Item)
        -> [ChatTranscriptSegment<Item>] {
        var groups: [String: FleetGroup] = [:]
        var order: [String] = []
        var turn = 0
        var owner: [Int: String] = [:]
        // Each caller's current wave in the turn, by turn, kind and caller.
        var waves: [String: Int] = [:]
        for (index, segment) in segments.enumerated() {
            guard case .entry(let item) = segment.content else { continue }
            if item.kind == "user" { turn += 1; continue }
            let caller: String
            let found: [Member]
            if item.kind == ChatTranscriptLanes.kind, let lane = item.dispatchID, let from = lead(lane), !from.isEmpty {
                caller = "\(turn)\u{1F}lane\u{1F}" + from
                found = [Member(kind: .lane, ref: lane)]
            } else if gathersHelpers, let ids = helpers(of: item) {
                caller = "\(turn)\u{1F}helper\u{1F}" + (item.memberID ?? "")
                found = ids.map { Member(kind: .helper, ref: $0) }
            } else {
                continue
            }
            var wave = waves[caller] ?? 0
            if let current = groups[caller + "\u{1F}\(wave)"], index - current.anchor > waveSpan { wave += 1 }
            waves[caller] = wave
            let key = caller + "\u{1F}\(wave)"
            if groups[key] == nil { groups[key] = FleetGroup(anchor: index, helpers: found.first?.kind == .helper); order.append(key) }
            groups[key]!.indices.append(index)
            for member in found where !groups[key]!.members.contains(member) { groups[key]!.members.append(member) }
            owner[index] = key
        }
        let fleets = Set(order.filter { key in
            guard let group = groups[key] else { return false }
            return group.members.count >= (group.helpers ? minimumHelpers : minimumLanes)
        })
        guard !fleets.isEmpty else { return segments }
        var gathered: [ChatTranscriptSegment<Item>] = []
        for (index, segment) in segments.enumerated() {
            guard let key = owner[index], fleets.contains(key), let group = groups[key] else { gathered.append(segment); continue }
            guard group.indices.first == index, case .entry(let first) = segment.content else { continue }
            let stand = make(segmentID(first.id), first, group.members)
            gathered.append(ChatTranscriptSegment(content: .entry(stand), spacing: gathered.isEmpty ? .none : segment.spacing,
                                                  previousSpeaker: segment.previousSpeaker))
        }
        // A speaker header whose rows all joined a Fleet elsewhere heads nothing now.
        return gathered.enumerated().compactMap { index, segment in
            guard segment.isSpeaker else { return segment }
            let next = index + 1 < gathered.count ? gathered[index + 1] : nil
            guard let next, !next.isSpeaker, next.spacing != .speaker, next.spacing != .none else { return nil }
            return segment
        }
    }
}
