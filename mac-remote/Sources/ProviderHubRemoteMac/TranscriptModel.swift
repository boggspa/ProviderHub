import AppKit
import ProviderHubRemoteCore

/// Adapts the bounded wire entries to the outline shared with macOS and iOS.
struct TranscriptItem: ChatTranscriptItem {
    let entry: RemoteEntry
    var id: String { entry.id }
    var time: Double? { entry.time }
    var kind: String { entry.role }
    var text: String { entry.text }
    var hasAttachments: Bool { !entry.attachments.isEmpty }
    var route: String { entry.route }
    var tool: String? { entry.tool.isEmpty ? nil : entry.tool }
    var summary: String? { entry.summary.isEmpty ? nil : entry.summary }
    var detail: String? { entry.detail.isEmpty ? nil : entry.detail }
    var isError: Bool { entry.isError }
    var presentationRole: String? { entry.presentationRole }
    var contributionID: String? { entry.contributionID.isEmpty ? nil : entry.contributionID }
    var memberID: String? { entry.memberID.isEmpty ? (entry.memberName.isEmpty ? nil : entry.memberName) : entry.memberID }
    var memberName: String? { entry.memberName.isEmpty ? nil : entry.memberName }
    var agentID: String? { entry.agentID.isEmpty ? nil : entry.agentID }
    var agentIDs: [String]? { entry.fleetMembers.isEmpty ? nil : entry.fleetMembers }
    var dispatchID: String? { entry.dispatchID.isEmpty ? nil : entry.dispatchID }
    var changedFiles: [String] { entry.changedFiles }
}

/// What the transcript draws from: the selected chat as the store holds it.
struct TranscriptSnapshot {
    var chat: RemoteChat
    var entries: [RemoteEntry] = []
    var models: [RemoteValue] = []
    var members: [RemoteValue] = []
    var fallbackRoute = ""
    var hasOlder = false
    var loadingOlder = false
    var turnSummaries: [RemoteValue] = []
    var runIsOpen = false
    var activities: [Activity] = []
    var workspace = ""
    var teamEnabled = false
    var dispatches: [RemoteValue] = []
    var canStopLane = false
    /// The Mac has not sent this chat's entries yet.
    var opening = false
    /// The link to the Mac is up, so an earlier page can be asked for.
    var supportsPreviews = false
    var connected = true
}

extension RemoteModel {
    /// The selected chat as the transcript draws it; nil when none is selected.
    var transcript: TranscriptSnapshot? {
        guard let chat = selectedChat else { return nil }
        var snapshot = TranscriptSnapshot(chat: chat)
        guard selectionBound else { snapshot.opening = true; return snapshot }
        snapshot.entries = store.visibleEntries
        snapshot.models = models
        snapshot.members = members
        snapshot.fallbackRoute = Branding.route(ofChoice: configuration["choice"].text)
        snapshot.hasOlder = store.hasOlder && extendedControlsAvailable
        snapshot.loadingOlder = historyLoading
        snapshot.turnSummaries = store.turnSummaries
        snapshot.runIsOpen = runIsOpen
        snapshot.activities = liveActivities
        snapshot.workspace = configuration["workspace"].text
        snapshot.teamEnabled = team["enabled"].flag
        snapshot.dispatches = team["dispatches"].rows
        snapshot.canStopLane = teamEditable && snapshot.teamEnabled
        snapshot.supportsPreviews = extendedControlsAvailable
        snapshot.connected = isConnected
        return snapshot
    }
}

/// What the reader has opened. It belongs to the view, not to the chat's data.
struct TranscriptExpansion: Equatable {
    var fleetSelections: [String: String] = [:]
    var expandedLanes: Set<String> = []
    var folds: [String: Bool] = [:]
    var tools: Set<String> = []
    var sources: Set<String> = []
    var changes: Set<String> = []
    /// "segment|path" for a file whose diff is showing in a turn's change table.
    var changeFiles: Set<String> = []
    var allChanges: Set<String> = []
    /// The code block whose Copy link was just used.
    var copied: String?
}

struct TranscriptStyle: Equatable {
    var zoom: CGFloat = 1
    /// The text column's width in points.
    var width: CGFloat = Theme.column
}

