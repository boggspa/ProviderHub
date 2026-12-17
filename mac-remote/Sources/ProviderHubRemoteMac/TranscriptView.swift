import AppKit
import ProviderHubRemoteCore

/// Runs its action at most once per interval, on the main queue: on the next
/// turn when it has been quiet, otherwise when the interval is up. Everything
/// that redraws after a store change goes through one of these, so a fast
/// token stream costs a bounded number of layouts a second.
final class Coalescer {
    private let interval: TimeInterval
    private let action: () -> Void
    private var last = Date.distantPast
    private var pending = false

    init(interval: TimeInterval = 0.08, action: @escaping () -> Void) {
        self.interval = interval
        self.action = action
    }

    func signal() {
        guard !pending else { return }
        pending = true
        let wait = max(0, interval - Date().timeIntervalSince(last))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.fire() }
    }

    /// Runs now if a run is pending; for callers that are about to read the result.
    func flush() { if pending { fire() } }

    private func fire() {
        guard pending else { return }
        pending = false
        last = Date()
        action()
    }
}

/// The transcript's text: one attributed string in a TextKit 1 stack, kept as
/// a list of stretches so that a change replaces only what it changed.
final class TranscriptDocument {
    let storage = NSTextStorage()
    let layoutManager = TranscriptLayoutManager()
    let container = NSTextContainer(size: NSSize(width: Theme.column, height: CGFloat.greatestFiniteMagnitude))
    private(set) var keys: [SegmentKey] = []
    private(set) var lengths: [Int] = []
    private(set) var fonts = TranscriptFonts.at(1)

    /// The characters one update replaced.
    struct Edit: Equatable {
        var location: Int
        var removed: Int
        var inserted: Int
    }

    init() {
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        layoutManager.allowsNonContiguousLayout = false
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
    }

    static func attributed(_ keys: [SegmentKey], fonts: TranscriptFonts) -> (text: NSAttributedString, lengths: [Int]) {
        let text = NSMutableAttributedString()
        var lengths: [Int] = []
        for key in keys {
            let piece = TranscriptRenderer.render(key, fonts: fonts)
            text.append(piece)
            lengths.append(piece.length)
        }
        return (text, lengths)
    }

    /// Everything again, for another chat or another zoom.
    func rebuild(_ next: [SegmentKey], zoom: CGFloat) {
        TableCache.shared.removeAll()
        fonts = TranscriptFonts.at(zoom)
        let made = Self.attributed(next, fonts: fonts)
        withStorageMutation {
            if let textView = container.textView,
               textView.selectedRanges.count != 1 || textView.selectedRange() != NSRange(location: 0, length: 0) {
                textView.setSelectedRange(NSRange(location: 0, length: 0))
            }
            // Detaching the layout manager avoids feeding a large negative
            // changeInLength through NSLayoutManager.textStorage(_:edited:...)
            // and resets prior glyph, layout-hole and table-block state before
            // the replacement text is attached.
            storage.removeLayoutManager(layoutManager)
            storage.setAttributedString(made.text)
            storage.addLayoutManager(layoutManager)
        }
        keys = next
        lengths = made.lengths
    }

