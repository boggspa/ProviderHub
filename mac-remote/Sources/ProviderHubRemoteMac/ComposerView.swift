import AppKit
import ProviderHubRemoteCore

/// Everything the composer shows, worked out from the model once per refresh.
struct ComposerState: Equatable {
    struct File: Equatable {
        var id: String
        var name: String
        var size: Int
    }
    /// The roster chip: a solo chat's model, or a Team's members in roster order.
    struct Chip: Equatable {
        var brand = Presentation(.null)
        var name = ""
        /// The account where its provider has several, then the effort.
        var detail = ""
        var speed = ""
        var members: [Presentation] = []
        /// Which members are working, in roster order: their plates take their accent.
        var working: [Bool] = []
        /// It opens the roster picker; otherwise it is a label.
        var opens = false
        var help = ""
        var value = ""
    }
    var chatID = ""
    var draft = ""
    var placeholder = ""
    /// Connected, and the store is not waiting on a fresh snapshot.
    var enabled = false
    var connected = false
    var zoom: CGFloat = 1
    var approvalMode = "manual"
    /// Model, effort and approval mode can be changed now.
    var configurable = false
    var chip = Chip()
    var running = false
    /// Typing during a run sends an update that steers it.
    var steering = false
    var hasDraft = false
    var canSend = false
    var canSteer = false
    var turnStartedAt: Date?
    var files: [File] = []
    var sendingFiles = false
    var canAttach = false
    var mentions: [MentionTarget] = []
    /// Each member's look, by member id, for the @ list.
    var brands: [String: Presentation] = [:]
    /// The clock that sends later, from companion extension 6, and how many wait.
    var schedules = false
    var scheduled = 0
    /// The chat's context in use and its model's window, for the ring before
    /// the turn time; nil while the Mac has not said, or while a Team works.
    var contextUsed: Int?
    var contextLimit: Int?
    /// The chat's accent: the clock with banked messages, and an update's arrow.
    var accentHex = ""
}

/// The draft. Return sends it and Shift- or Option-Return starts a new line,
/// as in the Mac app's composer; files pasted or dropped become attachments.
final class ComposerTextView: NSTextView {
    var placeholder = "" { didSet { if placeholder != oldValue { needsDisplay = true } } }
    var onCommandReturn: (() -> Void)?
    var onFocus: ((Bool) -> Void)?
    /// Takes files as attachments; false when the Mac does not accept them.
    var onFiles: (([URL]) -> Bool)?
    var onData: ((String, Data) -> Bool)?

    override func keyDown(with event: NSEvent) {
        let command = event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command)
        if event.keyCode == 36, command, isEditable { onCommandReturn?(); return }
        super.keyDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let taken = super.becomeFirstResponder()
        if taken { onFocus?(true) }
        return taken
    }
    override func resignFirstResponder() -> Bool {
        let given = super.resignFirstResponder()
        if given { onFocus?(false) }
        return given
    }

    override func didChangeText() {
        super.didChangeText()
        // The placeholder shares the first line with the text that replaces it.
        if (string as NSString).length <= 1 { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty, let font else { return }
        let origin = textContainerOrigin
        NSAttributedString(string: placeholder, attributes: [.font: font, .foregroundColor: Theme.tertiaryInk])
            .draw(at: NSPoint(x: origin.x + (textContainer?.lineFragmentPadding ?? 0), y: origin.y))
    }

    private func files(on board: NSPasteboard) -> [URL] {
        (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    override func paste(_ sender: Any?) {
        let board = NSPasteboard.general
        let urls = files(on: board)
        if !urls.isEmpty, onFiles?(urls) == true { return }
        // A copied picture has no text beside it; a copied word-processor
        // paragraph has both and is pasted as its words.
        if board.string(forType: .string) == nil, let image = NSImage(pasteboard: board), let tiff = image.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]), onData?("Pasted image.png", png) == true { return }
        pasteAsPlainText(sender)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        files(on: sender.draggingPasteboard).isEmpty ? super.draggingEntered(sender) : .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        files(on: sender.draggingPasteboard).isEmpty ? super.draggingUpdated(sender) : .copy
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = files(on: sender.draggingPasteboard)
        if urls.isEmpty { return super.performDragOperation(sender) }
        return onFiles?(urls) ?? false
    }
}

