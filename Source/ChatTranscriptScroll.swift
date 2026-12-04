import AppKit
import SwiftUI

/// Auto-follow is an intention, not a property inferred from changing layout.
/// A user's scroll cancels even an already queued follow before AppKit moves.
@MainActor
final class ChatTranscriptFollow: ObservableObject {
    @Published private(set) var followsLatest = true
    private var pending: DispatchWorkItem?
    private var generation: UInt64 = 0
    private(set) var interacting = false
    /// A jump window ends above the latest rows, so reaching its bottom is
    /// not reaching the latest; only Latest resumes following then.
    var holdsAboveLatest = false
    /// The top of each row on screen (ChatTranscriptRowMark), so the row the
    /// reader is at can stay where it is while the window changes above it.
    let rowMarks = NSHashTable<ChatTranscriptRowMark.Mark>.weakObjects()
    /// The observer's probe, which a mark asks to look again when it stops
    /// or starts being a row the reader can be held by.
    weak var probe: ChatTranscriptScrollObserver.Probe?

    func request(_ action: @escaping () -> Void) {
        guard followsLatest, !interacting else { return }
        if let probe { probe.needsLayout = true; return }
        guard pending == nil else { return }
        let token = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.pending = nil
            guard self.followsLatest, !self.interacting else { return }
            if let probe = self.probe { probe.needsLayout = true; return }
            // Before AppKit attaches, use SwiftUI's end target outside the
            // update transaction. After attachment, layout owns the anchor.
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction, action)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30, execute: work)
    }

    func pause() {
        cancel()
        if followsLatest { followsLatest = false; probe?.note() }
    }
    func beginInteraction() { interacting = true; pause() }
    func endInteraction(atBottom: Bool) {
        interacting = false
        if atBottom, !holdsAboveLatest, !followsLatest { followsLatest = true }
    }
    func resume() {
        cancel(); interacting = false
        if !followsLatest { followsLatest = true }
        probe?.needsLayout = true
    }
    func cancel() {
        generation &+= 1
        pending?.cancel(); pending = nil
    }
}