/// Everything one stretch of the transcript is drawn from. Rendering reads
/// nothing else, so two equal keys draw the same text and an unchanged key
/// means the stretch can be left exactly as it is.
struct SegmentKey: Equatable {
    enum Kind: Equatable { case speaker, entry, panel, fold, changes, older, thinking, invitation, opening }
    var id: String
    var kind: Kind
    var gap: CGFloat = 0
    var entries: [RemoteEntry] = []
    var brand = Presentation(.null)
    var team = false
    /// Entries in this stretch that are being worked on right now.
    var live: [String] = []
    var open = false
    var openTools: [String] = []
    var openSources: [String] = []
    /// A speaker's "live"; the quiet top row's "offline" or "failed"; a
    /// reply's copied block; a change table's open files.
    var flags: [String] = []
    var note = ""
    var detail = ""
    /// The accent of each mention chip, in the entry's order.
    var accents: [String] = []
    /// Set only where the column's width changes what is drawn.
    var width: CGFloat = 0
    var thumbnails: [String: Data] = [:]
    var summary: RemoteValue = .null

    var lanes: [PanelLane] = []
    var selectedLane: PanelLane?
    var laneRows: [SegmentKey] = []
    var laneHeight: CGFloat = 0

    var visibleImages: [RemoteAttachment] {
        if kind == .panel { return laneRows.flatMap(\.visibleImages) }
        guard kind == .entry || kind == .fold else { return [] }
        return entries.filter { kind == .entry || open || $0.isError }
            .filter { $0.role != "tool" || (kind == .entry ? open : openTools.contains($0.id)) }
            .flatMap(\.attachments).filter { $0.kind == "image" }
    }
}

/// The outline of everything the store holds for the chat, and which of its
/// entries are being worked on now. Built once per update and shared by the
/// rows and the window over them.
struct TranscriptOutline {
    var segments: [ChatTranscriptSegment<TranscriptItem>] = []
    var laneItems: [TranscriptItem] = []
    var live: Set<String> = []
}

/// The reader's run of the outline (ChatTranscriptWindow, as on the Mac and
/// the iPhone) and whether the page before it failed to come from the Mac.
struct TranscriptPage: Equatable {
    var window = ChatTranscriptWindow()
    var failed = false
}

/// The stretches to draw, and what lies beyond the window at either end.
/// `borrowed` names rows drawn above where they belong (a section's header
/// kept with its first row, live rows above the latest page): none of them is
/// a row to hold the reader's place by.
struct TranscriptLayout {
    var keys: [SegmentKey] = []
    var hasEarlier = false
    var hasLater = false
    var borrowed: Set<String> = []
}

enum TranscriptBuilder {
    private static var timeLabels: [Double: (label: String, help: String)] = [:], timeLabelsMade = 0

    /// "14:05" today, the date as well before that, and the full date for the
    /// tooltip. A date formatter is slow to make and the outline is rebuilt on
    /// every refresh, so labels are kept until the half hour turns (when a
    /// day may have, too).
    private static func timeLabel(_ time: Double?) -> (label: String, help: String) {
        guard let time else { return ("", "") }
        let made = Int(Date().timeIntervalSince1970 / 1800)
        if made != timeLabelsMade { timeLabels.removeAll(); timeLabelsMade = made }
        if let known = timeLabels[time] { return known }
        let label = (ChatSectionTime.label(time) ?? "", ChatSectionTime.help(time) ?? "")
        timeLabels[time] = label
        return label
    }

    static func outline(_ snapshot: TranscriptSnapshot) -> TranscriptOutline {
        guard !snapshot.opening else { return TranscriptOutline() }
        let live = Activity.liveEntryIDs(entries: snapshot.entries, runIsOpen: snapshot.runIsOpen, activities: snapshot.activities)
        let items = snapshot.entries.map(TranscriptItem.init)
        let segments = ChatTranscriptSegment.outline(items, open: snapshot.runIsOpen, isLive: { live.contains($0.id) })
        guard items.contains(where: { $0.dispatchID != nil }) else { return TranscriptOutline(segments: segments, live: live) }
        let lanes = ChatTranscriptLanes.gather(segments) { lane, first in
            TranscriptItem(entry: .laneCard(lane, first: first.entry))
        }
        let ledger = Dictionary(snapshot.dispatches.map { ($0["id"].text, $0) }, uniquingKeysWith: { first, _ in first })
        // The companion protocol links Panel lanes to their lead, but does not
        // link a parallel delegate call to all its helpers. Keep delegates inline.
        let cards = ChatTranscriptFleets.gather(lanes, lead: { ledger[$0]?["from"].text }, helpers: false) { id, first, members in
            TranscriptItem(entry: .fleet(id, first: first.entry, members: members.map(\.encoded), lead: ledger[first.entry.dispatchID]?["from"].text))
        }
        let running = ChatTranscriptLanes.liveCards(items, live: live)
        return TranscriptOutline(segments: cards, laneItems: items,
                                 live: live.union(running).union(ChatTranscriptFleets.holding(running, in: cards)))
    }