/// The Team members an `@` being typed could name. It sits just above the
/// composer; the arrows, Tab, Return and Escape reach it from the text view.
final class MentionListView: CardView {
    var onChoose: ((MentionTarget) -> Void)?
    private var rows: [(target: MentionTarget, brand: Presentation)] = []
    private var selected = 0
    private static let rowHeight: CGFloat = 30, shown = 6

    override init(frame: NSRect) {
        super.init(frame: frame)
        radius = Theme.Radius.code
        fill = Theme.composerFill
        rim = Theme.composerRim
        isHidden = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel("Team members")
    }
    required init?(coder: NSCoder) { nil }

    func show(_ rows: [(target: MentionTarget, brand: Presentation)], selected: Int) {
        self.rows = Array(rows.prefix(Self.shown))
        self.selected = min(selected, max(0, self.rows.count - 1))
        isHidden = rows.isEmpty
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 280, height: CGFloat(rows.count) * Self.rowHeight + 10)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        for (index, row) in rows.enumerated() {
            let rect = NSRect(x: 5, y: 5 + CGFloat(index) * Self.rowHeight, width: bounds.width - 10, height: Self.rowHeight)
            if index == selected {
                Theme.selection.setFill()
                NSBezierPath(roundedRect: rect, xRadius: Theme.Radius.chip, yRadius: Theme.Radius.chip).fill()
            }
            ProviderMark.draw(row.brand, in: NSRect(x: rect.minX + 8, y: rect.midY - 8, width: 16, height: 16))
            let name = NSMutableAttributedString(string: row.target.name, attributes: [
                .font: Theme.font(12.5, .medium), .foregroundColor: Theme.ink, .paragraphStyle: style])
            name.append(NSAttributedString(string: "   " + row.target.label, attributes: [
                .font: Theme.font(11), .foregroundColor: Theme.secondaryInk, .paragraphStyle: style]))
            name.draw(with: NSRect(x: rect.minX + 32, y: rect.midY - 8, width: rect.width - 40, height: 16),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = Int((point.y - 5) / Self.rowHeight)
        if rows.indices.contains(index) { onChoose?(rows[index].target) }
    }
}

/// The composer, as the Mac's: one card on the reading column holding any
/// attachments, the draft (one line to eight) and a row of controls. On the
/// left, + attaches and the approval mode; on the right, the roster chip (the
/// model with its effort, or a Team's marks), the running turn's clock, the
/// clock that sends later, and send or stop. A short row keeps the chip's
/// and the mode's marks and drops their words.
final class ComposerView: NSView, NSTextViewDelegate {
    var onDraft: ((String) -> Void)?
    var onSend: (() -> Void)?
    var onStop: (() -> Void)?
    var onAttach: (() -> Void)?
    var onFiles: (([URL]) -> Void)?
    var onData: ((String, Data) -> Void)?
    var onRemoveFile: ((String) -> Void)?
    /// Escape with no @ list open; true when something took it.
    var onEscape: (() -> Bool)?
    /// The chip and the clock open their popovers from themselves.
    var onRoster: ((NSView) -> Void)?
    var onSchedule: ((NSView) -> Void)?
    var approvalMenu: (() -> NSMenu?)?
    let mentionList = MentionListView()

