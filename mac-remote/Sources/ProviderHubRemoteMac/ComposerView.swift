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
        var states: [ChatRosterMark] = []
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
    var context: CompanionContext?
    var folder = ""
    var git: CompanionGitSummary?
    /// The chat's accent: the clock with banked messages, and an update's arrow.
    var accentHex = ""
}

enum ComposerDrop {
    static let types: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff]
    static func supports(_ board: NSPasteboard) -> Bool { board.availableType(from: types) != nil }

    static func receive(_ board: NSPasteboard, files: (([URL]) -> Bool)?, image: ((String, Data) -> Bool)?) -> Bool {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return files?(urls) ?? false }
        if let data = board.data(forType: .png) { return image?("Dropped image.png", data) ?? false }
        if let data = board.data(forType: .tiff) { return image?("Dropped image.tiff", data) ?? false }
        return false
    }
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
        ComposerDrop.supports(sender.draggingPasteboard) && isEditable ? .copy : super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        ComposerDrop.supports(sender.draggingPasteboard) && isEditable ? .copy : super.draggingUpdated(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if ComposerDrop.supports(sender.draggingPasteboard) {
            return ComposerDrop.receive(sender.draggingPasteboard, files: onFiles, image: onData)
        }
        return super.performDragOperation(sender)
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
    /// ⌘Return: send, then start a new chat set up as this one (the Mac's
    /// Send and Start Fresh). Nil sends as Return does.
    var onSendFresh: (() -> Void)?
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
    private let ring = ContextButton()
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
        textView.registerForDraggedTypes(Array(Set(textView.registeredDraggedTypes + ComposerDrop.types)))
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = true
        textView.backgroundColor = Theme.composerSurface
        textView.textColor = Theme.ink
        textView.insertionPointColor = Theme.ink
        textView.textContainerInset = NSSize(width: 0, height: 3)
        textView.setAccessibilityLabel("Message")
        textView.onCommandReturn = { [weak self] in
            guard let self else { return }
            if let fresh = self.onSendFresh { fresh() } else { self.onSend?() }
        }
        textView.onFocus = { [weak self] in self?.focused = $0 }
        textView.onFiles = { [weak self] urls in
            guard let self, self.state.canAttach, self.state.enabled, !self.state.sendingFiles else { return false }
            self.onFiles?(urls); return true
        }
        textView.onData = { [weak self] name, data in
            guard let self, self.state.canAttach, self.state.enabled, !self.state.sendingFiles else { return false }
            self.onData?(name, data); return true
        }
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.composerSurface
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
            files.topAnchor.constraint(equalTo: topAnchor, constant: 12),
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
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
        applyFont()
        NotificationCenter.default.addObserver(self, selector: #selector(effectsChanged(_:)), name: Effects.changed, object: nil)
        // The reading font sets the draft; a chosen composer colour paints its card.
        NotificationCenter.default.addObserver(self, selector: #selector(typographyChanged(_:)), name: Typography.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(huesChanged(_:)), name: Hues.changed, object: nil)
        if Effects.season != nil { effectsChanged(Notification(name: Effects.changed)) }
    }
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { !Effects.drawsBehind }

    /// The season's frost, drawn once for the card's size and kept.
    private var frost: (key: String, image: CGImage?)?

    @objc private func typographyChanged(_ note: Notification) { applyFont() }
    @objc private func huesChanged(_ note: Notification) {
        needsDisplay = true
        textView.needsDisplay = true
        scroll.needsDisplay = true
    }

    @objc private func effectsChanged(_ note: Notification) {
        // The card's own paper stops at its edge, so the frost can show inside it.
        let frosted = Effects.season != nil
        textView.drawsBackground = !frosted
        scroll.drawsBackground = !frosted
        frost = nil
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        frost = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        if !Effects.drawsBehind { dirtyRect.within(bounds).paint(Theme.paper) }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.Radius.composer, yRadius: Theme.Radius.composer)
        Theme.composerSurface.setFill()
        path.fill()
        if let season = Effects.season, let context = NSGraphicsContext.current?.cgContext {
            let card = bounds.insetBy(dx: 0.5, dy: 0.5)
            let scale = window?.backingScaleFactor ?? 2
            let key = "\(season)|\(Theme.isDark)|\(card.size)|\(scale)"
            if frost?.key != key {
                frost = (key, SeasonPainter.frost(size: card.size, season: season, dark: Theme.isDark, radius: Theme.Radius.composer, scale: scale))
            }
            if let image = frost?.image {
                context.saveGState()
                path.addClip()
                // Softer while typing, as on the Mac.
                context.setAlpha(focused ? 0.78 : 1)
                // The picture's rows run up; this view runs down.
                context.translateBy(x: card.minX, y: card.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: CGRect(origin: .zero, size: card.size))
                context.restoreGState()
            }
        }
        // On glass too the card is the Mac's opaque writing surface
        // (HubTheme.Semantic.composerFill) on the transcript's paper: a blur
        // here would punch through the paper, and the Mac draws none.
        (focused ? Theme.composerRimFocused : Theme.composerRim).setStroke()
        path.lineWidth = 0.5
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

        attach.isHidden = !next.canAttach
        attach.isEnabled = next.enabled && !next.sendingFiles
        if first || next.approvalMode != old.approvalMode || next.configurable != old.configurable {
            let tone = Theme.approvalColor(next.approvalMode)
            let dot = NSImage(size: NSSize(width: 6, height: 6), flipped: false) { rect in
                tone.setFill()
                NSBezierPath(ovalIn: rect).fill()
                return true
            }
            approval.show(Theme.approvalLabel(next.approvalMode), color: tone, marks: [dot], size: 11, chevron: next.configurable)
            approval.toolTip = "Manual asks for edits and commands. Accept Edits allows repository patches and asks for commands. YOLO runs tools without prompts."
                + " Changes made during a turn apply when the chat is idle."
            approval.setAccessibilityLabel("Approval mode: " + Theme.approvalLabel(next.approvalMode))
        }
        chip.show(next.chip)
        chip.isEnabled = next.chip.opens
        chip.isHidden = next.chip.name.isEmpty && next.chip.members.isEmpty
        var brands = next.brands
        if next.context?.isTeam == false { brands[next.chatID] = next.chip.brand }
        ring.update(next.context, chat: next.chatID, brands: brands)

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
        chip.fitTeam(in: bar.frame.width - needed + chip.fullWidth + approval.fullWidth - approval.compactWidth)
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