    /// The latest page, as a reader following the chat sees it.
    static func keys(_ snapshot: TranscriptSnapshot, expansion: TranscriptExpansion, style: TranscriptStyle) -> [SegmentKey] {
        layout(snapshot, outline: outline(snapshot), expansion: expansion, style: style, page: TranscriptPage()).keys
    }

    /// Speakers whose section holds a row being worked on, as the Mac and the
    /// iPhone mark them.
    private static func liveSpeakers(_ segments: [ChatTranscriptSegment<TranscriptItem>], live: Set<String>) -> Set<String> {
        guard !live.isEmpty else { return [] }
        var result = Set<String>()
        var speaker: String?
        for segment in segments {
            switch segment.content {
            case .speaker: speaker = segment.id
            case .entry(let item): if live.contains(item.id), let speaker { result.insert(speaker) }
            case .fold(let items): if items.contains(where: { live.contains($0.id) }), let speaker { result.insert(speaker) }
            case .changes: speaker = nil
            }
        }
        return result
    }

    static func layout(_ snapshot: TranscriptSnapshot, outline: TranscriptOutline, expansion: TranscriptExpansion, style: TranscriptStyle,
                       page: TranscriptPage, insideLane: Bool = false) -> TranscriptLayout {
        let zoom = style.zoom
        if snapshot.opening { return TranscriptLayout(keys: [SegmentKey(id: "~opening", kind: .opening, gap: 60 * zoom)]) }
        let live = outline.live
        // The latest page of a chat no longer than a page is all of it.
        let shown = insideLane || page.window == ChatTranscriptWindow() && outline.segments.count <= ChatTranscriptWindow.page
            ? (segments: outline.segments, hasEarlier: false, hasLater: false, borrowed: Set<String>())
            : page.window.visible(outline.segments, liveEntryIDs: live)
        let speaking = liveSpeakers(shown.segments, live: live)
        var keys: [SegmentKey] = []
        if snapshot.entries.isEmpty, !snapshot.hasOlder, !snapshot.runIsOpen {
            keys.append(SegmentKey(id: "~invitation", kind: .invitation, gap: 60 * zoom,
                                   note: snapshot.chat.invitation(workspace: snapshot.workspace, team: snapshot.teamEnabled),
                                   detail: "Tools run on your Mac inside that folder and ask before changing files, unless the chat allows them."))
        }
        // Every row the remote holds is laid out and the Mac has more: the
        // page before is on its way, or the row says why it is not. One
        // height whatever it says, so nothing below it moves.
        if snapshot.hasOlder, !shown.hasEarlier {
            let state = !snapshot.connected ? ["offline"] : page.failed && !snapshot.loadingOlder ? ["failed"] : []
            keys.append(SegmentKey(id: "~older", kind: .older, flags: state, accents: [snapshot.chat.accent ?? ""]))
        }
        var brands: [String: Presentation] = [:]
        func brand(_ item: TranscriptItem) -> Presentation {
            let cacheKey = (item.memberID ?? "") + "\u{1F}" + (item.memberName ?? "") + "\u{1F}" + item.route
            if let known = brands[cacheKey] { return known }
            let member = snapshot.members.first { $0["id"].text == item.memberID || $0["name"].text == item.memberName }
            let memberRoute = member?["route"].text ?? ""
            let chosenRoute = Branding.route(ofChoice: member?["choice"].text ?? "")
            let fallback = !memberRoute.isEmpty ? memberRoute : !chosenRoute.isEmpty ? chosenRoute : snapshot.chat.route ?? snapshot.fallbackRoute
            let made = Branding.presentation(route: item.route.isEmpty ? fallback : item.route,
                                             label: member?["label"].text ?? snapshot.chat.displayModel, models: snapshot.models)
            brands[cacheKey] = made
            return made
        }
        let byLane = ChatTranscriptLanes.rows(outline.laneItems, shown: shown.segments)
        for segment in shown.segments {
            let gap: CGFloat
            switch segment.spacing {
            case .none: gap = keys.isEmpty ? 0 : 16 * zoom
            case .speaker: gap = 26 * zoom
            case .header, .item: gap = 6 * zoom
            }
            var key: SegmentKey
            switch segment.content {
            case .speaker(let item):
                let time = timeLabel(item.time)
                // A header draws who and when, never the words: a reply
                // streaming under it leaves its key, and so its line, alone.
                var who = item.entry
                who.text = ""; who.summary = ""; who.detail = ""
                key = SegmentKey(id: segment.id, kind: .speaker, gap: gap, entries: [who], brand: brand(item),
                                 note: time.label, detail: time.help)
                if speaking.contains(segment.id) { key.flags = ["live"] }
            case .entry(let item) where item.kind == ChatTranscriptLanes.kind || item.kind == ChatTranscriptFleets.kind:
                let fleet = item.kind == ChatTranscriptFleets.kind
                let ids = fleet ? ChatTranscriptFleets.members(of: item).map(\.ref) : [item.entry.dispatchID]
                key = SegmentKey(id: segment.id, kind: .panel, gap: gap)
                key.lanes = ids.compactMap { id in
                    guard let rows = byLane[id], let first = rows.first else { return nil }
                    return PanelLane(id: id, rows: rows, brand: brand(first), snapshot: snapshot, live: live)
                }
                if fleet {
                    var caller = item.entry
                    caller.route = ""
                    key.brand = brand(TranscriptItem(entry: caller))
                    key.note = snapshot.members.first { $0["id"].text == caller.memberID }?["name"].text ?? key.lanes.first?.lead ?? ""
                    key.selectedLane = key.lanes.first { $0.id == expansion.fleetSelections[segment.id] }
                } else { key.selectedLane = key.lanes.first }
                if let lane = key.selectedLane, let rows = byLane[lane.id] {
                    key.brand = lane.brand
                    key.open = expansion.expandedLanes.contains(lane.id)
                    // Reuse the normal row renderer, without a second set of
                    // speakers, change tables, paging or dispatch gathering.
                    let sections = ChatTranscriptSegment.outline(rows, open: true, isLive: { live.contains($0.id) })
                    let inner = TranscriptOutline(segments: sections.filter {
                        switch $0.content { case .entry, .fold: return true; default: return false }
                    }, live: live)
                    var body = snapshot
                    body.hasOlder = false
                    body.runIsOpen = false
                    key.laneRows = layout(body, outline: inner, expansion: expansion, style: style, page: TranscriptPage(), insideLane: true).keys
                }
            case .entry(let item):
                key = SegmentKey(id: segment.id, kind: .entry, gap: gap, entries: [item.entry], brand: brand(item), team: snapshot.teamEnabled)
                if live.contains(item.id) { key.live = [item.id] }
                switch item.kind {
                case "user":
                    key.width = style.width
                    key.accents = item.entry.mentions.map { Branding.presentation(route: $0.route, models: snapshot.models).accentHex }
                case "assistant":
                    key.open = expansion.sources.contains(item.id)
                    if let copied = expansion.copied, copied.hasPrefix(item.id + "#") { key.flags = [copied] }
                case "tool": key.open = expansion.tools.contains(item.id)
                case "notice":
                    key.note = segment.previousSpeaker?.memberName ?? ""
                    key.open = expansion.tools.contains(item.id)
                default: break
                }
            case .fold(let items):
                key = SegmentKey(id: segment.id, kind: .fold, gap: gap, entries: items.map(\.entry),
                                 brand: items.first.map(brand) ?? Presentation(.null))
                key.live = items.map(\.id).filter(live.contains)
                key.openTools = items.map(\.id).filter(expansion.tools.contains)
                // An earlier update can join the work when the answer arrives,
                // moving the old first row (and its fold ID) into the middle.
                key.open = expansion.folds[segment.id] ?? (!key.openTools.isEmpty || items.dropFirst().contains {
                    expansion.folds["fold-" + $0.id] == true
                })
                key.openSources = items.map(\.id).filter(expansion.sources.contains)
                if let copied = expansion.copied, items.contains(where: { copied.hasPrefix($0.id + "#") }) { key.flags = [copied] }
            case .changes(let items):
                key = SegmentKey(id: segment.id, kind: .changes, gap: gap, entries: items.map(\.entry))
                key.open = expansion.changes.contains(segment.id)
                let ids = Set(items.map(\.id))
                key.summary = snapshot.turnSummaries.last { summary in
                    !summary["files"].rows.isEmpty && summary["entryIDs"].rows.contains { ids.contains($0.text) }
                } ?? .null
                key.flags = expansion.changeFiles.filter { $0.hasPrefix(segment.id + "|") }.sorted()
                if expansion.allChanges.contains(segment.id) { key.flags.append("all") }
            }
            keys.append(key)
        }
        if snapshot.runIsOpen, snapshot.activities.isEmpty, live.isEmpty, !shown.hasLater {
            keys.append(SegmentKey(id: "~thinking", kind: .thinking, gap: 18 * zoom))
        }
        return TranscriptLayout(keys: keys, hasEarlier: shown.hasEarlier, hasLater: shown.hasLater, borrowed: shown.borrowed)
    }
}

