import Foundation

/// What one update of the companion's transcript draws, found once: the
/// outline of its rows, the part of it the window shows, and what a row needs
/// to know of the others.
///
/// It is built here rather than in the view because the outline is generic.
/// Inside this module the compiler makes a version for these rows alone;
/// called from another module, the same code reaches every property of every
/// row through a table and copies whole rows as it goes.
public struct CompanionOutline {
    public typealias Item = RemoteTranscriptItem
    public typealias Segment = ChatTranscriptSegment<RemoteTranscriptItem>

    public let segments: [Segment]
    /// The segments the window lays out, and whether there are more at either end.
    public let shown: [Segment]
    public let hasEarlier: Bool
    public let hasLater: Bool
    /// Rows drawn above where they belong (ChatTranscriptWindow.visible).
    public let borrowed: Set<String>
    /// The rows of each lane card and Fleet on show, by dispatch.
    public let lanes: [String: [Item]]
    public let repeatedModels: Set<String>
    /// The speaker headers with a row under them still being written.
    public let liveSpeakers: Set<String>

    public init(_ entries: [RemoteEntry], open: Bool, live: Set<String>, leads: [String: String], window: ChatTranscriptWindow) {
        let items = entries.map(Item.init)
        segments = Self.segments(items, open: open, live: live, leads: leads)
        // A Panel lane's card holds its live rows, so it pages as they would,
        // and so does a Fleet holding such a card.
        let cards = ChatTranscriptLanes.liveCards(items, live: live)
        let visible = window.visible(segments, liveEntryIDs: live.union(cards).union(ChatTranscriptFleets.holding(cards, in: segments)))
        (shown, hasEarlier, hasLater, borrowed) = (visible.segments, visible.hasEarlier, visible.hasLater, visible.borrowed)
        lanes = ChatTranscriptLanes.rows(items, shown: shown)
        repeatedModels = Segment.repeatedModels(in: shown)
        liveSpeakers = Self.liveSpeakers(segments, live: live)
    }

    /// The outline as drawn: each Panel lane's rows gathered into one card
    /// where the lane began (ChatTranscriptLanes), and more than one lane
    /// one lead dispatched in a turn into one Fleet (ChatTranscriptFleets), as
    /// on the Mac. Helpers stay delegate rows: the wire does not link a
    /// parallel delegate row to its helpers.
    public static func segments(_ items: [Item], open: Bool, live: Set<String>, leads: [String: String]) -> [Segment] {
        let lanes = ChatTranscriptLanes.gather(Segment.outline(items, open: open, isLive: { live.contains($0.id) })) { lane, first in
            Item(entry: .laneCard(lane, first: first.entry))
        }
        return ChatTranscriptFleets.gather(lanes, lead: { leads[$0] }, helpers: false) { id, first, members in
            Item(entry: .fleet(id, first: first.entry, members: members.map(\.encoded), lead: first.dispatchID.flatMap { leads[$0] }))
        }
    }

    /// The outline of one lane's own rows, inside its card.
    public static func lane(_ rows: [Item], live: Set<String>) -> [Segment] {
        Segment.outline(rows, open: true) { live.contains($0.id) }
    }

    private static func liveSpeakers(_ outline: [Segment], live: Set<String>) -> Set<String> {
        guard !live.isEmpty else { return [] }
        var result = Set<String>()
        var speaker: String?
        for segment in outline {
            switch segment.content {
            case .speaker: speaker = segment.id
            case .entry(let item):
                if live.contains(item.id), let speaker { result.insert(speaker) }
            case .fold(let items):
                if items.contains(where: { live.contains($0.id) }), let speaker { result.insert(speaker) }
            case .changes: speaker = nil
            }
        }
        return result
    }
}
