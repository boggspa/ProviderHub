import AppKit
import ProviderHubRemoteCore

// Scheduled messages on Provider Hub Remote: the composer's clock, the line
// docked above the composer while messages are banked, and the popover both
// open, with Send later and the list. The Mac's Chat Host keeps the bank and
// delivers it (docs/chat-host.md, "Scheduled messages"); this shows it and
// sends the four actions, as the iOS companion's CompanionSchedule.swift does.
// Banking the draft is RemoteModel.scheduleDraft, beside the upload it shares
// with Send.

extension RemoteModel {
    /// The Mac banks messages for later from companion extension 6.
    var scheduleAvailable: Bool { (store.controls["extensionVersion"]?.int ?? 0) >= 6 }
    /// The selected chat's banked messages in delivery order, as the Mac's
    /// `scheduled` panel lists them.
    var scheduled: [RemoteValue] { selectionBound ? store.controls["scheduled"]?.rows ?? [] : [] }

    /// Changes a banked message's time, sends it now or cancels it; the
    /// Mac's refusal comes back to show.
    func scheduledAction(_ action: String, _ item: RemoteValue, due: Date? = nil, completion: @escaping (String?) -> Void) {
        var arguments: [String: RemoteValue] = ["scheduled": item["id"]]
        if let due { arguments["due"] = .number(due.timeIntervalSince1970) }
        performControl(action, arguments) { result in
            if case .failure(let error) = result { completion(error.message) } else { completion(nil) }
        }
    }

    /// Edit puts a banked message back in the empty composer and cancels it.
    /// Its files stay on the Mac, so only a message without any comes back,
    /// and only a whole one: the panel may have cut a long text short.
    func editable(_ item: RemoteValue) -> Bool {
        !hasDraft && item["attachments"].rows.isEmpty && !item["truncated"].flag
    }

    func editScheduled(_ item: RemoteValue, completion: @escaping (String?) -> Void) {
        guard editable(item) else { completion(nil); return }
        let text = item["text"].text
        setDraft(text)
        scheduledAction("schedule_cancel", item) { [weak self] refusal in
            // Still banked (or already sent): the composer must not hold a second copy.
            if refusal != nil, self?.draft == text { self?.setDraft("") }
            completion(refusal)
        }
    }
}

/// A banked message's time and opening words, as every surface writes them.
enum Scheduled {
    static func time(_ item: RemoteValue) -> String { ChatScheduleTime.label(Date(timeIntervalSince1970: item["due"].number ?? 0)) }

    /// The message's opening words, or its files when it has no text.
    static func firstLine(_ item: RemoteValue) -> String {
        let line = item["text"].text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? item["attachments"].rows.map { $0["name"].text }.joined(separator: ", ") : line
    }

    /// "Waiting" while it is due but held back, "Failed" when it will not go
    /// until it is changed or sent; nothing otherwise.
    static func state(_ item: RemoteValue, size: CGFloat) -> NSAttributedString? {
        switch item["state"].text {
        case "waiting":
            return NSAttributedString(string: "Waiting", attributes: [.font: Theme.font(size, .medium), .foregroundColor: Theme.contextWarn])
        case "failed":
            let text = NSMutableAttributedString(attributedString: InlineGlyph.symbol("exclamationmark.triangle.fill", tint: .failure, size: size - 1,
                                                                                       beside: Theme.font(size, .medium)))
            text.append(NSAttributedString(string: " Failed", attributes: [.font: Theme.font(size, .medium), .foregroundColor: Theme.failure]))
            return text
        default: return nil
        }
    }
}

