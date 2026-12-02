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
        storage.setAttributedString(made.text)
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
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: edit.location, length: edit.removed),
                                      with: replacement.attributedSubstring(from: NSRange(location: head, length: edit.inserted)))
            storage.endEditing()
        }
        lengths.replaceSubrange(prefix..<(old.count - suffix), with: made)
        keys = next
        return edit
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
/// it, and the links that open folds, load history and copy code.
final class TranscriptView: NSView, NSTextViewDelegate {
    let document = TranscriptDocument()
    let scroll = NSScrollView()
    let textView: TranscriptTextView
    var onLoadOlder: (() -> Void)?
    var onEscape: (() -> Void)? {
        get { textView.onEscape }
        set { textView.onEscape = newValue }
    }

    private var snapshot: TranscriptSnapshot?
    private var expansion = TranscriptExpansion()
    private var style = TranscriptStyle()
    private var chatID: String?
    /// Within 40 points of the end: new text keeps the end in view.
    private var pinned = true
    private var adjusting = false
    private lazy var widthChange = Coalescer { [weak self] in self?.widthSettled() }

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
        textView.backgroundColor = Theme.surface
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
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.surface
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
    }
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
        guard let next else {
            guard chatID != nil || document.storage.length > 0 else { return }
            snapshot = nil; chatID = nil
            document.rebuild([], zoom: style.zoom)
            return
        }
        snapshot = next
        if next.chat.id != chatID {
            chatID = next.chat.id
            expansion = TranscriptExpansion()
            pinned = true
            rebuild()
        } else { refresh() }
    }

    private func currentKeys() -> [SegmentKey] {
        snapshot.map { TranscriptBuilder.keys($0, expansion: expansion, style: style) } ?? []
    }

    private func rebuild() {
        document.rebuild(currentKeys(), zoom: style.zoom)
        settle(anchor: nil)
    }

    private func refresh() {
        let place = anchor()
        guard document.apply(currentKeys()) != nil else { return }
        settle(anchor: place)
    }

    // MARK: The reader's place

    /// Where the reader is: the first row on screen, how far into it the top
    /// line starts, and how far that line sits from the top of the view. A row
    /// is named by its id, so the place survives whatever is added, opened or
    /// loaded above it.
    private typealias Place = (id: String, within: Int, offset: CGFloat)

    private func anchor() -> Place? {
        guard !pinned, document.storage.length > 0 else { return nil }
        let visible = scroll.contentView.bounds, origin = textView.textContainerOrigin, manager = document.layoutManager
        var glyph = manager.glyphIndex(for: NSPoint(x: 4, y: max(0, visible.minY - origin.y) + 1), in: document.container)
        var character = manager.characterIndexForGlyph(at: glyph)
        guard var index = document.segment(at: character) else { return nil }
        // The link at the top gives way to the page it loads; hold on to the first real row.
        if document.keys[index].kind == .older, index + 1 < document.keys.count {
            index += 1
            character = document.offset(ofSegment: index)
            glyph = manager.glyphIndexForCharacter(at: character)
        }
        let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return (document.keys[index].id, character - document.offset(ofSegment: index), line.minY + origin.y - visible.minY)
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
            let line = document.layoutManager.lineFragmentRect(forGlyphAt: document.layoutManager.glyphIndexForCharacter(at: character),
                                                               effectiveRange: nil)
            target = min(limit, max(0, line.minY + textView.textContainerOrigin.y - anchor.offset))
        }
        guard abs(target - clip.bounds.minY) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(clip)
    }

    @objc private func scrolled(_ note: Notification) {
        guard !adjusting else { return }
        let visible = scroll.contentView.bounds
        pinned = visible.maxY >= textView.frame.height - 40
        // Reading back towards the start of what is loaded fetches the page before it.
        if visible.minY < 300, textView.frame.height > visible.height, let snapshot, snapshot.hasOlder, !snapshot.loadingOlder {
            onLoadOlder?()
        }
    }

    func scrollToEnd() {
        pinned = true
        settle(anchor: nil)
    }

    /// Brings a row into view a third of the way down, as the live line's
    /// jump does; a row inside a closed fold brings the fold. False when the
    /// row is not loaded.
    @discardableResult
    func reveal(entry id: String) -> Bool {
        guard !id.isEmpty, let index = document.keys.firstIndex(where: { $0.id == id || $0.entries.contains { $0.id == id } }),
              document.lengths[index] > 0 else { return false }
        document.layout()
        let manager = document.layoutManager
        let glyph = manager.glyphIndexForCharacter(at: document.offset(ofSegment: index))
        let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let clip = scroll.contentView
        let limit = max(0, textView.frame.height - clip.bounds.height)
        let target = min(limit, max(0, line.minY + textView.textContainerOrigin.y - (clip.bounds.height / 3).rounded()))
        pinned = target >= limit - 40
        adjusting = true
        clip.scroll(to: NSPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(clip)
        adjusting = false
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
        switch parts.first {
        case "older": onLoadOlder?()
        case "fold":
            let open = document.keys.first { $0.id == argument }?.open ?? false
            expansion.folds[argument] = !open
        case "tool": toggle(&expansion.tools, argument)
        case "sources": toggle(&expansion.sources, argument)
        case "change": toggle(&expansion.changeFiles, argument)
        case "changes-all": expansion.allChanges.insert(argument)
        case "copy":
            if let text = document.storage.attribute(.payload, at: charIndex, effectiveRange: nil) as? String {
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
    private func message(at character: Int) -> String? {
        guard let index = document.segment(at: character) else { return nil }
        let key = document.keys[index]
        switch key.kind {
        case .entry:
            guard let entry = key.entries.first else { return nil }
            if entry.role == "tool" { return [entry.summary, entry.detail].filter { !$0.isEmpty }.joined(separator: "\n") }
            return entry.text.isEmpty ? nil : entry.text
        case .fold:
            return key.entries.map { [$0.summary, $0.detail].filter { !$0.isEmpty }.joined(separator: "\n") }.joined(separator: "\n\n")
        default: return nil
        }
    }

    // MARK: Find

    /// The Find menu drives the transcript whatever has the keyboard focus.
    func performFind(_ sender: Any?) { textView.performFindPanelAction(sender) }
}