    /// Replaces the stretches whose keys changed. A streamed delta changes one
    /// key, and within its stretch only the characters that differ are
    /// replaced, so TextKit lays out the changed lines and nothing else.
    @discardableResult
    func apply(_ next: [SegmentKey]) -> Edit? {
        let old = keys, shared = min(old.count, next.count)
        var prefix = 0
        while prefix < shared, old[prefix] == next[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shared - prefix, old[old.count - 1 - suffix] == next[next.count - 1 - suffix] { suffix += 1 }
        guard prefix < old.count - suffix || prefix < next.count - suffix else { return nil }

        let start = lengths[..<prefix].reduce(0, +)
        let range = NSRange(location: start, length: lengths[prefix..<(old.count - suffix)].reduce(0, +))
        let replacement = NSMutableAttributedString()
        var made: [Int] = []
        for key in next[prefix..<(next.count - suffix)] {
            let piece = TranscriptRenderer.render(key, fonts: fonts)
            replacement.append(piece)
            made.append(piece.length)
        }
        let head = commonPrefix(range, replacement)
        let tail = commonSuffix(range, replacement, limit: min(range.length, replacement.length) - head)
        let edit = Edit(location: start + head, removed: range.length - head - tail, inserted: replacement.length - head - tail)
        if edit.removed > 0 || edit.inserted > 0 {
            withStorageMutation {
                storage.beginEditing()
                storage.replaceCharacters(in: NSRange(location: edit.location, length: edit.removed),
                                          with: replacement.attributedSubstring(from: NSRange(location: head, length: edit.inserted)))
                storage.endEditing()
            }
        }
        lengths.replaceSubrange(prefix..<(old.count - suffix), with: made)
        keys = next
        return edit
    }

    /// TextKit 1 on macOS 11 resizes a vertically resizable text view inside
    /// `NSLayoutManager.textStorage(_:edited:...)` via `_enableTextViewResizing`.
    /// On a layer-backed view, `setFrameSize` updates layer geometry and calls
    /// `setNeedsDisplay(true)` (`avoidAdditionalLayout: false`), re-entering
    /// `_NSFastFillAllLayoutHolesForGlyphRange` while the edit is still in
    /// flight and underflowing the character range when the text shrinks. Keep
    /// the text view from resizing or running layout until the edit ends;
    /// callers lay out and fit the view immediately afterwards (`settle`).
    private func withStorageMutation(_ edit: () -> Void) {
        let textView = container.textView
        let transcriptView = textView as? TranscriptTextView
        let wasResizable = textView?.isVerticallyResizable ?? false
        transcriptView?.isEditingStorage = true
        textView?.isVerticallyResizable = false
        defer {
            textView?.isVerticallyResizable = wasResizable
            transcriptView?.isEditingStorage = false
        }
        edit()
    }

    func layout() { layoutManager.ensureLayout(for: container) }

    func offset(ofSegment index: Int) -> Int { lengths[..<index].reduce(0, +) }

    func segment(at character: Int) -> Int? {
        var end = 0
        for (index, length) in lengths.enumerated() {
            end += length
            if character < end { return index }
        }
        return lengths.isEmpty ? nil : lengths.count - 1
    }

    /// How many leading characters, with their attributes, the storage's range
    /// and the new text share.
    private func commonPrefix(_ range: NSRange, _ new: NSAttributedString) -> Int {
        let limit = min(range.length, new.length)
        guard limit > 0 else { return 0 }
        var old = [unichar](repeating: 0, count: limit), fresh = [unichar](repeating: 0, count: limit)
        storage.mutableString.getCharacters(&old, range: NSRange(location: range.location, length: limit))
        (new.string as NSString).getCharacters(&fresh, range: NSRange(location: 0, length: limit))
        var same = 0
        while same < limit, old[same] == fresh[same] { same += 1 }
        // Attribute runs are compared through Core Foundation: the Swift calls
        // copy each run's dictionary across the bridge, twice, and a long
        // reply has hundreds of runs.
        let before = storage as CFAttributedString, after = new as CFAttributedString
        var matched = 0
        while matched < same {
            var oldRun = CFRange(), newRun = CFRange()
            let was = CFAttributedStringGetAttributesAndLongestEffectiveRange(before, range.location + matched,
                                                                              CFRange(location: range.location, length: same), &oldRun)
            let now = CFAttributedStringGetAttributesAndLongestEffectiveRange(after, matched, CFRange(location: 0, length: same), &newRun)
            guard CFEqual(was, now) else { break }
            matched = min(oldRun.location + oldRun.length - range.location, newRun.location + newRun.length)
        }
        same = min(same, matched)
        // Never part a composed character from its other half.
        if same > 0, same < new.length { same = (new.string as NSString).rangeOfComposedCharacterSequence(at: same).location }
        return same
    }

    private func commonSuffix(_ range: NSRange, _ new: NSAttributedString, limit: Int) -> Int {
        guard limit > 0 else { return 0 }
        var old = [unichar](repeating: 0, count: limit), fresh = [unichar](repeating: 0, count: limit)
        storage.mutableString.getCharacters(&old, range: NSRange(location: NSMaxRange(range) - limit, length: limit))
        (new.string as NSString).getCharacters(&fresh, range: NSRange(location: new.length - limit, length: limit))
        var same = 0
        while same < limit, old[limit - 1 - same] == fresh[limit - 1 - same] { same += 1 }
        let before = storage as CFAttributedString, after = new as CFAttributedString
        var matched = 0
        while matched < same {
            var oldRun = CFRange(), newRun = CFRange()
            let was = CFAttributedStringGetAttributesAndLongestEffectiveRange(before, NSMaxRange(range) - 1 - matched,
                                                                              CFRange(location: NSMaxRange(range) - same, length: same), &oldRun)
            let now = CFAttributedStringGetAttributesAndLongestEffectiveRange(after, new.length - 1 - matched,
                                                                              CFRange(location: new.length - same, length: same), &newRun)
            guard CFEqual(was, now) else { break }
            matched = min(NSMaxRange(range) - oldRun.location, new.length - newRun.location)
        }
        same = min(same, matched)
        if same > 0, same < new.length {
            let sequence = (new.string as NSString).rangeOfComposedCharacterSequence(at: new.length - same)
            if sequence.location != new.length - same { same = new.length - NSMaxRange(sequence) }
        }
        return max(0, same)
    }
}

/// The transcript's text view: read-only, selectable, and plain when copied.
final class TranscriptTextView: NSTextView {
    /// The message under a character, for Copy Message.
    var message: ((Int) -> String?)?
    var onEscape: (() -> Void)?
    private var clicked = 0
    private var hoverArea: NSTrackingArea?
    /// True while `TranscriptDocument` is mutating `textStorage`. Prevents
    /// AppKit layer-geometry updates from re-entering TextKit 1 layout mid-edit.
    var isEditingStorage = false