    private(set) var state = ComposerState()
    private let textView: ComposerTextView = Make.textView(ComposerTextView.self)
    private let scroll = NSScrollView()
    private let files = Make.stack(.horizontal, spacing: 6)
    private lazy var attach = GlyphButton("plus", size: 14, label: "Attach files or images", target: self, action: #selector(attachFiles(_:)))
    private let approval = MenuButton(label: "Approval mode")
    private let spacer = Make.spacer()
    private let chip = RosterChip()
    private let ring = ContextRing()
    private let turn = Make.label("", .monospacedDigitSystemFont(ofSize: 11, weight: .regular), Theme.secondaryInk)
    private lazy var clock = GlyphButton("clock", size: 12.5, label: "Send later", target: self, action: #selector(openSchedule(_:)))
    private lazy var interrupt = GlyphButton("arrow.uturn.forward", size: 13, weight: .semibold, side: 28, label: "Interrupt and send update",
                                             target: self, action: #selector(sendDraft(_:)))
    private lazy var stop = RoundButton(label: "Stop", target: self, action: #selector(stopRun(_:)))
    private lazy var send = RoundButton(label: "Send", target: self, action: #selector(sendDraft(_:)))
    private var bar: NSStackView!
    private var textHeight: NSLayoutConstraint!
    private var filesHeight: NSLayoutConstraint!
    private var filesGap: NSLayoutConstraint!
    private var timer: Timer?
    private var painted = false
    private var focused = false { didSet { if focused != oldValue { needsDisplay = true } } }
    private var mention: (start: Int, candidates: [MentionTarget], index: Int)?
    /// The `@` whose list was closed with Escape; it stays closed until another is typed.
    private var dismissed: Int?
    private var settingText = false
    private var primed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false

        textView.delegate = self
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = true
        textView.backgroundColor = Theme.composerFill
        textView.textColor = Theme.ink
        textView.insertionPointColor = Theme.ink
        textView.textContainerInset = NSSize(width: 0, height: 3)
        textView.setAccessibilityLabel("Message")
        textView.onCommandReturn = { [weak self] in self?.onSend?() }
        textView.onFocus = { [weak self] in self?.focused = $0 }
        textView.onFiles = { [weak self] urls in
            guard let self, self.state.canAttach else { return false }
            self.onFiles?(urls); return true
        }
        textView.onData = { [weak self] name, data in
            guard let self, self.state.canAttach else { return false }
            self.onData?(name, data); return true
        }
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.composerFill
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        files.isHidden = true
        addSubview(files)

        turn.setContentCompressionResistancePriority(.required, for: .horizontal)
        turn.setContentHuggingPriority(.required, for: .horizontal)
        stop.symbol = "stop.fill"
        stop.toolTip = "Stop and keep what has arrived (⌘.)"
        send.toolTip = "Send (Return)"
        interrupt.toolTip = "Interrupt and send this update (Return)"
        approval.menuProvider = { [weak self] in self?.state.configurable == true ? self?.approvalMenu?() : nil }
        chip.target = self
        chip.action = #selector(openRoster(_:))
        mentionList.onChoose = { [weak self] in self?.accept($0) }

        let bar = Make.stack(.horizontal, spacing: 6, [attach, approval, spacer, chip, ring, turn, clock, interrupt, stop, send])
        bar.setCustomSpacing(2, after: attach)
        bar.setCustomSpacing(2, after: approval)
        addSubview(bar)
        self.bar = bar

        textHeight = scroll.heightAnchor.constraint(equalToConstant: 24)
        filesHeight = files.heightAnchor.constraint(equalToConstant: 0)
        filesGap = scroll.topAnchor.constraint(equalTo: files.bottomAnchor)
        NSLayoutConstraint.activate([
            files.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            files.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            files.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
            filesHeight, filesGap,
            // With the text view's own 5 points of line padding, the draft
            // starts under the + glyph's left edge, as on the Mac.
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            textHeight,
            bar.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 6),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            bar.heightAnchor.constraint(equalToConstant: 28),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        applyFont()
    }
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        dirtyRect.within(bounds).paint(Theme.paper)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.Radius.composer, yRadius: Theme.Radius.composer)
        Theme.composerFill.setFill()
        path.fill()
        // On glass too the card is the Mac's opaque writing surface
        // (HubTheme.Semantic.composerFill) on the transcript's paper: a blur
        // here would punch through the paper, and the Mac draws none.
        // YOLO is the one mode worth marking on the composer itself: a faint
        // red outline. Otherwise the rim is neutral, a step brighter while the
        // draft has the keyboard.
        if state.approvalMode == "yolo" { Theme.failure.withAlphaComponent(focused ? 0.55 : 0.38).setStroke() }
        else { (focused ? Theme.composerRimFocused : Theme.composerRim).setStroke() }
        path.lineWidth = 1
        path.stroke()
    }

    override func layout() {
        super.layout()
        fitHeight()
        fitLabels()
    }

    func focus() { window?.makeFirstResponder(textView) }

    /// Where the roster picker and the schedule popover point from.
    var rosterAnchor: NSView { chip }
    var scheduleAnchor: NSView { clock }

    // MARK: State

    func update(_ next: ComposerState) {
        let old = state, first = !primed
        guard next != old || first else { return }
        primed = true
        state = next
        if next.zoom != old.zoom { applyFont() }
        if next.chatID != old.chatID {
            closeMentions()
            setText(next.draft)
            textView.undoManager?.removeAllActions()
        } else if textView.string != next.draft, !textView.hasMarkedText() {
            // The Mac accepted the message: the draft it was sent from is cleared.
            setText(next.draft)
        }
        textView.placeholder = next.placeholder
        textView.isEditable = next.enabled
        if next.mentions != old.mentions { paintMentions(); refreshMentions() }
        if next.approvalMode != old.approvalMode { needsDisplay = true }

        attach.isHidden = !next.canAttach
        attach.isEnabled = next.enabled && !next.sendingFiles
        if first || next.approvalMode != old.approvalMode || next.configurable != old.configurable {
            // The mode can change only between turns, but it is in force during
            // one, so then it is a label in full colour rather than a dimmed control.
            let tone = Theme.approvalColor(next.approvalMode)
            let dot = NSImage(size: NSSize(width: 6, height: 6), flipped: false) { rect in
                tone.setFill()
                NSBezierPath(ovalIn: rect).fill()
                return true
            }
            approval.show(Theme.approvalLabel(next.approvalMode), color: tone, marks: [dot], size: 11, chevron: next.configurable)
            approval.toolTip = "Manual asks for edits and commands. Accept Edits allows repository patches and asks for commands. YOLO runs tools without prompts."
                + (next.configurable ? "" : " The mode can change when this turn ends.")
            approval.setAccessibilityLabel("Approval mode: " + Theme.approvalLabel(next.approvalMode))
        }
        chip.show(next.chip)
        chip.isEnabled = next.chip.opens
        chip.isHidden = next.chip.name.isEmpty && next.chip.members.isEmpty
        ring.show(used: next.contextUsed, limit: next.contextLimit, accent: next.chip.brand.accent)

        let accent = Theme.accent(next.accentHex)
        clock.isHidden = !next.schedules
        clock.count = next.scheduled
        clock.tint = next.scheduled > 0 ? accent : Theme.secondaryInk
        clock.isEnabled = next.connected && (next.hasDraft || next.scheduled > 0)
        clock.toolTip = next.hasDraft ? "Send later" : next.scheduled > 0 ? "Scheduled messages" : "Type a message to send it later"
        clock.setAccessibilityLabel(next.hasDraft ? "Send later" : "Scheduled messages")
        clock.setAccessibilityValue(next.scheduled > 0 ? "\(next.scheduled) scheduled" : nil)

        // Typing during a run makes an update, as on the Mac: the arrow
        // interrupts the turn with it and Stop stays one click away.
        let updating = next.running && next.steering && next.hasDraft
        interrupt.isHidden = !updating
        interrupt.isEnabled = next.canSteer
        interrupt.tint = accent
        stop.isHidden = !next.running
        stop.isEnabled = next.connected
        send.isHidden = next.running
        send.isEnabled = next.canSend

        if next.files != old.files || next.sendingFiles != old.sendingFiles { rebuildFiles() }
        if next.turnStartedAt != old.turnStartedAt { restartClock() }
        needsLayout = true
    }

    /// The Mac's row drops its pills' words when the whole row would not
    /// fit with them; measured with the words, so the choice holds steady.
    private func fitLabels() {
        let shown = bar.arrangedSubviews.filter { !$0.isHidden }
        var needed: CGFloat = 0
        for (index, view) in shown.enumerated() {
            needed += view === spacer ? 8 : view === chip ? chip.fullWidth : view === approval ? approval.fullWidth : view.intrinsicContentSize.width
            guard index < shown.count - 1 else { continue }
            let custom = bar.customSpacing(after: view)
            needed += custom == NSStackView.useDefaultSpacing ? bar.spacing : custom
        }
        let roomy = needed <= bar.frame.width
        if chip.labels != roomy { chip.labels = roomy }
        if approval.compact == roomy { approval.compact = !roomy }
    }

    private func applyFont() {
        let font = TranscriptFonts.at(state.zoom).body
        textView.font = font
        textView.typingAttributes = [.font: font, .foregroundColor: Theme.ink]
        fitHeight()
    }

    private func setText(_ text: String) {
        settingText = true
        textView.string = text
        settingText = false
        textView.needsDisplay = true
        paintMentions()
        fitHeight()
    }

    /// One line to eight; past that the draft scrolls inside the field.
    private func fitHeight() {
        guard let manager = textView.layoutManager, let container = textView.textContainer, let font = textView.font else { return }
        manager.ensureLayout(for: container)
        let line = manager.defaultLineHeight(for: font)
        let height = (min(max(manager.usedRect(for: container).height, line), line * 8) + textView.textContainerInset.height * 2).rounded(.up)
        if abs(textHeight.constant - height) > 0.5 { textHeight.constant = height }
    }

    // MARK: Attachments

    private func rebuildFiles() {
        files.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for file in state.files {
            let chip = FileChip(file, removable: !state.sendingFiles) { [weak self] in self?.onRemoveFile?(file.id) }
            files.addArrangedSubview(chip)
        }
        files.isHidden = state.files.isEmpty
        filesHeight.constant = state.files.isEmpty ? 0 : 24
        filesGap.constant = state.files.isEmpty ? 0 : 6
    }

    // MARK: The turn clock

    private func restartClock() {
        timer?.invalidate(); timer = nil
        tick()
        guard state.turnStartedAt != nil else { return }
        // Once a second, for this label alone.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let code = state.turnStartedAt.map { Self.timecode(Date().timeIntervalSince($0)) } ?? ""
        turn.stringValue = code
        turn.isHidden = state.turnStartedAt == nil
        turn.toolTip = "Turn time"
        turn.setAccessibilityLabel(code.isEmpty ? nil : "Turn time " + code)
    }

    /// "01:12", and "1:02:03" past the hour, as the Mac's footer counts a turn.
    static func timecode(_ elapsed: TimeInterval) -> String {
        let seconds = Int(min(max(0, elapsed), Double(Int.max / 2)))
        return seconds < 3600 ? String(format: "%02d:%02d", seconds / 60, seconds % 60)
            : String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }

    // MARK: Actions

    @objc private func sendDraft(_ sender: Any?) { onSend?() }
    @objc private func stopRun(_ sender: Any?) { onStop?() }
    @objc private func attachFiles(_ sender: Any?) { onAttach?() }
    @objc private func openRoster(_ sender: Any?) { if state.chip.opens { onRoster?(chip) } }
    @objc private func openSchedule(_ sender: Any?) { onSchedule?(clock) }

    // MARK: Text

    func textDidChange(_ notification: Notification) {
        guard !settingText else { return }
        onDraft?(textView.string)
        fitHeight()
        paintMentions()
        refreshMentions()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !settingText else { return }
        refreshMentions()
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
        let plainReturn = !flags.contains(.shift) && !flags.contains(.option)
        // While the @ list is open it owns the arrows, Tab, Escape and a plain Return.
        if let open = mention {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): moveMention(-1); return true
            case #selector(NSResponder.moveDown(_:)): moveMention(1); return true
            case #selector(NSResponder.cancelOperation(_:)):
                dismissed = open.start
                closeMentions()
                return true
            case #selector(NSResponder.insertTab(_:)): accept(open.candidates[open.index]); return true
            case #selector(NSResponder.insertNewline(_:)) where plainReturn: accept(open.candidates[open.index]); return true
            default: break
            }
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            // Escape would otherwise open the spelling completions.
            _ = onEscape?()
            return true
        }
        guard selector == #selector(NSResponder.insertNewline(_:)), plainReturn else { return false }
        onSend?()
        return true
    }

    // MARK: Mentions

    /// Tints each tag the Mac would route. Temporary attributes only: the
    /// draft, and so the send, stays exactly what was typed.
    private func paintMentions() {
        guard let manager = textView.layoutManager else { return }
        let whole = NSRange(location: 0, length: (textView.string as NSString).length)
        if painted {
            manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
            manager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: whole)
            painted = false
        }
        guard !state.mentions.isEmpty, !textView.hasMarkedText() else { return }
        for match in Mentions.resolve(textView.string, members: state.mentions) where NSMaxRange(match.range) <= whole.length {
            let accent = Theme.accent(match.target.accentHex)
            manager.addTemporaryAttributes([.foregroundColor: accent, .backgroundColor: accent.withAlphaComponent(0.16)],
                                           forCharacterRange: match.range)
            painted = true
        }
    }

