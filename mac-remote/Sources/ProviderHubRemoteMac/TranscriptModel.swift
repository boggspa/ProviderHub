import AppKit
import ProviderHubRemoteCore

/// Adapts the bounded wire entries to the outline shared with macOS and iOS.
struct TranscriptItem: ChatTranscriptItem {
    let entry: RemoteEntry
    var id: String { entry.id }
    var time: Double? { entry.time }
    var kind: String { entry.role }
    var text: String { entry.text }
    var route: String { entry.route }
    var tool: String? { entry.tool.isEmpty ? nil : entry.tool }
    var summary: String? { entry.summary.isEmpty ? nil : entry.summary }
    var detail: String? { entry.detail.isEmpty ? nil : entry.detail }
    var isError: Bool { entry.isError }
    var memberID: String? { entry.memberID.isEmpty ? (entry.memberName.isEmpty ? nil : entry.memberName) : entry.memberID }
    var memberName: String? { entry.memberName.isEmpty ? nil : entry.memberName }
    var agentID: String? { entry.agentID.isEmpty ? nil : entry.agentID }
    var agentIDs: [String]? { nil }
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
    /// The Mac has not sent this chat's entries yet.
    var opening = false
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
        return snapshot
    }
}

/// What the reader has opened. It belongs to the view, not to the chat's data.
struct TranscriptExpansion: Equatable {
    var folds: [String: Bool] = [:]
    var tools: Set<String> = []
    var sources: Set<String> = []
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
    enum Kind: Equatable { case speaker, entry, fold, changes, older, thinking, invitation, opening }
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
    var flags: [String] = []
    var note = ""
    var detail = ""
    /// The accent of each mention chip, in the entry's order.
    var accents: [String] = []
    /// Set only where the column's width changes what is drawn.
    var width: CGFloat = 0
    var summary: RemoteValue = .null
}

enum TranscriptBuilder {
    private static var timeLabels: [Double: String] = [:], timeLabelsMade = 0

    /// "14:05" today, the date as well before that. A date formatter is slow
    /// to make and the outline is rebuilt on every refresh, so labels are
    /// kept until the half hour turns (when a day may have, too).
    private static func timeLabel(_ time: Double?) -> String {
        guard let time else { return "" }
        let made = Int(Date().timeIntervalSince1970 / 1800)
        if made != timeLabelsMade { timeLabels.removeAll(); timeLabelsMade = made }
        if let known = timeLabels[time] { return known }
        let label = ChatSectionTime.label(time) ?? ""
        timeLabels[time] = label
        return label
    }

    static func keys(_ snapshot: TranscriptSnapshot, expansion: TranscriptExpansion, style: TranscriptStyle) -> [SegmentKey] {
        let zoom = style.zoom
        if snapshot.opening { return [SegmentKey(id: "~opening", kind: .opening, gap: 60 * zoom)] }
        let live = Activity.liveEntryIDs(entries: snapshot.entries, runIsOpen: snapshot.runIsOpen, activities: snapshot.activities)
        let segments = ChatTranscriptSegment.outline(snapshot.entries.map(TranscriptItem.init), open: snapshot.runIsOpen,
                                                     isLive: { live.contains($0.id) })
        var keys: [SegmentKey] = []
        if snapshot.entries.isEmpty, !snapshot.hasOlder, !snapshot.runIsOpen {
            let folder = (snapshot.workspace as NSString).lastPathComponent
            let who = snapshot.teamEnabled ? "the Team" : snapshot.chat.displayModel
            keys.append(SegmentKey(id: "~invitation", kind: .invitation, gap: 60 * zoom,
                                   note: folder.isEmpty ? "Message \(who)." : "Message \(who) about \(folder).",
                                   detail: "Tools run on your Mac inside that folder and ask before changing files, unless the chat allows them."))
        }
        if snapshot.hasOlder {
            keys.append(SegmentKey(id: "~older", kind: .older, flags: snapshot.loadingOlder ? ["loading"] : []))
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
        for segment in segments {
            let gap: CGFloat
            switch segment.spacing {
            case .none: gap = keys.isEmpty ? 0 : 16 * zoom
            case .speaker: gap = 26 * zoom
            case .header, .item: gap = 6 * zoom
            }
            var key: SegmentKey
            switch segment.content {
            case .speaker(let item):
                key = SegmentKey(id: segment.id, kind: .speaker, gap: gap, entries: [item.entry], brand: brand(item),
                                 note: timeLabel(item.time))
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
                case "notice": key.note = segment.previousSpeaker?.memberName ?? ""
                default: break
                }
            case .fold(let items):
                key = SegmentKey(id: segment.id, kind: .fold, gap: gap, entries: items.map(\.entry),
                                 brand: items.first.map(brand) ?? Presentation(.null))
                key.live = items.map(\.id).filter(live.contains)
                key.openTools = items.map(\.id).filter(expansion.tools.contains)
                key.open = expansion.folds[segment.id] ?? !key.openTools.isEmpty
            case .changes(let items):
                key = SegmentKey(id: segment.id, kind: .changes, gap: gap, entries: items.map(\.entry))
                let ids = Set(items.map(\.id))
                key.summary = snapshot.turnSummaries.last { summary in
                    !summary["files"].rows.isEmpty && summary["entryIDs"].rows.contains { ids.contains($0.text) }
                } ?? .null
                key.flags = expansion.changeFiles.filter { $0.hasPrefix(segment.id + "|") }.sorted()
                if expansion.allChanges.contains(segment.id) { key.flags.append("all") }
            }
            keys.append(key)
        }
        if snapshot.runIsOpen, snapshot.activities.isEmpty, live.isEmpty {
            keys.append(SegmentKey(id: "~thinking", kind: .thinking, gap: 18 * zoom))
        }
        return keys
    }
}

// MARK: Attributes the layout manager draws

extension NSAttributedString.Key {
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

/// The fonts for one zoom level, made once.
final class TranscriptFonts {
    let zoom: CGFloat
    /// The body size in points.
    let size: CGFloat
    let body: NSFont, bold: NSFont, italic: NSFont, boldItalic: NSFont
    let inlineCode: NSFont, code: NSFont, codeLabel: NSFont
    let small: NSFont, smallMedium: NSFont, smallMono: NSFont, tiny: NSFont
    let speaker: NSFont, verb: NSFont
    let headings: [NSFont]
    private var variants: [String: NSFont] = [:]

    init(zoom: CGFloat) {
        self.zoom = zoom
        size = (13 * zoom * 2).rounded() / 2
        body = Theme.font(size)
        bold = Theme.font(size, .bold)
        italic = Theme.italic(body)
        boldItalic = Theme.italic(bold)
        inlineCode = Theme.mono(size * 0.94)
        code = Theme.mono(size * 0.92)
        codeLabel = Theme.font(size * 0.81)
        small = Theme.font(size * 0.885)
        smallMedium = Theme.font(size * 0.885, .medium)
        smallMono = Theme.mono(size * 0.85)
        tiny = Theme.font(size * 0.81)
        speaker = Theme.font(size * 0.96, .semibold)
        verb = Theme.font(size * 0.925, .medium)
        headings = [Theme.font(size * 1.25, .semibold), Theme.font(size * 1.12, .semibold), Theme.font(size, .semibold)]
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
        if let last, last.zoom == zoom { return last }
        let made = TranscriptFonts(zoom: zoom)
        last = made
        return made
    }
}