    // MARK: The row under the pointer

    override func setNeedsDisplay(_ rect: NSRect, avoidAdditionalLayout flag: Bool) {
        let editing = isEditingStorage || (textStorage?.editedMask.rawValue ?? 0) != 0
        super.setNeedsDisplay(rect, avoidAdditionalLayout: flag || editing)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        hover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hover(at: nil)
    }

    /// Looks again at the row under the pointer, after the rows moved under it.
    func rehover() {
        guard let window, window.isKeyWindow else { hover(at: nil); return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        hover(at: visibleRect.contains(point) ? point : nil)
    }

    /// The row the pointer is on, when it is one the Mac lifts or dates
    /// under the pointer; nothing is laid out again, only those rows redrawn.
    private func hover(at point: NSPoint?) {
        guard let manager = layoutManager as? TranscriptLayoutManager, let storage = textStorage, let container = textContainer else { return }
        var row: Int?
        if let point, storage.length > 0 {
            let inside = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            let glyph = manager.glyphIndex(for: inside, in: container)
            let used = manager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            if inside.y >= used.minY - 4, inside.y <= used.maxY + 4 {
                let paragraph = storage.mutableString.paragraphRange(for: NSRange(location: manager.characterIndexForGlyph(at: glyph), length: 0))
                if TranscriptLayoutManager.lifts(storage, at: paragraph.location)
                    || storage.attribute(.hoverStamp, at: paragraph.location, effectiveRange: nil) != nil {
                    row = paragraph.location
                }
            }
        }
        guard row != manager.hovered else { return }
        let before = manager.hovered
        manager.hovered = row
        for location in [before, row].compactMap({ $0 }) where location < storage.length {
            let paragraph = storage.mutableString.paragraphRange(for: NSRange(location: location, length: 0))
            let glyphs = manager.glyphRange(forCharacterRange: paragraph, actualCharacterRange: nil)
            var rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
            rect = NSRect(x: 0, y: rect.minY + textContainerOrigin.y - 8, width: bounds.width, height: rect.height + 16)
            setNeedsDisplay(rect)
        }
    }

    /// Forgets the row under the pointer when the text changes under it.
    func forgetHover() { (layoutManager as? TranscriptLayoutManager)?.hovered = nil }

    /// Escape belongs to the window (it denies an approval), not to the
    /// text view's word completion.
    override func cancelOperation(_ sender: Any?) { onEscape?() }

    /// Files dropped on the window go to the composer; a read-only text view
    /// would swallow the drag and refuse it.
    override func updateDragTypeRegistration() { unregisterDraggedTypes() }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    /// Copies what was written: no attachment placeholders, and a soft line
    /// break is a new line again.
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        let string = self.string as NSString
        let text = selectedRanges.map { string.substring(with: $0.rangeValue) }.joined(separator: "\n")
        pboard.clearContents()
        return pboard.setString(Self.plain(text), forType: .string)
    }