/// What is banked, as one slim line against the composer: the message's time
/// and first line with a control to cancel it, or how many wait and when the
/// next goes. Like the live activity line it floats on the reading column,
/// and it opens the list.
final class ScheduledLine: NSView {
    var onOpen: (() -> Void)?
    var onCancel: ((RemoteValue) -> Void)?
    private var items: [RemoteValue] = []
    private var accent = Theme.secondaryInk
    private var zoom: CGFloat = 1
    private lazy var cancel = GlyphButton("xmark", size: 9.5, weight: .semibold, side: 20, label: "Cancel scheduled message",
                                          target: self, action: #selector(cancelItem(_:)))

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        cancel.translatesAutoresizingMaskIntoConstraints = true
        cancel.toolTip = "Cancel this scheduled message"
        addSubview(cancel)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityHelp("Shows the list")
        toolTip = "Scheduled messages"
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    func update(_ items: [RemoteValue], accent: NSColor, zoom: CGFloat) {
        guard items != self.items || zoom != self.zoom || accent != self.accent else { return }
        self.items = items
        self.accent = accent
        self.zoom = zoom
        isHidden = items.isEmpty
        cancel.isHidden = items.count != 1
        let next = items.first { $0["state"].text != "failed" }
        setAccessibilityLabel(items.count == 1 ? "Scheduled message" : "\(items.count) scheduled messages")
        setAccessibilityValue(next.map { "Next " + Scheduled.time($0) } ?? "")
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: ceil(20 * zoom) + ceil(8 * zoom)) }