// MARK: Attributes the layout manager draws

extension NSAttributedString.Key {
    /// The original entry inside an expanded fold, for jumping and copying.
    static let foldedEntryID = NSAttributedString.Key("ProviderHubRemote.foldedEntryID")
    /// A BlockStyle: the rounded fill behind a bubble, a well or a card.
    static let block = NSAttributedString.Key("ProviderHubRemote.block")
    /// The fill colour of an inline chip: code, or a member's tag.
    static let chip = NSAttributedString.Key("ProviderHubRemote.chip")
    /// The x positions of the bars beside a quote.
    static let quoteBars = NSAttributedString.Key("ProviderHubRemote.quoteBars")
    /// The x position of the rule beside an opened fold.
    static let rail = NSAttributedString.Key("ProviderHubRemote.rail")
    /// 1 for an open disclosure, 0 for a closed one; the chevron sits at the line's right edge.
    static let disclosure = NSAttributedString.Key("ProviderHubRemote.disclosure")
    /// A horizontal rule from this x position across the column.
    static let rule = NSAttributedString.Key("ProviderHubRemote.rule")
    /// A TableMark over a whole table, for its frame.
    static let tableMark = NSAttributedString.Key("ProviderHubRemote.table")
    /// Text a link copies to the clipboard.
    static let payload = NSAttributedString.Key("ProviderHubRemote.payload")
    /// A speaker header's time, drawn at the row's trailing edge while the
    /// pointer is on the row, as the Mac shows it.
    static let hoverStamp = NSAttributedString.Key("ProviderHubRemote.hoverStamp")
    /// The room after a speaker's name where a small spinner turns while the
    /// speaker works; the value is the speaker's accent.
    static let spinner = NSAttributedString.Key("ProviderHubRemote.spinner")
    /// A notice between hairlines: rules from the column's edges to its words.
    static let divider = NSAttributedString.Key("ProviderHubRemote.divider")
    /// A hairline from the end of a row's words to the column's trailing edge.
    static let trailRule = NSAttributedString.Key("ProviderHubRemote.trailRule")
}