    private func refreshMentions() {
        let selection = textView.selectedRange()
        guard selection.length == 0, textView.isEditable, !textView.hasMarkedText(), !state.mentions.isEmpty,
              let typing = Mentions.typing(textView.string, caret: selection.location) else {
            dismissed = nil
            closeMentions()
            return
        }
        let candidates = Mentions.candidates(typing.query, members: state.mentions)
        guard !candidates.isEmpty, typing.start != dismissed else { closeMentions(); return }
        mention = (typing.start, candidates, min(mention?.index ?? 0, candidates.count - 1))
        showMentions()
    }

    private func showMentions() {
        guard let mention else { return }
        mentionList.show(mention.candidates.map { ($0, state.brands[$0.id] ?? Branding.presentation(route: $0.route, label: $0.label)) },
                         selected: mention.index)
    }

    private func moveMention(_ step: Int) {
        guard var open = mention else { return }
        let count = min(open.candidates.count, 6)
        open.index = (open.index + step + count) % count
        mention = open
        showMentions()
    }

    private func closeMentions() {
        guard mention != nil else { return }
        mention = nil
        mentionList.show([], selected: 0)
    }

    /// The typed tag becomes the member's whole name and a space, as one
    /// undoable step, with the caret after it.
    private func accept(_ target: MentionTarget) {
        guard let open = mention else { return }
        let caret = textView.selectedRange(), string = textView.string as NSString
        guard caret.length == 0, caret.location > open.start, caret.location <= string.length else { return }
        let next = caret.location < string.length ? string.character(at: caret.location) : 0
        let spaced = [0x20, 0x09, 0x0A].contains(next)
        closeMentions()
        textView.breakUndoCoalescing()
        textView.insertText("@" + target.name + (spaced ? "" : " "),
                            replacementRange: NSRange(location: open.start, length: caret.location - open.start))
        textView.breakUndoCoalescing()
        if spaced { textView.setSelectedRange(NSRange(location: textView.selectedRange().location + 1, length: 0)) }
        window?.makeFirstResponder(textView)
    }
}

/// The chat's context as a ring, as the Mac's ChatContextRing draws it: the
/// provider's accent, amber from 80% and red from 95%, on a faint track.
/// It holds still; it changes only when the Mac reports new figures.
final class ContextRing: NSView {
    private(set) var fraction: Double?
    private var tint = Theme.secondaryInk

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: 18, height: 26) }

    /// "172.9K", as the Mac writes a token count.
    static func count(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
        return String(value)
    }

    func show(used: Int?, limit: Int?, accent: NSColor) {
        guard let used, let limit, limit > 0 else {
            fraction = nil
            isHidden = true
            return
        }
        let next = min(1, max(0, Double(used) / Double(limit)))
        let tone = next >= 0.95 ? Theme.failure : next >= 0.8 ? Theme.contextWarn : accent
        isHidden = false
        guard next != fraction || tone != tint else { return }
        fraction = next
        tint = tone
        let percent = Int((next * 100).rounded())
        toolTip = "\(percent)% of context used · \(Self.count(used)) / \(Self.count(limit))"
        setAccessibilityLabel("Context used")
        setAccessibilityValue("\(percent)%")
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let fraction else { return }
        let center = NSPoint(x: bounds.midX, y: bounds.midY), radius: CGFloat = 6
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = 2
        tint.withAlphaComponent(0.22).setStroke()
        track.stroke()
        guard fraction > 0 else { return }
        // From twelve o'clock, clockwise.
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * CGFloat(fraction), clockwise: true)
        arc.lineWidth = 2
        arc.lineCapStyle = .round
        tint.setStroke()
        arc.stroke()
    }
}

/// One file waiting to go with the message.
private final class FileChip: NSView {
    private let remove: () -> Void

    init(_ file: ComposerState.File, removable: Bool, remove: @escaping () -> Void) {
        self.remove = remove
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: Symbols.image("paperclip", size: 10.5))
        icon.contentTintColor = Theme.secondaryInk
        let name = Make.label(file.name, Theme.font(11.5), Theme.ink)
        name.lineBreakMode = .byTruncatingMiddle
        name.toolTip = file.name
        let size = Make.label(Theme.bytes(file.size), Theme.font(11), Theme.secondaryInk)
        size.setContentCompressionResistancePriority(.required, for: .horizontal)
        size.setContentHuggingPriority(.required, for: .horizontal)
        let close = Make.icon("xmark", size: 8.5, label: "Remove \(file.name)", target: self, action: #selector(removeFile(_:)))
        close.isEnabled = removable
        let row = Make.stack(.horizontal, spacing: 5, [icon, name, size, close])
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            widthAnchor.constraint(lessThanOrEqualToConstant: 240),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        Theme.ink.withAlphaComponent(0.07).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.chip, yRadius: Theme.Radius.chip).fill()
    }

    @objc private func removeFile(_ sender: Any?) { remove() }
}