    override func layout() {
        super.layout()
        let side = ceil(20 * zoom)
        cancel.frame = NSRect(x: bounds.width - 12 - side, y: 0, width: side, height: side)
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.surface.setFill()
        dirtyRect.within(bounds).fill()
        let line = NSMutableAttributedString()
        let font = Theme.font(12 * zoom), strong = Theme.font(12 * zoom, .medium)
        let height = ceil(20 * zoom)
        let clock = Symbols.tinted("clock", size: 11.5 * zoom, weight: .medium, color: accent)
        clock.draw(in: NSRect(x: 12, y: (height - clock.size.height) / 2, width: clock.size.width, height: clock.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        let left = 12 + clock.size.width + 7 * zoom
        if items.count == 1, let item = items.first {
            line.append(NSAttributedString(string: Scheduled.time(item), attributes: [.font: strong, .foregroundColor: Theme.ink]))
            if let state = Scheduled.state(item, size: 10.5 * zoom) {
                line.append(NSAttributedString(string: "  ", attributes: [.font: font]))
                line.append(state)
            }
            line.append(NSAttributedString(string: "  " + Scheduled.firstLine(item), attributes: [.font: font, .foregroundColor: Theme.secondaryInk]))
        } else {
            line.append(NSAttributedString(string: "\(items.count) scheduled", attributes: [.font: strong, .foregroundColor: Theme.ink]))
            if let next = items.first(where: { $0["state"].text != "failed" }) {
                line.append(NSAttributedString(string: " · next " + Scheduled.time(next), attributes: [.font: font, .foregroundColor: Theme.secondaryInk]))
            }
            let failed = items.filter { $0["state"].text == "failed" }.count
            if failed > 0 {
                line.append(NSAttributedString(string: "  ", attributes: [.font: font]))
                line.append(InlineGlyph.symbol("exclamationmark.triangle.fill", tint: .failure, size: 10 * zoom, beside: Theme.font(11 * zoom)))
                line.append(NSAttributedString(string: " \(failed) failed", attributes: [.font: Theme.font(11 * zoom), .foregroundColor: Theme.failure]))
            }
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
        let right = cancel.isHidden ? bounds.width - 12 : cancel.frame.minX - 4
        let size = line.boundingRect(with: NSSize(width: max(0, right - left), height: height), options: [.usesLineFragmentOrigin]).size
        line.draw(with: NSRect(x: left, y: (height - size.height) / 2, width: max(0, right - left), height: size.height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override func mouseDown(with event: NSEvent) { onOpen?() }
    override func accessibilityPerformPress() -> Bool { onOpen?(); return true }
    @objc private func cancelItem(_ sender: Any?) { if let item = items.first { onCancel?(item) } }
}

/// The popover behind the clock and the docked line, as the Mac's
/// ChatSchedulePanel draws it: Send later while there is a draft to bank,
/// then each banked message. Changing a message's time uses the same
/// choices in place of the list.
final class SchedulePanel: NSViewController {
    var onSchedule: ((Date) -> Void)?
    var onChangeTime: ((RemoteValue, Date) -> Void)?
    var onSendNow: ((RemoteValue) -> Void)?
    var onEdit: ((RemoteValue) -> Void)?
    var onCancel: ((RemoteValue) -> Void)?
    var onClose: (() -> Void)?
    static let width: CGFloat = 340

    private var draft = false
    private var items: [RemoteValue] = []
    private var editable: Set<String> = []
    private var working = false
    private var notice = ""
    /// The banked message whose time is being changed.
    private var changing: String?
    private let root = FillView()
    private let column = Column(spacing: 0)
    private var shown: [String] = []
    private var later: Date
    private var changed = Date()
    private weak var picker: NSDatePicker?
    private weak var commitButton: PillButton?

    init(draft: Bool) {
        self.draft = draft
        later = Date().addingTimeInterval(60 * 60)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        root.embed(column)
        root.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        view = root
        rebuild()
    }

    func update(draft: Bool, items: [RemoteValue], editable: Set<String>, working: Bool, notice: String) {
        let ids = items.map { $0["id"].text }
        if let changing, !ids.contains(changing) { self.changing = nil }
        let before = (self.draft, self.items, self.editable, self.working, self.notice)
        self.draft = draft
        self.items = items
        self.editable = editable
        self.working = working
        self.notice = notice
        if ids.isEmpty && !draft { onClose?(); return }
        if before != (draft, items, editable, working, notice), isViewLoaded { rebuild() }
    }

    override func cancelOperation(_ sender: Any?) {
        if changing != nil { show(changing: nil) } else { onClose?() }
    }

    /// Back to the list once the Mac has taken a new time.
    func showList() {
        if changing != nil { show(changing: nil) }
    }

    /// The list, or one message's new time. Each page keeps the date it was given.
    private func show(changing next: String?, from due: Date? = nil) {
        if let picker { if changing == nil { later = picker.dateValue } else { changed = picker.dateValue } }
        picker = nil
        changing = next
        if let due { changed = max(due, Date().addingTimeInterval(60 * 60)) }
        rebuild()
    }

    private func rebuild() {
        if let picker { if changing == nil { later = picker.dateValue } else { changed = picker.dateValue } }
        column.removeAll()
        if let changing, let item = items.first(where: { $0["id"].text == changing }) {
            column.add(sendLater(title: "New time", action: "Change time", back: true) { [weak self] due in self?.onChangeTime?(item, due) })
        } else {
            if draft { column.add(sendLater(title: "Send later", action: "Schedule", back: false) { [weak self] due in self?.onSchedule?(due) }) }
            if !items.isEmpty {
                if draft {
                    let rule = RuleView()
                    column.add(rule)
                    column.setCustomSpacing(4, after: column.arrangedSubviews[column.arrangedSubviews.count - 2])
                    column.setCustomSpacing(4, after: rule)
                }
                let heading = Make.label("Scheduled", Theme.font(11, .semibold), Theme.secondaryInk)
                let header = FillView()
                header.embed(heading, insets: NSEdgeInsets(top: 10, left: 16, bottom: 2, right: 16))
                column.add(header)
                column.add(list())
            }
        }
        if !notice.isEmpty {
            let line = wrapping(notice, Theme.font(11), Theme.failure, selectable: true)
            let holder = FillView()
            holder.embed(line, insets: NSEdgeInsets(top: 4, left: 16, bottom: 12, right: 16))
            column.add(holder)
        }
        root.layoutSubtreeIfNeeded()
        preferredContentSize = NSSize(width: Self.width, height: ceil(root.fittingSize.height))
    }

    /// The quick choices with the time each gives, a date and time of the
    /// user's own, and what will happen at that time.
    private func sendLater(title: String, action: String, back: Bool, commit: @escaping (Date) -> Void) -> NSView {
        let panel = Column(spacing: 10, insets: NSEdgeInsets(top: 16, left: 8, bottom: 16, right: 8))
        let heading = Make.label(title, Theme.font(13, .semibold), Theme.ink)
        if back {
            let backButton = GlyphButton("chevron.left", size: 11, weight: .semibold, side: 18, label: "Back", target: self, action: #selector(goBack(_:)))
            backButton.toolTip = "Back to the list"
            panel.add(padded(Make.stack(.horizontal, spacing: 6, [backButton, heading, Make.spacer()])))
        } else {
            panel.add(padded(heading))
        }
        let choices = Column(spacing: 1)
        for choice in ChatScheduleTime.choices() {
            let row = ChoiceRow(choice.title, ChatScheduleTime.label(choice.date)) { [weak self] in
                guard let self, !self.working else { return }
                commit(choice.date)
            }
            choices.add(row)
        }
        panel.add(choices)
        let picker = NSDatePicker()
        picker.datePickerStyle = .textField
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.minDate = Date()
        picker.maxDate = Date().addingTimeInterval(366 * 86_400)
        picker.dateValue = back ? changed : later
        picker.font = Theme.font(12)
        picker.isBezeled = false
        picker.drawsBackground = false
        picker.target = self
        picker.action = #selector(dateChanged(_:))
        picker.setAccessibilityLabel("Date and time")
        picker.translatesAutoresizingMaskIntoConstraints = false
        self.picker = picker
        let button = PillButton(action, filled: true, target: self, action: #selector(commitDate(_:)))
        button.keyEquivalent = "\r"
        button.isEnabled = !working && picker.dateValue > Date()
        commitButton = button
        pending = commit
        panel.add(padded(Make.stack(.horizontal, spacing: 8, [picker, Make.spacer(), button])))
        panel.add(padded(wrapping("It arrives then exactly as if you pressed Send, as an update if a turn is running. Provider Hub has to be running on your Mac to send it; otherwise it goes at its next launch.",
                                  Theme.font(11), Theme.secondaryInk)))
        let holder = FillView()
        holder.embed(panel)
        return holder
    }
    private var pending: ((Date) -> Void)?

    /// The panel's text column, 16 points in from each side.
    static let text: CGFloat = width - 32

    /// Each banked message, as many as fit 360 points; past that they scroll.
    private func list() -> NSView {
        let rows = Column(spacing: 2, insets: NSEdgeInsets(top: 0, left: 8, bottom: 8, right: 8))
        for item in items {
            let row = ScheduledRow(item, editable: editable.contains(item["id"].text), enabled: !working)
            row.onChange = { [weak self] in
                self?.show(changing: item["id"].text, from: Date(timeIntervalSince1970: item["due"].number ?? 0))
            }
            row.onSendNow = { [weak self] in self?.onSendNow?(item) }
            row.onEdit = { [weak self] in self?.onEdit?(item) }
            row.onCancel = { [weak self] in self?.onCancel?(item) }
            rows.add(row)
        }
        let document = FillView()
        document.embed(rows)
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.surface
        scroll.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        let natural = scroll.heightAnchor.constraint(equalTo: document.heightAnchor)
        natural.priority = .defaultHigh
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            natural,
            scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])
        return scroll
    }

    @objc private func goBack(_ sender: Any?) { show(changing: nil) }
    @objc private func dateChanged(_ sender: NSDatePicker) { commitButton?.isEnabled = !working && sender.dateValue > Date() }
    @objc private func commitDate(_ sender: Any?) {
        guard let picker, picker.dateValue > Date(), !working else { return }
        pending?(picker.dateValue)
    }
}

/// A row 8 points further in than its column, so the rows around it can
/// reach out to the column's edge (Big Sur clips what a view draws past itself).
private func padded(_ view: NSView, _ inset: CGFloat = 8) -> NSView {
    let holder = FillView()
    holder.embed(view, insets: NSEdgeInsets(top: 0, left: inset, bottom: 0, right: inset))
    return holder
}

/// A label that wraps at the schedule panel's text width.
private func wrapping(_ text: String, _ font: NSFont, _ color: NSColor, lines: Int = 0, selectable: Bool = false) -> NSTextField {
    let label = Make.label(text, font, color, lines: lines, selectable: selectable)
    label.preferredMaxLayoutWidth = SchedulePanel.text
    return label
}

/// A quick choice and the time it gives: "In 30 minutes · 21:04".
private final class ChoiceRow: NSButton {
    private let text: NSAttributedString
    private let perform: () -> Void
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(_ title: String, _ time: String, perform: @escaping () -> Void) {
        let text = NSMutableAttributedString(string: title, attributes: [.font: Theme.font(12), .foregroundColor: Theme.ink])
        text.append(NSAttributedString(string: " · " + time, attributes: [.font: Theme.font(12), .foregroundColor: Theme.secondaryInk]))
        self.text = text
        self.perform = perform
        super.init(frame: .zero)
        isBordered = false
        self.title = ""
        target = self
        action = #selector(choose(_:))
        setAccessibilityLabel(title + ", " + time)
        heightAnchor.constraint(equalToConstant: 26).isActive = true
    }
    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        if hovered || isHighlighted {
            Theme.ink.withAlphaComponent(isHighlighted ? 0.12 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
        }
        text.draw(at: NSPoint(x: 8, y: bounds.midY - text.size().height / 2))
    }
    @objc private func choose(_ sender: Any?) { perform() }
}

/// One banked message in the list: its time, the first two lines, why it is
/// waiting or failed, and what can be done with it.
private final class ScheduledRow: NSView {
    var onChange: (() -> Void)?
    var onSendNow: (() -> Void)?
    var onEdit: (() -> Void)?
    var onCancel: (() -> Void)?

    init(_ item: RemoteValue, editable: Bool, enabled: Bool) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let failed = item["state"].text == "failed"
        let time = NSMutableAttributedString(attributedString: InlineGlyph.symbol("clock", tint: .secondary, size: 10.5, beside: Theme.font(12, .semibold)))
        time.append(NSAttributedString(string: "  " + Scheduled.time(item), attributes: [.font: Theme.font(12, .semibold), .foregroundColor: Theme.ink]))
        if let state = Scheduled.state(item, size: 10.5) {
            time.append(NSAttributedString(string: "  ", attributes: [.font: Theme.font(12)]))
            time.append(state)
        }
        let head = NSTextField(labelWithAttributedString: time)
        head.translatesAutoresizingMaskIntoConstraints = false
        var top: [NSView] = [head, Make.spacer()]
        let files = item["attachments"].rows
        if !files.isEmpty {
            let count = NSMutableAttributedString(attributedString: InlineGlyph.symbol("paperclip", tint: .secondary, size: 10, beside: Theme.font(10.5)))
            count.append(NSAttributedString(string: " \(files.count)", attributes: [.font: Theme.font(10.5), .foregroundColor: Theme.secondaryInk]))
            let label = NSTextField(labelWithAttributedString: count)
            label.toolTip = files.map { $0["name"].text }.joined(separator: ", ")
            label.setAccessibilityLabel(label.toolTip)
            top.append(label)
        }
        let column = Column(spacing: 5, insets: NSEdgeInsets(top: 8, left: 2, bottom: 8, right: 2))
        column.add(padded(Make.stack(.horizontal, spacing: 6, top), 6))
        column.add(padded(wrapping(item["text"].text.isEmpty ? Scheduled.firstLine(item) : item["text"].text, Theme.font(12), Theme.ink, lines: 2), 6))
        if !item["reason"].text.isEmpty {
            column.add(padded(wrapping(item["reason"].text, Theme.font(11), failed ? Theme.failure : Theme.secondaryInk), 6))
        }
        var actions: [NSView] = [action("Change time", #selector(change(_:)), enabled), action(failed ? "Retry now" : "Send now", #selector(sendNow(_:)), enabled)]
        if editable {
            let edit = action("Edit", #selector(edit(_:)), enabled)
            edit.toolTip = "Cancel it and put it back in the composer"
            actions.append(edit)
        }
        let cancel = action("Cancel", #selector(cancel(_:)), enabled)
        cancel.toolTip = "Cancel this scheduled message"
        actions += [Make.spacer(), cancel]
        let row = Make.stack(.horizontal, spacing: 2, actions)
        column.add(row)
        column.setCustomSpacing(3, after: column.arrangedSubviews[column.arrangedSubviews.count - 2])
        embed(column)
        setAccessibilityElement(false)
        setAccessibilityLabel("Scheduled for " + Scheduled.time(item))
    }
    required init?(coder: NSCoder) { nil }

    private func action(_ title: String, _ selector: Selector, _ enabled: Bool) -> TextButton {
        let button = TextButton(title, inset: 6, target: self, action: selector)
        button.font = Theme.font(11, .medium)
        button.isEnabled = enabled
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    @objc private func change(_ sender: Any?) { onChange?() }
    @objc private func sendNow(_ sender: Any?) { onSendNow?() }
    @objc private func edit(_ sender: Any?) { onEdit?() }
    @objc private func cancel(_ sender: Any?) { onCancel?() }
}