/// The rounded fill behind a run of paragraphs. Compared by value, so a block
/// rendered again is the same attribute and its run is not replaced.
final class BlockStyle: NSObject {
    enum Fill: Int { case bubble, well, card }
    let id: String
    let fill: Fill
    let radius: CGFloat
    let padX: CGFloat, padTop: CGFloat, padBottom: CGFloat
    /// The first line's ascent and the last line's descent, from which the
    /// fill is measured; paragraph spacing differs between systems.
    let ascent: CGFloat, descent: CGFloat
    /// A one-line bubble takes the width of its words.
    let hug: Bool
    /// Drawn in the fill's top left corner: a code block's language.
    let label: String
    let labelSize: CGFloat

    init(id: String, fill: Fill, radius: CGFloat, padX: CGFloat, padTop: CGFloat, padBottom: CGFloat,
         ascent: CGFloat, descent: CGFloat, hug: Bool = false, label: String = "", labelSize: CGFloat = 0) {
        self.id = id; self.fill = fill; self.radius = radius; self.padX = padX; self.padTop = padTop; self.padBottom = padBottom
        self.ascent = ascent; self.descent = descent; self.hug = hug; self.label = label; self.labelSize = labelSize
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? BlockStyle else { return false }
        return id == other.id && fill == other.fill && radius == other.radius && padX == other.padX && padTop == other.padTop
            && padBottom == other.padBottom && ascent == other.ascent && descent == other.descent && hug == other.hug
            && label == other.label && labelSize == other.labelSize
    }
    override var hash: Int { id.hashValue }
}

