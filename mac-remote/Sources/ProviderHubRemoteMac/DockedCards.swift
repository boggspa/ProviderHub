import AppKit
import ProviderHubRemoteCore

// What waits on the user sits between the transcript and the composer: an
// approval, the questions a model has asked, and the newest notice.

/// A tool call the Mac will not run until it is allowed.
final class ApprovalCard: CardView {
    var onDecide: ((Bool) -> Void)?

    private let origin = Make.label("", Theme.font(11), Theme.secondaryInk)
    private let caption = Make.label("", Theme.font(11.5), Theme.secondaryInk, selectable: true)
    private let action = CodeWell(limit: 132)
    private lazy var disclose = NSButton(title: "Action details", target: self, action: #selector(toggleDetails(_:)))
    private let details = CodeWell(limit: 120)
    private lazy var deny = PillButton("Deny", target: self, action: #selector(denyAction(_:)))
    private lazy var allow = PillButton("Allow once", filled: true, target: self, action: #selector(allowAction(_:)))
    private var shown: RemoteApproval?
    private var detailsOpen = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.composerFill
        rim = Theme.approvalRim
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel("Approval needed")

        let hand = NSImageView(image: Symbols.tinted("hand.raised.fill", size: 12, color: Theme.approvalManual))
        let title = Make.label("Approval needed", Theme.font(13, .semibold), Theme.ink)
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        title.setContentHuggingPriority(.required, for: .horizontal)
        origin.alignment = .right
        let header = Make.stack(.horizontal, spacing: 7, [hand, title, Make.spacer(), origin])

        disclose.isBordered = false
        disclose.font = Theme.font(11.5)
        disclose.contentTintColor = Theme.secondaryInk
        disclose.imagePosition = .imageLeading
        disclose.translatesAutoresizingMaskIntoConstraints = false

        deny.keyEquivalent = "d"
        deny.keyEquivalentModifierMask = .command
        deny.toolTip = "Deny (⌘D or Escape)"
        allow.keyEquivalent = "y"
        allow.keyEquivalentModifierMask = .command
        allow.toolTip = "Allow this once (⌘Y)"
        let buttons = Make.stack(.horizontal, spacing: 8, [Make.spacer(), deny, allow])

        let column = Column(spacing: 8, insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        column.add(header)
        column.add(caption)
        column.add(action)
        column.add(disclose, fill: false)
        column.add(details)
        column.add(buttons)
        column.setCustomSpacing(10, after: details)
        embed(column)
    }
    required init?(coder: NSCoder) { nil }

    /// `elsewhere` names the chat the approval belongs to when it is not the one on screen.
    func update(_ approval: RemoteApproval?, elsewhere: String?, enabled: Bool) {
        isHidden = approval == nil
        deny.isEnabled = enabled && approval != nil
        allow.isEnabled = enabled && approval != nil
        origin.stringValue = elsewhere ?? ""
        origin.isHidden = elsewhere == nil
        guard let approval, approval != shown else { shown = approval; return }
        if approval.id != shown?.id { detailsOpen = false }
        shown = approval
        // The runtime frames an action as a line ending in a colon ("Run in
        // /folder:") and then the action itself. The frame reads as a caption.
        let parts = approval.summary.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let framed = parts.count == 2 && parts[0].hasSuffix(":")
        caption.stringValue = framed ? String(parts[0]) : ""
        caption.isHidden = !framed
        action.text = framed ? String(parts[1]) : approval.summary
        let extra = approval.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        disclose.isHidden = extra.isEmpty || extra == action.text.trimmingCharacters(in: .whitespacesAndNewlines)
        details.text = approval.detail
        showDetails()
    }

    private func showDetails() {
        details.isHidden = disclose.isHidden || !detailsOpen
        disclose.image = Symbols.image(detailsOpen ? "chevron.down" : "chevron.right", size: 8.5, weight: .semibold)
    }

    @objc private func toggleDetails(_ sender: Any?) {
        detailsOpen.toggle()
        showDetails()
    }
    @objc private func denyAction(_ sender: Any?) { onDecide?(false) }
    @objc private func allowAction(_ sender: Any?) { onDecide?(true) }
}

/// Answers picked but not sent yet. They outlive the cards, which are rebuilt
/// when a question changes.
final class QuestionDrafts {
    var answers: [String: [String: [String]]] = [:]
    var custom = Set<String>()
    var text: [String: String] = [:]

    func clear(_ id: String) {
        answers.removeValue(forKey: id)
        custom = custom.filter { !$0.hasPrefix(id + ":") }
        text = text.filter { !$0.key.hasPrefix(id + ":") }
    }
}

/// One answer a question offers: a radio row, or a checkbox row where several may be chosen.
private final class OptionRow: NSButton {
    let item: String
    let label: String
    private let detail: String
    private let multi: Bool
    private let accent: NSColor
    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            setAccessibilityValue(isOn ? "selected" : "not selected")
            needsDisplay = true
        }
    }
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(item: String, option: RemoteQuestion.Option, multi: Bool, accent: NSColor, target: AnyObject?, action: Selector) {
        self.item = item
        label = option.label
        detail = option.description
        self.multi = multi
        self.accent = accent
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(multi ? .checkBox : .radioButton)
        setAccessibilityLabel(option.label)
        setAccessibilityHelp(option.description)
    }
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: detail.isEmpty ? 30 : 44) }
    override var isEnabled: Bool { didSet { needsDisplay = true } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        (isOn ? accent.withAlphaComponent(0.16) : Theme.ink.withAlphaComponent(hovered || isHighlighted ? 0.09 : 0.05)).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
        let symbol = multi ? (isOn ? "checkmark.square.fill" : "square") : (isOn ? "largecircle.fill.circle" : "circle")
        let glyph = Symbols.tinted(symbol, size: 13, color: isOn ? accent : Theme.secondaryInk)
        let top: CGFloat = detail.isEmpty ? bounds.midY - 8 : 7
        glyph.draw(in: NSRect(x: 11, y: top + 8 - glyph.size.height / 2, width: glyph.size.width, height: glyph.size.height),
                   from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.4, respectFlipped: true, hints: nil)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let ink = isEnabled ? Theme.ink : Theme.tertiaryInk
        NSAttributedString(string: label, attributes: [.font: Theme.font(12.5, .medium), .foregroundColor: ink, .paragraphStyle: style])
            .draw(with: NSRect(x: 34, y: top, width: bounds.width - 46, height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if !detail.isEmpty {
            NSAttributedString(string: detail, attributes: [.font: Theme.font(11), .foregroundColor: Theme.secondaryInk, .paragraphStyle: style])
                .draw(with: NSRect(x: 34, y: top + 17, width: bounds.width - 46, height: 14), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}

/// A question a model is waiting on: its options as rows, or a field for an
/// answer of the user's own, then Send answer and Dismiss.
final class QuestionCard: CardView, NSTextFieldDelegate {
    let question: RemoteQuestion
    var enabled = true { didSet { if enabled != oldValue { refresh() } } }

    private let accent: NSColor
    private let drafts: QuestionDrafts
    private let answer: ([String: [String]], Bool) -> Void
    private let column = Column(spacing: 8, insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
    private var options: [OptionRow] = []
    private var fields: [NSTextField] = []
    private var links: [NSButton] = []
    private var sendButton: PillButton?
    private var dismissButton: PillButton?

    init(_ question: RemoteQuestion, accent: NSColor, drafts: QuestionDrafts, answer: @escaping ([String: [String]], Bool) -> Void) {
        self.question = question
        self.accent = accent
        self.drafts = drafts
        self.answer = answer
        super.init(frame: .zero)
        fill = Theme.composerFill
        rim = Theme.composerRim
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel("Question from " + question.asker)
        embed(column)
        rebuild()
    }
    required init?(coder: NSCoder) { nil }

    private var chosen: [String: [String]] { drafts.answers[question.id] ?? [:] }
    private var complete: Bool { question.questions.allSatisfy { !(chosen[$0.id] ?? []).isEmpty } }

    private func rebuild() {
        column.removeAll()
        options = []; fields = []; links = []
        let mark = NSImageView(image: Symbols.tinted("questionmark.circle", size: 12.5, weight: .medium, color: accent))
        let asker = Make.label(question.asker + " asks", Theme.font(12, .semibold), Theme.ink)
        let standing = Make.label(question.mode == "wait" ? "Waiting for you" : "Answer when ready", Theme.font(11), Theme.secondaryInk)
        standing.setContentCompressionResistancePriority(.required, for: .horizontal)
        standing.setContentHuggingPriority(.required, for: .horizontal)
        column.add(Make.stack(.horizontal, spacing: 7, [mark, asker, Make.spacer(), standing]))

        for item in question.questions {
            if !item.header.isEmpty {
                let header = Make.label(item.header, Theme.font(11, .semibold), accent)
                column.add(header)
                column.setCustomSpacing(3, after: header)
            }
            column.add(Make.label(item.question, Theme.font(13), Theme.ink, lines: 0, selectable: true))
            let key = question.id + ":" + item.id
            if item.options.isEmpty || drafts.custom.contains(key) {
                let field = NSTextField(string: drafts.text[key] ?? "")
                field.identifier = NSUserInterfaceItemIdentifier(item.id)
                field.placeholderString = "Your answer…"
                field.font = Theme.font(12.5)
                field.isBordered = false
                field.drawsBackground = false
                field.focusRingType = .none
                field.lineBreakMode = .byTruncatingTail
                field.delegate = self
                field.setAccessibilityLabel("Your answer to " + item.question)
                let well = CardView()
                well.fill = Theme.card; well.rim = nil; well.radius = Theme.Radius.row; well.behind = Theme.composerFill
                well.embed(field, insets: NSEdgeInsets(top: 7, left: 9, bottom: 7, right: 9))
                column.add(well)
                fields.append(field)
                if !item.options.isEmpty { column.add(link("Back to options", item: item.id, action: #selector(backToOptions(_:))), fill: false) }
            } else {
                for option in item.options {
                    let row = OptionRow(item: item.id, option: option, multi: item.multiSelect, accent: accent, target: self, action: #selector(pick(_:)))
                    column.add(row)
                    column.setCustomSpacing(4, after: row)
                    options.append(row)
                }
                column.add(link("Other…", item: item.id, action: #selector(writeOwn(_:))), fill: false)
            }
        }

        let dismiss = PillButton("Dismiss", target: self, action: #selector(dismissQuestion(_:)))
        let send = PillButton("Send answer", filled: true, target: self, action: #selector(sendAnswer(_:)))
        dismissButton = dismiss; sendButton = send
        column.add(Make.stack(.horizontal, spacing: 8, [dismiss, Make.spacer(), send]))
        refresh()
    }

    private func link(_ title: String, item: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.identifier = NSUserInterfaceItemIdentifier(item)
        button.isBordered = false
        button.font = Theme.font(11.5)
        button.contentTintColor = Theme.secondaryInk
        button.translatesAutoresizingMaskIntoConstraints = false
        links.append(button)
        return button
    }

    private func refresh() {
        for row in options {
            row.isOn = (chosen[row.item] ?? []).contains(row.label)
            row.isEnabled = enabled
        }
        fields.forEach { $0.isEnabled = enabled }
        links.forEach { $0.isEnabled = enabled }
        sendButton?.isEnabled = enabled && complete
        dismissButton?.isEnabled = enabled
    }

    @objc private func pick(_ sender: OptionRow) {
        guard let item = question.questions.first(where: { $0.id == sender.item }) else { return }
        var values = chosen[item.id] ?? []
        if item.multiSelect {
            if values.contains(sender.label) { values.removeAll { $0 == sender.label } } else { values.append(sender.label) }
        } else { values = [sender.label] }
        drafts.answers[question.id, default: [:]][item.id] = values
        refresh()
    }

    @objc private func writeOwn(_ sender: NSButton) {
        guard let item = sender.identifier?.rawValue else { return }
        drafts.custom.insert(question.id + ":" + item)
        drafts.answers[question.id, default: [:]][item] = []
        rebuild()
        if let field = fields.first(where: { $0.identifier?.rawValue == item }) { window?.makeFirstResponder(field) }
    }

    @objc private func backToOptions(_ sender: NSButton) {
        guard let item = sender.identifier?.rawValue else { return }
        drafts.custom.remove(question.id + ":" + item)
        drafts.answers[question.id, default: [:]][item] = []
        rebuild()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let item = field.identifier?.rawValue else { return }
        drafts.text[question.id + ":" + item] = field.stringValue
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        drafts.answers[question.id, default: [:]][item] = trimmed.isEmpty ? [] : [trimmed]
        sendButton?.isEnabled = enabled && complete
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        if enabled, complete { answer(chosen, false) }
        return true
    }

    @objc private func sendAnswer(_ sender: Any?) { if complete { answer(chosen, false) } }
    @objc private func dismissQuestion(_ sender: Any?) { answer([:], true) }
}

/// The newest thing worth telling the user, with a way to put it away.
final class NoticeBar: CardView {
    var onClose: (() -> Void)?
    private let label = Make.label("", Theme.font(11.5), Theme.secondaryInk, lines: 3, selectable: true)
    private lazy var close = Make.icon("xmark", size: 9, label: "Dismiss notice", target: self, action: #selector(closeNotice(_:)))

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.raised
        rim = nil
        radius = Theme.Radius.row
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        addSubview(close)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            label.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -8),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            close.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            close.widthAnchor.constraint(equalToConstant: 16),
            close.heightAnchor.constraint(equalToConstant: 16),
        ])
    }
    required init?(coder: NSCoder) { nil }

    func update(_ text: String?, failure: Bool, closable: Bool) {
        isHidden = text == nil
        guard let text else { return }
        label.stringValue = text
        label.textColor = failure ? Theme.failure : Theme.secondaryInk
        close.isHidden = !closable
    }

    @objc private func closeNotice(_ sender: Any?) { onClose?() }
}