    static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{FFFC}", with: "").replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        clicked = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
        if message?(clicked) != nil {
            menu.addItem(withTitle: "Copy Message", action: #selector(copyMessage(_:)), keyEquivalent: "").target = self
        }
        if link(at: clicked) != nil {
            menu.addItem(withTitle: "Copy Link", action: #selector(copyLink(_:)), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "")
        return menu
    }

    private func link(at index: Int) -> URL? {
        guard let storage = textStorage, index < storage.length else { return nil }
        return storage.attribute(.link, at: index, effectiveRange: nil) as? URL
    }

    @objc private func copyMessage(_ sender: Any?) {
        guard let text = message?(clicked) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyLink(_ sender: Any?) {
        guard let url = link(at: clicked) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }
}

/// The transcript pane: the document in a scroll view, the reader's place in
/// it, and the links that open folds and copy code.
///
/// It lays out a window over the chat (ChatTranscriptWindow, as the Mac and
/// the iPhone do): the latest page while the reader follows it, held still
/// once they scroll away, and grown a chunk at a time ahead of them, four
/// screens ahead while still and two while a scroll moves. Before the rows
/// the remote holds run out, it asks the Mac for the page before them. Rows
/// that come or go above the reader never move the line being read.
final class TranscriptView: NSView, NSTextViewDelegate {
    let document = TranscriptDocument()
    let scroll = NSScrollView()
    let textView: TranscriptTextView
    /// Asks the Mac for the page before the first row the remote holds.
    var onThumbnail: ((RemoteAttachment, String, @escaping (Data?) -> Void) -> Void)?
    var onImage: ((RemoteAttachment, String) -> Void)?
    private var thumbnails: [String: Data] = [:]
    /// Seasonal touches or the sky show through: no paper of its own.
    var seeThrough = false {
        didSet {
            guard seeThrough != oldValue else { return }
            textView.drawsBackground = !seeThrough
            scroll.drawsBackground = !seeThrough
            textView.needsDisplay = true
        }
    }
    private var attempted = Set<String>()
    private var loading = Set<String>()
    private var previewSession = UUID()
    var onLoadOlder: (() -> Void)?
    var onStopLane: ((_ chat: String, _ member: String) -> Void)?
    private(set) var laneViews: [String: LaneScrollView] = [:]
    var onEscape: (() -> Void)? {
        get { textView.onEscape }
        set { textView.onEscape = newValue }
    }

    private var snapshot: TranscriptSnapshot?
    private var expansion = TranscriptExpansion()
    private var style = TranscriptStyle()
    private var chatID: String?
    /// Within 40 points of the end, and the end is the latest row: new text
    /// keeps the end in view.
    private var pinned = true
    private var adjusting = false
    private lazy var widthChange = Coalescer { [weak self] in self?.widthSettled() }

    /// The run of the outline being laid out, and whether the page before it failed to come.
    private(set) var page = TranscriptPage()
    /// The outline of the last update, which the window grows over.
    private var outline = TranscriptOutline()
    /// What the document shows now: rows beyond either end of the window,
    /// and rows drawn above where they belong.
    private var shown = TranscriptLayout()
    /// The first row the remote held when it last asked the Mac for the page before it.
    private var requestedBefore: String?
    /// A scroll the reader is making (a drag, a wheel or its glide).
    private var scrolling = false
    /// A step of the window is queued for the next turn of the run loop.
    private var growing = false
    /// Screens of rows kept laid out beyond the view at either end of the
    /// window, as on the Mac (ChatTranscriptScrollObserver) and the iPhone.
    static let stillReach: CGFloat = 4, movingReach: CGFloat = 2
    /// Segments the remote keeps in hand above the window before it asks the
    /// Mac for the page before its first, as the iPhone does.
    static let prefetch = ChatTranscriptWindow.page / 2

    override init(frame: NSRect) {
        textView = TranscriptTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), textContainer: document.container)
        super.init(frame: frame)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.allowsUndo = false
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.drawsBackground = true
        textView.backgroundColor = Theme.paper
        textView.textContainerInset = NSSize(width: Theme.margin, height: 16)
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        textView.displaysLinkToolTips = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = self
        textView.setAccessibilityLabel("Conversation")
        textView.message = { [weak self] in self?.message(at: $0) }

        scroll.documentView = textView
        scroll.verticalScroller = PaperScroller()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.paper
        scroll.findBarPosition = .aboveContent
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(scrollStarted(_:)), name: NSScrollView.willStartLiveScrollNotification,
                                               object: scroll)
        NotificationCenter.default.addObserver(self, selector: #selector(scrollEnded(_:)), name: NSScrollView.didEndLiveScrollNotification,
                                               object: scroll)
        // Another reading font or size lays every row out again, as a new zoom does.
        NotificationCenter.default.addObserver(self, selector: #selector(typographyChanged(_:)), name: Typography.changed, object: nil)
    }

    @objc private func typographyChanged(_ note: Notification) { rebuild() }
    required init?(coder: NSCoder) { nil }

    var zoom: CGFloat {
        get { style.zoom }
        set {
            guard newValue != style.zoom else { return }
            style.zoom = newValue
            fitColumn()
            style.width = document.container.size.width
            rebuild()
        }
    }

    /// The selected chat as it is now; nil when there is none.
    func show(_ next: TranscriptSnapshot?) {
        if next?.chat.id != chatID || next?.connected != snapshot?.connected {
            previewSession = UUID()
            attempted.removeAll()
            loading.removeAll()
            if next?.chat.id != chatID {
                thumbnails.removeAll()
                laneViews.values.forEach { $0.removeFromSuperview() }
                laneViews.removeAll()
            }
        }
        guard let next else {
            guard chatID != nil || document.storage.length > 0 else { return }
            snapshot = nil; chatID = nil; pinned = true
            outline = TranscriptOutline(); shown = TranscriptLayout(); page = TranscriptPage()
            textView.forgetHover()
            document.rebuild([], zoom: style.zoom)
            settle(anchor: nil)
            return
        }
        let previous = snapshot
        snapshot = next
        if next.chat.id != chatID {
            chatID = next.chat.id
            expansion = TranscriptExpansion()
            page = TranscriptPage()
            requestedBefore = nil
            pinned = true
            rebuild()
            return
        }
        let fresh = TranscriptBuilder.outline(next)
        if let previous {
            if previous.connected != next.connected { page.failed = false; requestedBefore = nil }
            // The request ended and the first row is still the one it asked
            // before: the Mac did not answer, or refused. Only Try again asks again.
            if previous.loadingOlder, !next.loadingOlder, next.hasOlder, let requestedBefore,
               next.entries.first?.id == requestedBefore { page.failed = true }
            // The Mac's page before lands above the window, which holds
            // still. When the quiet row at its top was waiting for it, a
            // chunk comes in with it, so that place never shows empty.
            if previous.entries.first?.id != next.entries.first?.id, page.window.start != .tail,
               page.window.range(in: outline.segments).lowerBound == 0, let grown = page.window.earlier(in: fresh.segments) {
                page.window = grown
            }
        }
        refresh(fresh)
    }

    private func layout(_ fresh: TranscriptOutline? = nil) -> TranscriptLayout {
        guard let snapshot else { return TranscriptLayout() }
        if let fresh { outline = fresh } else { outline = TranscriptBuilder.outline(snapshot) }
        var layout = TranscriptBuilder.layout(snapshot, outline: outline, expansion: expansion, style: style, page: page)
        var visible = Set<String>()
        for index in layout.keys.indices {
            let files = layout.keys[index].visibleImages
            for file in files {
                visible.insert(file.id)
                if let data = thumbnails[file.id] { layout.keys[index].thumbnails[file.id] = data }
                else if snapshot.connected, snapshot.supportsPreviews, loading.count < 2, !attempted.contains(file.id),
                        let onThumbnail {
                    let session = previewSession
                    attempted.insert(file.id)
                    loading.insert(file.id)
                    onThumbnail(file, snapshot.chat.id) { [weak self] data in
                        DispatchQueue.main.async {
                            guard let self, self.previewSession == session else { return }
                            self.loading.remove(file.id)
                            if let data { self.thumbnails[file.id] = data }
                            self.refresh(self.outline)
                        }
                    }
                }
            }
        }
        var active = Set<String>()
        for index in layout.keys.indices {
            guard let lane = layout.keys[index].selectedLane else { continue }
            active.insert(lane.id)
            let view = laneViews[lane.id] ?? LaneScrollView()
            if laneViews[lane.id] == nil {
                laneViews[lane.id] = view
                view.body.delegate = self
                view.body.onEscape = { [weak self] in self?.onEscape?() }
                view.body.message = { [weak self, weak view] character in
                    guard let view else { return nil }
                    return self?.message(at: character, in: view.document)
                }
                textView.addSubview(view)
            }
            view.body.setAccessibilityLabel(lane.help)
            layout.keys[index].laneHeight = view.measure(layout.keys[index], width: document.container.size.width, zoom: style.zoom)
        }
        for id in laneViews.keys where !active.contains(id) { laneViews.removeValue(forKey: id)?.removeFromSuperview() }
        thumbnails = thumbnails.filter { visible.contains($0.key) }
        attempted.formIntersection(visible.union(loading))
        return layout
    }

    private func rebuild() {
        shown = layout()
        textView.forgetHover()
        document.rebuild(shown.keys, zoom: style.zoom)
        settle(anchor: nil)
        queueReach()
    }

    private func refresh(_ fresh: TranscriptOutline? = nil) {
        // The reader's place is read from the document as it stands, before
        // this update changes what is drawn above it.
        let place = anchor()
        let made = layout(fresh)
        shown = made
        textView.forgetHover()
        guard document.apply(made.keys) != nil else { textView.rehover(); queueReach(); return }
        settle(anchor: place)
        queueReach()
    }

    // MARK: The reader's place

    /// Where the reader is: the first row on screen, how far into it the top
    /// line starts, and how far that line's baseline sits from the top of the
    /// view. A row is named by its id, so the place survives whatever is
    /// added, opened or loaded above it; the baseline is the words, so it
    /// holds even when the space above the row changes with its neighbour.
    private typealias Place = (id: String, within: Int, offset: CGFloat)

    private func anchor() -> Place? {
        guard !pinned, document.storage.length > 0 else { return nil }
        let visible = scroll.contentView.bounds, origin = textView.textContainerOrigin, manager = document.layoutManager
        var glyph = manager.glyphIndex(for: NSPoint(x: 4, y: max(0, visible.minY - origin.y) + 1), in: document.container)
        var character = manager.characterIndexForGlyph(at: glyph)
        guard var index = document.segment(at: character) else { return nil }
        // The quiet row at the top gives way to the page it waits for, and a
        // row drawn above where it belongs can have rows arrive beside it:
        // hold on to the first real row below them.
        var moved = false
        while index + 1 < document.keys.count, document.keys[index].kind == .older || shown.borrowed.contains(document.keys[index].id) {
            index += 1; moved = true
        }
        if moved {
            character = document.offset(ofSegment: index)
            glyph = manager.glyphIndexForCharacter(at: character)
        }
        let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let baseline = line.minY + manager.location(forGlyphAt: glyph).y
        return (document.keys[index].id, character - document.offset(ofSegment: index), baseline + origin.y - visible.minY)
    }

    /// After a change: the end stays in view if it was, otherwise the line the
    /// reader was on stays exactly where it is. An earlier page of history
    /// arrives above that line, so the height it adds is scrolled past in the
    /// same pass and nothing on screen moves.
    private func settle(anchor: Place?) {
        adjusting = true
        defer { adjusting = false }
        document.layout()
        textView.sizeToFit()
        let clip = scroll.contentView
        let limit = max(0, textView.frame.height - clip.bounds.height)
        var target = clip.bounds.minY
        if pinned {
            target = limit
        } else if let anchor, let index = document.keys.firstIndex(where: { $0.id == anchor.id }), document.lengths[index] > 0 {
            let character = document.offset(ofSegment: index) + min(anchor.within, document.lengths[index] - 1)
            let manager = document.layoutManager, glyph = manager.glyphIndexForCharacter(at: character)
            let baseline = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + manager.location(forGlyphAt: glyph).y
            target = min(limit, max(0, baseline + textView.textContainerOrigin.y - anchor.offset))
        }
        defer { placeSpinners(); placeLanes(); textView.rehover() }
        guard abs(target - clip.bounds.minY) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(clip)
    }

    private func placeLanes() {
        guard !laneViews.isEmpty else { return }
        let origin = textView.textContainerOrigin
        let manager = document.layoutManager
        for (index, key) in document.keys.enumerated() {
            guard let lane = key.selectedLane, let view = laneViews[lane.id] else { continue }
            let last = document.offset(ofSegment: index) + document.lengths[index] - 1
            let slot = manager.lineFragmentRect(forGlyphAt: manager.glyphIndexForCharacter(at: last), effectiveRange: nil)
            view.setFrameOrigin(NSPoint(x: origin.x + document.fonts.z(12), y: origin.y + slot.minY + document.fonts.z(8)))
        }
    }

    /// The small spinners after working speakers' names, laid over the room
    /// their headers keep for them. They move with the text as it scrolls.
    private var spinners: [SpinnerView] = []
    private func placeSpinners() {
        var slots: [(rect: NSRect, accent: String)] = []
        let storage = document.storage, manager = document.layoutManager, origin = textView.textContainerOrigin
        storage.enumerateAttribute(.spinner, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let accent = value as? String else { return }
            let rect = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil),
                                            in: document.container)
            slots.append((rect.offsetBy(dx: origin.x, dy: origin.y), accent))
        }
        while spinners.count < slots.count {
            let view = SpinnerView()
            textView.addSubview(view)
            spinners.append(view)
        }
        for (index, view) in spinners.enumerated() {
            guard index < slots.count else { view.isSpinning = false; view.isHidden = true; continue }
            let rect = slots[index].rect, side = min(rect.width, rect.height)
            view.frame = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side).integral
            view.color = Theme.accent(slots[index].accent)
            view.isHidden = false
            view.isSpinning = true
        }
    }

    @objc private func scrolled(_ note: Notification) {
        textView.rehover()
        guard !adjusting else { return }
        let visible = scroll.contentView.bounds
        // Following is the reader's choice: reaching the latest row resumes
        // it and scrolling away pauses it. The end of a window that stops
        // above the latest rows (a jump's) is not the end: there it grows.
        let following = visible.maxY >= textView.frame.height - 40 && !shown.hasLater
        if following != pinned {
            pinned = following
            if following {
                // Back at the latest activity, history paged in for reading goes again.
                if page.window != ChatTranscriptWindow() { page.window = ChatTranscriptWindow(); refresh() }
            } else {
                // Away from it the window holds still: rows that arrive below
                // never push one out of the top being read.
                page.window = page.window.held(in: outline.segments)
            }
        }
        reach()
    }

    @objc private func scrollStarted(_ note: Notification) { scrolling = true }
    @objc private func scrollEnded(_ note: Notification) {
        scrolling = false
        reach()
    }

    /// Near either end of the window while the reader is away from the
    /// latest, a chunk more there: four screens ahead while the rows are
    /// still, and only two while a scroll moves them, since a step lays out
    /// again what it adds. Following, only rows too few to fill the view ask
    /// for more.
    private func reach() {
        guard !growing, snapshot != nil, document.storage.length > 0 else { return }
        let visible = scroll.contentView.bounds
        let viewport = max(1, visible.height), content = textView.frame.height
        guard !pinned || content <= viewport + 1 else { return }
        let reach = viewport * (scrolling ? Self.movingReach : Self.stillReach)
        let above = visible.minY, below = content - visible.maxY
        guard let grow = (above < reach ? earlier() : nil) ?? (below < reach && shown.hasLater ? { [weak self] in self?.later() } : nil) else { return }
        growing = true
        // Never inside the scroll or layout pass this may be called from.
        DispatchQueue.main.async { [weak self] in
            self?.growing = false
            grow()
        }
    }

    private func queueReach() {
        guard !growing else { return }
        DispatchQueue.main.async { [weak self] in self?.reach() }
    }

    /// A chunk more of the rows the remote holds above the window and,
    /// before those run out, the Mac's page before its first. A page is asked
    /// for once; after a failure only the top row's Try again asks again.
    private func earlier() -> (() -> Void)? {
        guard let snapshot else { return nil }
        let fetches = snapshot.hasOlder && snapshot.connected && !snapshot.loadingOlder && !page.failed
            && requestedBefore != snapshot.entries.first?.id
        // The latest page grows only once held. All the remote holds and too
        // short to scroll, it still asks the Mac for the page before it,
        // until the view is full.
        guard page.window.start != .tail else { return fetches && !shown.hasEarlier ? { [weak self] in self?.askOlder() } : nil }
        guard shown.hasEarlier || fetches else { return nil }
        return { [weak self] in
            guard let self else { return }
            let grown = self.page.window.earlier(in: self.outline.segments)
            if let grown, grown != self.page.window { self.page.window = grown; self.refresh() }
            if fetches, self.page.window.range(in: self.outline.segments).lowerBound <= Self.prefetch { self.askOlder() }
        }
    }

    private func later() {
        guard let grown = page.window.later(in: outline.segments), grown != page.window else { return }
        page.window = grown
        refresh()
    }

    /// The Mac's page before the first row the remote holds.
    private func askOlder() {
        guard let first = snapshot?.entries.first?.id else { return }
        requestedBefore = first
        if page.failed { page.failed = false; refresh() }
        onLoadOlder?()
    }

    func scrollToEnd() {
        pinned = true
        if page.window != ChatTranscriptWindow() {
            page.window = ChatTranscriptWindow()
            refresh()
        }
        settle(anchor: nil)
    }

    /// Bring the entry itself a third of the way down the viewport. Speaker
    /// headers and change summaries can refer to the very same entry.
    @discardableResult
    func reveal(entry id: String) -> Bool {
        let row = outline.laneItems.first { $0.id == id }
        let card = row.flatMap { ChatTranscriptLanes.card($0) }
        let fleet = row.flatMap { ChatTranscriptFleets.fleet(holding: $0, in: outline.segments) }
        let targetID = fleet ?? card ?? id
        guard !id.isEmpty, let targetIndex = outline.segments.firstIndex(where: { segment in
            switch segment.content {
            case .entry(let item): return item.id == targetID
            case .fold(let items): return items.contains { $0.id == id }
            case .speaker, .changes: return false
            }
        }) else { return false }
        let segment = outline.segments[targetIndex]
        let window = page.window.around(targetIndex, in: outline.segments)
        if case .fold = segment.content { expansion.folds[segment.id] = true }
        if let fleet, let lane = row?.dispatchID { expansion.fleetSelections[fleet] = lane }
        if card != nil || window != page.window || document.keys.contains(where: { $0.id == segment.id && $0.kind == .fold && !$0.open }) {
            page.window = window
            pinned = false
            refresh(outline)
        }
        guard let index = document.keys.firstIndex(where: { $0.id == segment.id }),
              document.lengths[index] > 0 else { return false }
        var character = document.offset(ofSegment: index)
        if case .fold = segment.content {
            let range = NSRange(location: character, length: document.lengths[index])
            var found: Int?
            document.storage.enumerateAttribute(.foldedEntryID, in: range) { value, run, stop in
                if value as? String == id { found = run.location; stop.pointee = true }
            }
            guard let found else { return false }
            character = found
        }
        document.layout()
        let manager = document.layoutManager
        let glyph = manager.glyphIndexForCharacter(at: character)
        let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let clip = scroll.contentView
        let limit = max(0, textView.frame.height - clip.bounds.height)
        let target = min(limit, max(0, line.minY + textView.textContainerOrigin.y - (clip.bounds.height / 3).rounded()))
        adjusting = true
        clip.scroll(to: NSPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(clip)
        adjusting = false
        let following = target >= limit - 40 && !shown.hasLater
        if following != pinned {
            pinned = following
            if !following { page.window = page.window.held(in: outline.segments) }
            else if page.window != ChatTranscriptWindow() { page.window = ChatTranscriptWindow(); refresh() }
        }
        queueReach()
        return true
    }

    // MARK: The reading column

    override func layout() {
        super.layout()
        fitColumn()
    }

    /// The text column is 760 points at 100% zoom, centred, and narrower only
    /// when the pane is. While the pane is wider than that, a resize moves
    /// the column without laying any text out again. It is measured on the
    /// whole pane, as the composer's is, so the two line up: a legacy
    /// scroller (a mouse attached) sits in the right margin, and its coming
    /// and going never moves the column.
    private func fitColumn() {
        let available = scroll.frame.width
        guard available > 0 else { return }
        let width = max(220, min(Theme.column * style.zoom, available - Theme.margin * 2)).rounded(.down)
        let inset = max(Theme.margin, ((available - width) / 2).rounded(.down))
        let resized = document.container.size.width != width
        let place = resized ? anchor() : nil
        adjusting = true
        if textView.textContainerInset.width != inset { textView.textContainerInset = NSSize(width: inset, height: 16) }
        textView.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        if resized {
            document.container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            widthChange.signal()
        }
        adjusting = false
        if pinned || resized { settle(anchor: place) }
    }

    /// A bubble's shape depends on the column, so the user's messages are
    /// drawn again once the width stops changing.
    private func widthSettled() {
        style.width = document.container.size.width
        refresh()
    }

    // MARK: Links

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let url = link as? URL {
            // Only web links open, whatever a reply contains.
            if ["http", "https"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
            return true
        }
        guard let action = link as? String, action.hasPrefix("phr:") else { return true }
        let parts = action.dropFirst(4).split(separator: ":", maxSplits: 1).map(String.init)
        let argument = parts.count > 1 ? parts[1] : ""
        let source = textView === self.textView ? document : laneViews.values.first { $0.body === textView }?.document
        guard let source else { return true }
        switch parts.first {
        case "fleet", "lane", "expand-lane", "stop-lane":
            guard let index = source.segment(at: charIndex), source.keys[index].kind == .panel else { return true }
            let card = source.keys[index]
            switch parts.first {
            case "fleet": expansion.fleetSelections[card.id] = card.selectedLane == nil ? card.lanes.first?.id : nil
            case "lane":
                guard card.lanes.contains(where: { $0.id == argument }) else { return true }
                expansion.fleetSelections[card.id] = card.selectedLane?.id == argument ? nil : argument
            case "expand-lane": if let lane = card.selectedLane { toggle(&expansion.expandedLanes, lane.id) }
            default:
                if let chatID, let lane = card.selectedLane, lane.canStop { onStopLane?(chatID, lane.memberID) }
                return true
            }
        case "image":
            if let chatID, let index = source.segment(at: charIndex),
               let file = source.keys[index].visibleImages.first(where: { $0.id == argument }) {
                onImage?(file, chatID)
            }
            return true
        case "older": askOlder(); return true
        case "fold":
            let open = source.keys.first { $0.id == argument }?.open ?? false
            expansion.folds[argument] = !open
        case "tool": toggle(&expansion.tools, argument)
        case "sources": toggle(&expansion.sources, argument)
        case "changes": toggle(&expansion.changes, argument)
        case "change": toggle(&expansion.changeFiles, argument)
        case "changes-all": expansion.allChanges.insert(argument)
        case "copy":
            if let text = source.storage.attribute(.payload, at: charIndex, effectiveRange: nil) as? String {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                expansion.copied = argument
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                    guard let self, self.expansion.copied == argument else { return }
                    self.expansion.copied = nil
                    self.refresh()
                }
            }
        default: break
        }
        refresh()
        return true
    }

    private func toggle(_ set: inout Set<String>, _ value: String) {
        if set.contains(value) { set.remove(value) } else { set.insert(value) }
    }

    /// What Copy Message copies for the row under a click.
    private func message(at character: Int, in source: TranscriptDocument? = nil) -> String? {
        let document = source ?? self.document
        guard let index = document.segment(at: character) else { return nil }
        let key = document.keys[index]
        func message(_ entry: RemoteEntry) -> String {
            if entry.role == "tool" { return [entry.summary, entry.detail].filter { !$0.isEmpty }.joined(separator: "\n") }
            return entry.text
        }
        switch key.kind {
        case .entry:
            guard let text = key.entries.first.map(message), !text.isEmpty else { return nil }
            return text
        case .fold:
            if character < document.storage.length,
               let id = document.storage.attribute(.foldedEntryID, at: character, effectiveRange: nil) as? String,
               let entry = key.entries.first(where: { $0.id == id }) { return message(entry) }
            return key.entries.map(message).joined(separator: "\n\n")
        default: return nil
        }
    }

    // MARK: Find

    /// The Find menu drives the transcript whatever has the keyboard focus.
    func performFind(_ sender: Any?) { textView.performFindPanelAction(sender) }
}

/// The transcript's scroll bar. With scroll bars always shown, the system
/// draws their track in its own grey; on a custom background (Custom
/// Colours) the track takes the paper instead, with the system's hairline
/// edge, so the colour runs to the window's edge.
final class PaperScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        // While the sky or seasonal touches show through, the track is the system's, as before.
        guard scrollerStyle == .legacy, Hues.current.transcript != nil, !Effects.drawsBehind else {
            super.drawKnobSlot(in: slotRect, highlight: flag)
            return
        }
        Theme.paper.setFill()
        bounds.fill()
        Theme.hairline.setFill()
        NSRect(x: bounds.minX, y: bounds.minY, width: 1, height: bounds.height).fill()
    }
}