final class TableMark: NSObject {
    let id: String
    let radius: CGFloat
    init(id: String, radius: CGFloat) { self.id = id; self.radius = radius }
    override func isEqual(_ object: Any?) -> Bool { (object as? TableMark).map { $0.id == id && $0.radius == radius } ?? false }
    override var hash: Int { id.hashValue }
}

/// The fonts for one zoom level and reading font, made once.
final class TranscriptFonts {
    let zoom: CGFloat
    /// The rows' size in points: 13 at 100%, what tool rows, captions and
    /// labels are measured from.
    let size: CGFloat
    /// The reading size: Settings' Text size (13 by default) at this zoom.
    /// Prose, its code and the draft are set in it, in the reading font.
    let reading: CGFloat
    /// What the reading fonts were made from (Typography.signature).
    let typography: String
    let body: NSFont, bold: NSFont, semibold: NSFont, italic: NSFont, boldItalic: NSFont
    let inlineCode: NSFont, code: NSFont, codeLabel: NSFont
    let small: NSFont, smallMedium: NSFont, smallMono: NSFont, tiny: NSFont
    let speaker: NSFont, verb: NSFont
    /// The Mac's row sizes at 13 point text: a tool's subject at 12 (11.5 in
    /// mono), its context and counts at 11.
    let subject: NSFont, subjectMono: NSFont, caption: NSFont, countMono: NSFont
    let headings: [NSFont]
    private var variants: [String: NSFont] = [:]
    private var spaces: [String: CGFloat] = [:]

    init(zoom: CGFloat) {
        self.zoom = zoom
        size = (13 * zoom * 2).rounded() / 2
        reading = (Typography.size * zoom * 2).rounded() / 2
        typography = Typography.signature
        body = Typography.font(reading)
        bold = Typography.font(reading, .bold)
        semibold = Typography.font(reading, .semibold)
        italic = Theme.italic(body)
        boldItalic = Theme.italic(bold)
        inlineCode = Theme.mono(reading * 0.94)
        code = Theme.mono(reading * 0.92)
        codeLabel = Theme.font(size * 0.81)
        small = Theme.font(size * 0.885)
        smallMedium = Theme.font(size * 0.885, .medium)
        smallMono = Theme.mono(size * 0.85)
        tiny = Theme.font(size * 0.81)
        speaker = Theme.font(size * 12 / 13, .semibold)
        verb = Theme.font(size * 12 / 13, .medium)
        subject = Theme.font(size * 12 / 13)
        subjectMono = Theme.mono(size * 11.5 / 13)
        caption = Theme.font(size * 11 / 13)
        countMono = Theme.mono(size * 11 / 13, .medium)
        headings = [Typography.font(reading * 1.25, .semibold), Typography.font(reading * 1.12, .semibold), semibold]
    }

    /// One space as wide as `points` at 100% zoom, as the Mac's stacks space
    /// their pieces. It stays a space, so copied text keeps its words apart.
    func space(_ points: CGFloat, _ font: NSFont) -> NSAttributedString {
        let key = font.fontName + "|" + String(Double(font.pointSize))
        let natural: CGFloat
        if let known = spaces[key] { natural = known } else {
            natural = (" " as NSString).size(withAttributes: [.font: font]).width
            spaces[key] = natural
        }
        return NSAttributedString(string: " ", attributes: [.font: font, .kern: z(points) - natural])
    }

    /// A measure at 100% zoom, scaled and kept on the half-point grid.
    func z(_ value: CGFloat) -> CGFloat { (value * zoom * 2).rounded() / 2 }

    func variant(_ base: NSFont, bold: Bool, italic: Bool) -> NSFont {
        guard bold || italic else { return base }
        if base === body { return bold ? (italic ? boldItalic : self.bold) : self.italic }
        let key = "\(base.fontName)|\(base.pointSize)|\(bold)|\(italic)"
        if let known = variants[key] { return known }
        var font = base
        if bold {
            let heavy = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            font = heavy.fontDescriptor.symbolicTraits.contains(.bold) ? heavy : Theme.font(base.pointSize, .bold)
        }
        if italic { font = Theme.italic(font) }
        variants[key] = font
        return font
    }

    private static var last: TranscriptFonts?
    static func at(_ zoom: CGFloat) -> TranscriptFonts {
        if let last, last.zoom == zoom, last.typography == Typography.signature { return last }
        let made = TranscriptFonts(zoom: zoom)
        last = made
        return made
    }
    /// The reading font or size changed: the next set is made afresh.
    static func reset() { last = nil }
}