/// Observe the existing SwiftUI scroll view. This adds no second scroll view
/// and never consumes input or changes responder/selection behavior.
///
/// It also pages history in without a button. Near either end of the
/// transcript's window it asks for a chunk more there, so the rows are laid
/// out before the reader reaches them: four screens ahead while the reader is
/// still, two while they scroll. And while the reader is away from the latest,
/// the row the viewport's top is in stays where it is on screen whatever
/// comes, goes or grows above it.
@MainActor
struct ChatTranscriptScrollObserver: NSViewRepresentable {
    let follow: ChatTranscriptFollow
    /// Grow the window by a chunk above or below; nil when it cannot.
    var earlier: (() -> Void)?
    var later: (() -> Void)?
    func makeNSView(context: Context) -> Probe { Probe(follow: follow) }
    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.earlier = earlier; nsView.later = later
        // A window that can still grow below ends above the latest rows.
        follow.holdsAboveLatest = later != nil
        // Once this update is placed: hold the reader's row, then measure.
        nsView.needsLayout = true
        nsView.attach()
    }
    static func dismantleNSView(_ nsView: Probe, coordinator: ()) { nsView.detach() }

    @MainActor final class Probe: NSView {
        let follow: ChatTranscriptFollow
        var earlier: (() -> Void)?
        var later: (() -> Void)?
        private weak var scroll: NSScrollView?
        private var monitor: Any?
        private var notifications: [NSObjectProtocol] = []
        private var wheelEnd: DispatchWorkItem?
        private var liveScroll = false
        private var growing = false
        /// The row the viewport's top edge was in, where that row's top was
        /// in the document and where the viewport was, when the layout or the
        /// reader last moved; and the document's height then.
        private var spots: [(row: ChatTranscriptRowMark.Mark, y: CGFloat, clip: CGFloat)] = []
        private var notedHeight: CGFloat = 0
        private var viewportSize: CGSize = .zero
        /// Screens of rows kept laid out beyond the viewport at either end of
        /// the window: ahead while the reader is still, and the least while
        /// they scroll (docs/transcript-scroll-profiling.md).
        static let stillReach: CGFloat = 4
        static let movingReach: CGFloat = 2

        init(follow: ChatTranscriptFollow) { self.follow = follow; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        // SwiftUI has placed every row by the time this view lays out: the
        // document grew first, then the rows moved, then this. Earlier than
        // here the rows are still where they were; later, the frame is drawn.
        override func layout() {
            super.layout()
            hold()
            reach()
        }
        // Rows changed height without the transcript updating this view (a
        // row's own state): hold the reader all the same, once they are placed.
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { detach() }
            else { attach() }
        }
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            // SwiftUI may insert the probe before its scroll ancestor.
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }

        func attach() {
            guard window != nil, let enclosing = enclosingScrollView, enclosing !== scroll else { return }
            // The first attachment must retain onAppear's queued initial
            // follow. Reparenting an existing viewport cancels its old target.
            detach(cancelFollow: scroll != nil); scroll = enclosing
            follow.probe = self
            needsLayout = true
            let center = NotificationCenter.default
            notifications.append(center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: enclosing, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.liveScroll = true; self?.follow.beginInteraction() }
            })
            notifications.append(center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: enclosing, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.liveScroll = false; self?.finishInteraction() }
            })
            // Wheel, knob, keys, a jump or a follow: wherever the viewport goes.
            enclosing.contentView.postsBoundsChangedNotifications = true
            notifications.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: enclosing.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scrolled() }
            })
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown]) { [weak self] event in
                MainActor.assumeIsolated { self?.observe(event) }
                return event
            }
        }

        private func observe(_ event: NSEvent) {
            // Code hides rather than leaves the window while Providers shows,
            // so a click or scroll there can land over this transcript's frame.
            guard let scroll, event.window === scroll.window, !scroll.isHiddenOrHasHiddenAncestor else { return }
            if event.type == .keyDown {
                // Page/Home/End/arrows only when focus belongs to this pane.
                guard [115, 116, 119, 121, 125, 126].contains(event.keyCode),
                      let responder = window?.firstResponder as? NSView,
                      responder === scroll || responder.isDescendant(of: scroll) else { return }
            } else {
                let point = scroll.convert(event.locationInWindow, from: nil)
                guard scroll.bounds.contains(point) else { return }
                if event.type == .leftMouseDown {
                    guard let scroller = scroll.verticalScroller,
                          scroller.frame.contains(point) else { return }
                }
            }
            follow.beginInteraction()
            wheelEnd?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.liveScroll else { return }
                self.finishInteraction()
            }
            wheelEnd = work
            // Also handles wheel mice/key scrolling, which may have no phase.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
        }

        private func finishInteraction() {
            wheelEnd?.cancel(); wheelEnd = nil
            guard let scroll, let document = scroll.documentView else { return }
            let visible = scroll.documentVisibleRect
            let distance = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
            follow.endInteraction(atBottom: distance <= 2)
            // Still now: lay out what the next scroll will want.
            reach()
        }

        /// The viewport moved. The reader moved it, unless the document's
        /// height changed with it: then a layout is under way, and AppKit has
        /// kept the viewport inside a document that shrank before the rows
        /// moved. hold() answers that once they have.
        private func scrolled() {
            guard let scroll else { return }
            if follow.followsLatest {
                if scroll.contentView.bounds.size != viewportSize { needsLayout = true }
                return
            }
            if let document = scroll.documentView, abs(document.bounds.height - notedHeight) > 0.5 {
                // Several bounds notifications can precede one row layout.
                // Keep the previous anchor until hold() has seen the new rows.
                needsLayout = true
            } else { note() }
            reach()
        }

        /// Rows the window gained or lost above the reader, or that grew
        /// there, moved the row the reader is at down or up the document. The
        /// viewport moves by as much, in the layout pass that moved it, so
        /// that row and all the reader sees stays where it was on screen: no
        /// frame is drawn in between. Measured from that row rather than the
        /// document's height, so rows that grow at the bottom in the same pass
        /// take no part, and from where it is in the document, so the reader's
        /// own scrolling never counts. Following, the end is what is held.
        private func hold() {
            guard let scroll else { return }
            let clip = scroll.contentView
            viewportSize = clip.bounds.size
            if follow.followsLatest {
                // A row can change height independently of transcriptVersion,
                // and activity controls can resize just the viewport. Pin the
                // actual bottom in the pass that placed both, before display.
                spots.removeAll(keepingCapacity: true)
                guard let document = scroll.documentView else { return }
                let bounds = clip.convert(document.bounds, from: document)
                guard bounds.height > clip.bounds.height else { return }
                var target = clip.bounds
                target.origin.y = clip.isFlipped ? bounds.maxY - target.height : bounds.minY
                let constrained = clip.constrainBoundsRect(target)
                if abs(constrained.minY - clip.bounds.minY) > 0.5 {
                    clip.scroll(to: constrained.origin)
                    scroll.reflectScrolledClipView(clip)
                }
                return
            }
            defer { note() }
            guard let spot = spots.first(where: { $0.row.holds && $0.row.window != nil && $0.row.isDescendant(of: clip) }) else { return }
            let moved = spot.row.convert(spot.row.bounds, to: clip).minY - spot.y
            let target = spot.clip + moved
            guard abs(target - clip.bounds.minY) > 0.5 else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: target))
            scroll.reflectScrolledClipView(clip)
        }

        /// The row the viewport's top edge is in, now: the last to start at
        /// or above it, or, above the first row, the first. Its own height
        /// can change, as a fold opens, without moving its top. A row drawn
        /// above where it belongs is passed over: what the window gains can
        /// land between it and the row being read.
        func note() {
            spots.removeAll(keepingCapacity: true)
            guard let scroll else { return }
            let clip = scroll.contentView
            var above: (row: ChatTranscriptRowMark.Mark, y: CGFloat)?, below: (row: ChatTranscriptRowMark.Mark, y: CGFloat)?
            for mark in follow.rowMarks.allObjects where mark.holds && mark.window != nil && mark.isDescendant(of: clip) {
                let y = mark.convert(mark.bounds, to: clip).minY
                if y <= clip.bounds.minY + 0.5 { if y > above?.y ?? -.infinity { above = (mark, y) } }
                else if y < below?.y ?? .infinity { below = (mark, y) }
            }
            if let above { spots.append((above.row, above.y, clip.bounds.minY)) }
            // A tool fold can replace the top row. Keep its visible neighbour
            // at the same screen position if the original mark disappears.
            if let below, above == nil || below.y < clip.bounds.maxY { spots.append((below.row, below.y, clip.bounds.minY)) }
            notedHeight = scroll.documentView?.bounds.height ?? 0
        }

        /// Near either end of the window while the reader is away from the
        /// latest, ask for a chunk more there. A step lays out every row the
        /// window holds again, which takes longer than a frame whatever the
        /// chunk, so the window grows ahead while the reader is still (within
        /// `stillReach` screens) and, while they scroll, only once they come
        /// within `movingReach`. Steps follow one another until the reach is
        /// covered, each measured once the one before has landed.
        func reach() {
            guard !growing, !follow.followsLatest, let scroll, let document = scroll.documentView else { return }
            let visible = scroll.documentVisibleRect, bounds = document.bounds
            let reach = visible.height * (follow.interacting ? Self.movingReach : Self.stillReach)
            let above = document.isFlipped ? visible.minY - bounds.minY : bounds.maxY - visible.maxY
            let below = document.isFlipped ? bounds.maxY - visible.maxY : visible.minY - bounds.minY
            guard let grow = (above < reach ? earlier : nil) ?? (below < reach ? later : nil) else { return }
            growing = true
            // Never inside the update or layout pass this may be called from.
            DispatchQueue.main.async { [weak self, weak scroll] in
                guard let self else { return }
                self.growing = false
                guard let scroll, self.scroll === scroll, !self.follow.followsLatest else { return }
                grow()
            }
        }

        func detach(cancelFollow: Bool = true) {
            wheelEnd?.cancel(); wheelEnd = nil
            if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil
            for token in notifications { NotificationCenter.default.removeObserver(token) }
            notifications.removeAll(); scroll = nil; liveScroll = false; spots.removeAll()
            if follow.probe === self { follow.probe = nil }
            if cancelFollow { follow.cancel() }
        }
    }
}

/// The top of one transcript row, behind it, so the observer can tell which
/// row the viewport's top is in and keep it there.
@MainActor
struct ChatTranscriptRowMark: NSViewRepresentable {
    let follow: ChatTranscriptFollow
    /// False for a row drawn above where it belongs (ChatTranscriptWindow's
    /// `borrowed`), which the reader is never held by.
    var holds = true
    func makeNSView(context: Context) -> Mark { Mark(follow: follow) }
    func updateNSView(_ nsView: Mark, context: Context) {
        guard nsView.holds != holds else { return }
        nsView.holds = holds
        // Which row the reader is at may have changed: look again.
        follow.probe?.needsLayout = true
    }

    @MainActor final class Mark: NSView {
        let follow: ChatTranscriptFollow
        var holds = true
        init(follow: ChatTranscriptFollow) { self.follow = follow; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { follow.rowMarks.add(self) } else { follow.rowMarks.remove(self) }
        }
    }
}
