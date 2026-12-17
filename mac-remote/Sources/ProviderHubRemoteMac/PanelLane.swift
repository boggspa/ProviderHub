import AppKit
import ProviderHubRemoteCore

/// A dispatch's identity and status stay visible even when its Fleet is closed.
struct PanelLane: Equatable {
    let id: String, memberID: String, name: String, lead: String, task: String
    let brand: Presentation
    let status: String
    let running: Bool, failed: Bool, done: Bool, canStop: Bool

    init(id: String, rows: [TranscriptItem], brand: Presentation, snapshot: TranscriptSnapshot, live: Set<String>) {
        self.id = id
        self.brand = brand
        let record = snapshot.dispatches.first { $0["id"].text == id }
        let to = record?["to"].text ?? ""
        let target = to.isEmpty ? rows.first?.entry.memberID ?? "" : to
        memberID = target
        let member = snapshot.members.first { $0["id"].text == target }
        name = [member?["name"].text, rows.first?.memberName, record?["toName"].text].compactMap { $0 }.first { !$0.isEmpty } ?? "Member"
        lead = record?["fromName"].text ?? ""
        task = record?["taskTitle"].text ?? ""
        let state = record?["status"].text
        running = snapshot.runIsOpen && (state.map(ChatTranscriptLanes.running) ?? rows.contains { live.contains($0.id) })
        failed = state == "error"
        done = state == "done"
        status = ChatTranscriptLanes.status(dispatch: state, member: member?["status"].text, running: running)
        canStop = running && snapshot.canStopLane && !target.isEmpty && member != nil
    }

    var help: String { [name, brand.label, status, task].filter { !$0.isEmpty }.joined(separator: " · ") }
}

extension NSAttributedString.Key {
    static let laneRim = Self("ProviderHubRemote.laneRim")
    static let laneTint = Self("ProviderHubRemote.laneTint")
}

/// Only the selected lane needs a second text container. Reuse its document
/// across deltas, and release it when its card leaves the transcript window.
final class LaneScrollView: NSScrollView {
    let document = TranscriptDocument()
    let body: TranscriptTextView

    init() {
        body = TranscriptTextView(frame: .zero, textContainer: document.container)
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        body.isEditable = false
        body.isSelectable = true
        body.drawsBackground = false
        body.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        body.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        documentView = body
    }
    required init?(coder: NSCoder) { nil }

    func measure(_ key: SegmentKey, width: CGFloat, zoom: CGFloat) -> CGFloat {
        let following = body.frame.height <= contentView.bounds.maxY + 16
        let fonts = TranscriptFonts.at(zoom)
        let column = max(80, width - fonts.z(24) - NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle))
        document.container.size = NSSize(width: column, height: CGFloat.greatestFiniteMagnitude)
        var rows = key.laneRows
        for index in rows.indices where !rows[index].visibleImages.isEmpty { rows[index].thumbnails = key.thumbnails }
        if document.fonts !== fonts { document.rebuild(rows, zoom: zoom) } else { document.apply(rows) }
        document.layout()
        let height = ceil(document.layoutManager.usedRect(for: document.container).height)
        let visible = key.open ? height : min(height, fonts.z(210))
        frame.size = NSSize(width: width - fonts.z(24), height: visible)
        body.frame.size = NSSize(width: column, height: height)
        if following && !key.open { contentView.scroll(to: NSPoint(x: 0, y: height - visible)) }
        reflectScrolledClipView(contentView)
        return visible
    }

    override func scrollWheel(with event: NSEvent) {
        if body.frame.height <= contentView.bounds.height { nextResponder?.scrollWheel(with: event) }
        else { super.scrollWheel(with: event) }
    }
}

extension RemoteModel {
    func stopLane(chat: String, member: String) {
        guard chat == selectedChatID, teamEditable, team["enabled"].flag, members.contains(where: { $0["id"].text == member }) else { return }
        control("team_member_stop", ["member": .string(member)])
    }
}
