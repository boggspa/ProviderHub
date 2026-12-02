import AppKit
import ProviderHubRemoteCore

/// The roster picker in the composer chip's popover, as ChatSharedRosterPicker
/// draws it on the Mac and iOS: a strip of seats, the selected seat's name and
/// responsibility while there are two or more, then the model browser for
/// that seat and one button for the whole roster. A `⋯` menu holds run
/// settings (a second page), Team presets and turning the Team off. The
/// roster's rules are ChatRoster's, shared with the other two; this draws them.
final class RosterPicker: NSViewController, NSTextFieldDelegate {
    var onCommit: ((ChatRosterCommit) -> Void)?
    var onRefresh: (() -> Void)?
    var onClose: (() -> Void)?
    /// A modal prompt is up: the popover must not close under it.
    var onModal: ((Bool) -> Void)?
    /// The button's word when the picker serves a sheet of its own (New
    /// Team's "Create Team"); nil uses the roster's own.
    var commitTitle: String?

    static let size = NSSize(width: 540, height: 592)

    private var choices: [CompanionPickerChoice] = []
    private var models: [RemoteValue] = []
    private var roster: ChatRosterState
    /// Nothing can be committed now: not connected, or the chat is changing.
    private var disabled = false
    /// A Team commit is on its way; `notice` is the Mac's refusal of the last one.
    private var pending = false
    private var notice = ""
    private var seats: [ChatRosterSeat]
    private var selected: String
    private var run: ChatRosterRun
    /// The last commit, so the Mac's answer shows only while it still describes what is drafted.
    private var committed: ChatRosterCommit?
    private var settings = false
    private let presetDefaults: UserDefaults
    private var presets: [ChatTeamPreset]

    private let root = PickerRoot()
    private let stripScroll = PaneScrollView(), strip = FillView()
    private var chips: [SeatChip] = []
    private lazy var add = GlyphButton("plus", size: 12, side: 30, label: "Add a member", target: self, action: #selector(addSeat(_:)))
    private lazy var restore = TextButton("", target: self, action: #selector(restoreTeam(_:)))
    private lazy var more = GlyphButton("ellipsis", size: 13, side: 30, label: "Team options", target: self, action: #selector(showOptions(_:)))
    private let name = NSTextField()
    private let responsibility = NSTextField()
    private lazy var remove = GlyphButton("minus.circle", size: 13, weight: .regular, side: 28, label: "Remove member", target: self, action: #selector(removeSeat(_:)))
    private let topRule = RuleView(), footRule = RuleView()
    let browser = ModelBrowser()
    private let page = RunSettingsPage()
    private let status = Make.label("", Theme.font(10.5), Theme.secondaryInk, lines: 2)
    private let spinner = SpinnerView()
    private lazy var commitButton = PillButton("Use model", height: 22, target: self, action: #selector(commit(_:)))
    private var promptField: NSTextField?
    private var promptSave: NSButton?

    init(roster: ChatRosterState, presets: UserDefaults = .standard) {
        self.roster = roster
        seats = roster.seats
        selected = roster.seats.first?.id ?? ""
        run = roster.run
        presetDefaults = presets
        self.presets = ChatTeamPresets.load(from: presets)
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = Self.size
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        root.frame = NSRect(origin: .zero, size: Self.size)
        root.onLayout = { [weak self] in self?.place() }
        stripScroll.documentView = strip
        stripScroll.hasHorizontalScroller = false
        stripScroll.hasVerticalScroller = false
        stripScroll.borderType = .noBorder
        stripScroll.horizontalScrollElasticity = .none
        add.translatesAutoresizingMaskIntoConstraints = true
        strip.addSubview(add)
        strip.addSubview(restore)
        add.toolTip = "Add a member"
        restore.toolTip = "Bring back the Team saved with this chat"
        more.toolTip = "Run settings, presets, Team off"
        for field in [name, responsibility] {
            // The Mac's .roundedBorder fields: AppKit's standard bezel.
            field.bezelStyle = .squareBezel
            field.font = Theme.font(12)
            field.delegate = self
        }
        name.placeholderString = "Name"
        name.setAccessibilityLabel("Member name")
        name.cell?.isScrollable = true
        responsibility.placeholderString = "Responsibility (optional)"
        responsibility.setAccessibilityLabel("Responsibility")
        responsibility.cell?.wraps = true
        responsibility.cell?.isScrollable = false
        responsibility.usesSingleLineMode = false
        remove.toolTip = "Remove from the Team"
        browser.editsSpeed = true
        browser.onChange = { [weak self] in self?.edit($0) }
        browser.onRefresh = { [weak self] in self?.onRefresh?() }
        browser.onCommit = { [weak self] in self?.commit(nil) }
        browser.onEscape = { [weak self] in self?.onClose?() }
        page.onBack = { [weak self] in self?.showSettings(false) }
        page.onChange = { [weak self] run in self?.run = run; self?.refresh() }
        status.alignment = .left
        commitButton.keyEquivalent = "\r"
        for view in [stripScroll, more, name, responsibility, remove, topRule, browser, page, footRule, status, spinner, commitButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            root.addSubview(view)
        }
        view = root
        refresh()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(browser.searchField)
    }

    /// The Mac's side of the picker, on every refresh while it is open.
    func update(choices: [CompanionPickerChoice], models: [RemoteValue], roster: ChatRosterState, disabled: Bool, pending: Bool, notice: String) {
        self.choices = choices
        self.models = models
        self.roster = roster
        self.disabled = disabled
        self.pending = pending
        self.notice = notice
        if isViewLoaded { refresh() }
    }

    // MARK: The draft

    private var seat: ChatRosterSeat? { seats.first { $0.id == selected } }
    private var team: Bool { ChatRoster.isTeam(seats, roster: roster) }
    private var problem: String? { ChatRoster.problem(seats, run: run, team: team, choices: choices) }
    private var blocked: Bool { ChatRoster.isBlocked(seats, roster: roster) }
    private var request: ChatRosterCommit { ChatRoster.request(seats, selected: selected, run: run, roster: roster) }
    private var browsed: [CompanionPickerChoice] { team ? choices.filter(\.supportsTools) : choices }

    private func refresh() {
        guard isViewLoaded else { return }
        rebuildStrip()
        if let seat {
            if name.currentEditor() == nil, name.stringValue != seat.name { name.stringValue = seat.name }
            if responsibility.currentEditor() == nil, responsibility.stringValue != seat.responsibility { responsibility.stringValue = seat.responsibility }
            remove.setAccessibilityLabel("Remove " + seat.name)
        }
        browser.update(choices: browsed, models: models, selection: PickerSelection(choice: seat?.choice ?? "", effort: seat?.effort ?? "", speed: seat?.speed ?? ""),
                       refreshable: !disabled)
        page.show(run)
        let state = ChatRoster.status(problem: problem, blocked: blocked, refusal: committed == request ? notice : "", roster: roster)
        status.stringValue = state.text
        status.textColor = state.warning ? Theme.failure : Theme.secondaryInk
        status.toolTip = state.text
        commitButton.title = commitTitle ?? ChatRoster.commitTitle(seats, roster: roster)
        commitButton.tint = choices.first { $0.id == seat?.choice }?.presentation(models: models).accent ?? Theme.approvalManual
        commitButton.isEnabled = !disabled && problem == nil && !blocked && !pending
        spinner.isSpinning = pending
        spinner.isHidden = !pending
        spinner.setAccessibilityLabel("Saving")
        root.needsLayout = true
    }

    /// The selected seat takes what the browser chose: the model first, so a
    /// seat still named after its model is renamed, then the effort and speed.
    private func edit(_ next: PickerSelection) {
        guard let seat else { return }
        if next.choice != seat.choice { ChatRoster.edit(&seats, seat: selected, \.choice, to: next.choice, choices: choices) }
        if next.effort != seat.effort { ChatRoster.edit(&seats, seat: selected, \.effort, to: next.effort, choices: choices) }
        if next.speed != seat.speed { ChatRoster.edit(&seats, seat: selected, \.speed, to: next.speed, choices: choices) }
        refresh()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === promptField { promptSave?.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty; return }
        let key: WritableKeyPath<ChatRosterSeat, String> = field === name ? \.name : \.responsibility
        ChatRoster.edit(&seats, seat: selected, key, to: field.stringValue, choices: choices)
        refresh()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === name || control === responsibility else { return false }
        if selector == #selector(NSResponder.cancelOperation(_:)) { onClose?(); return true }
        if selector == #selector(NSResponder.insertNewline(_:)) { commit(nil); return true }
        return false
    }

    @objc private func chooseSeat(_ sender: SeatChip) {
        view.window?.makeFirstResponder(browser.searchField)
        selected = sender.seat
        refresh()
    }

    /// A new seat starts on the selected seat's model where it can use tools.
    @objc private func addSeat(_ sender: Any?) {
        guard let added = ChatRoster.newSeat(after: seat, taken: seats.map(\.name), choices: choices) else { return }
        seats.append(added)
        selected = added.id
        refresh()
        if let chip = chips.last { strip.scrollToVisible(chip.frame.insetBy(dx: -30, dy: 0)) }
    }

    @objc private func removeSeat(_ sender: Any?) {
        guard seats.count > 1, let index = seats.firstIndex(where: { $0.id == selected }) else { return }
        view.window?.makeFirstResponder(browser.searchField)
        seats.remove(at: index)
        selected = seats[min(index, seats.count - 1)].id
        refresh()
    }

    @objc private func restoreTeam(_ sender: Any?) {
        seats = roster.stored
        selected = seats.first?.id ?? ""
        refresh()
    }

    @objc private func commit(_ sender: Any?) {
        guard commitButton.isEnabled else { return }
        send(request)
    }

    private func send(_ request: ChatRosterCommit) {
        committed = request
        onCommit?(request)
    }

    /// Escape goes back from the run settings, and otherwise closes.
    override func cancelOperation(_ sender: Any?) {
        if settings { showSettings(false) } else { onClose?() }
    }

    // MARK: The strip

    private func rebuildStrip() {
        // A seat's chip is drawn again when its model, name or row changes;
        // the catalogue can arrive after the picker opens.
        func identity(_ seat: ChatRosterSeat) -> String {
            [seat.id, seat.name, seat.choice, choices.first { $0.id == seat.choice }?.label ?? "", String(seats.count > 1)].joined(separator: "|")
        }
        let identities = seats.map(identity)
        if chips.map(\.identity) != identities {
            chips.forEach { $0.removeFromSuperview() }
            chips = seats.map { seat in
                let row = choices.first { $0.id == seat.choice }
                let title = seats.count > 1 ? seat.name : row?.label ?? seat.name
                let chip = SeatChip(seat: seat.id, identity: identity(seat), title: title.isEmpty ? "Unnamed" : title,
                                    presentation: row?.presentation(models: models), target: self, action: #selector(chooseSeat(_:)))
                chip.setAccessibilityLabel(seats.count > 1 ? seat.name + ", " + (row?.label ?? "no model") : row?.label ?? "No model")
                strip.addSubview(chip)
                return chip
            }
        }
        for chip in chips { chip.current = chip.seat == selected }
        add.isHidden = !(seats.count < ChatRoster.maxSeats && choices.contains(where: \.supportsTools))
        restore.isHidden = !(seats.count == 1 && roster.stored.count > 1)
        restore.title = "Restore Team · \(roster.stored.count)"
    }

    // MARK: Layout

    private var fieldsHeight: CGFloat {
        guard seats.count > 1 else { return 0 }
        let width = max(80, root.bounds.width - 16 - 28 - 150 - 28 - 16)
        let one = ceil(name.intrinsicContentSize.height)
        let wrapped = responsibility.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 1000)).height ?? one
        return min(max(one, ceil(wrapped)), one + 2 * 15)
    }

    private func place() {
        let width = root.bounds.width, height = root.bounds.height
        let inner = width - 16
        // The footer: what the roster means on the left, the one button on the right.
        let button = commitButton.intrinsicContentSize
        let footer: CGFloat = 46
        commitButton.frame = NSRect(x: width - 8 - 14 - button.width, y: height - 8 - footer / 2 - button.height / 2, width: button.width, height: button.height)
        spinner.frame = NSRect(x: commitButton.frame.minX - 8 - 12, y: commitButton.frame.midY - 6, width: 12, height: 12)
        let statusWidth = (pending ? spinner.frame.minX : commitButton.frame.minX) - 8 - 22
        let statusHeight = min(30, ceil(status.sizeThatFits(NSSize(width: statusWidth, height: 40)).height))
        status.frame = NSRect(x: 22, y: height - 8 - footer / 2 - statusHeight / 2, width: statusWidth, height: statusHeight)
        footRule.frame = NSRect(x: 8, y: height - 8 - footer - 1, width: inner, height: 1)
        let bottom = footRule.frame.minY

        let onPage = settings
        page.isHidden = !onPage
        for view in [stripScroll, name, responsibility, remove, topRule, browser] as [NSView] { view.isHidden = onPage }
        // `⋯` is the Team's: run settings, presets and Team off.
        more.isHidden = onPage || seats.count <= 1
        if onPage {
            page.frame = NSRect(x: 8, y: 8, width: inner, height: bottom - 8)
            return
        }
        // The strip: the chips scroll sideways; `⋯` stays at its end.
        var y: CGFloat = 8
        more.frame = NSRect(x: width - 8 - 6 - 30, y: y + 6, width: 30, height: 30)
        let stripRight = more.isHidden ? width - 8 - 6 : more.frame.minX - 2
        stripScroll.frame = NSRect(x: 8, y: y + 6, width: stripRight - 8, height: 30)
        var x: CGFloat = 6
        for chip in chips {
            let chipWidth = chip.intrinsicContentSize.width
            chip.frame = NSRect(x: x, y: 0, width: chipWidth, height: 30)
            x += chipWidth + 4
        }
        if !add.isHidden { add.frame = NSRect(x: x, y: 0, width: 30, height: 30); x += 30 + 4 }
        if !restore.isHidden { restore.frame = NSRect(x: x, y: 0, width: restore.intrinsicContentSize.width, height: 30); x += restore.frame.width + 4 }
        strip.frame = NSRect(x: 0, y: 0, width: max(stripScroll.frame.width, x + 2), height: 30)
        y += 42
        let fields = fieldsHeight
        name.isHidden = fields == 0
        responsibility.isHidden = fields == 0
        remove.isHidden = fields == 0
        if fields > 0 {
            let one = ceil(name.intrinsicContentSize.height)
            name.frame = NSRect(x: 8 + 14, y: y, width: 150, height: one)
            remove.frame = NSRect(x: width - 8 - 14 - 28, y: y + (one - 28) / 2, width: 28, height: 28)
            responsibility.frame = NSRect(x: name.frame.maxX + 8, y: y, width: remove.frame.minX - 8 - name.frame.maxX - 8, height: fields)
            y += fields + 10
        }
        topRule.frame = NSRect(x: 8, y: y, width: inner, height: 1)
        browser.frame = NSRect(x: 8, y: y + 1, width: inner, height: max(0, bottom - y - 1))
    }

    // MARK: Options, run settings and presets

    @objc private func showOptions(_ sender: NSButton) {
        let menu = optionsMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    /// Run settings, the presets kept on this Mac, and turning the Team off.
    func optionsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item("Run settings…", #selector(openSettings(_:))))
        let presetsItem = NSMenuItem(title: "Team presets", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let save = item("Save as preset…", #selector(savePreset(_:)))
        save.isEnabled = problem == nil
        submenu.addItem(save)
        if !presets.isEmpty {
            submenu.addItem(.separator())
            for preset in presets { submenu.addItem(item(preset.name, #selector(applyPreset(_:)), preset.id)) }
            submenu.addItem(.separator())
            let delete = NSMenuItem(title: "Delete preset", action: nil, keyEquivalent: "")
            let deletions = NSMenu()
            deletions.autoenablesItems = false
            for preset in presets { deletions.addItem(item(preset.name, #selector(deletePreset(_:)), preset.id)) }
            delete.submenu = deletions
            submenu.addItem(delete)
        }
        presetsItem.submenu = submenu
        presetsItem.isEnabled = !roster.working
        menu.addItem(presetsItem)
        if roster.teamOn {
            menu.addItem(.separator())
            // Off keeps the roster, so it can be restored as it is.
            let off = item("Turn Team off", #selector(turnTeamOff(_:)))
            off.isEnabled = !(roster.working || disabled || problem != nil)
            menu.addItem(off)
        }
        menu.font = Theme.font(13)
        return menu
    }

    private func item(_ title: String, _ action: Selector, _ value: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = value
        return item
    }

    @objc private func openSettings(_ sender: Any?) { showSettings(true) }

    /// The run settings page, or back to the roster.
    func showSettings(_ on: Bool) {
        settings = on
        root.needsLayout = true
        view.window?.makeFirstResponder(on ? page : browser.searchField)
    }

    @objc private func turnTeamOff(_ sender: Any?) { send(.team(enabled: false, seats: seats, run: run)) }

    @objc private func applyPreset(_ sender: NSMenuItem) {
        guard let preset = presets.first(where: { $0.id == sender.representedObject as? String }) else { return }
        seats = preset.seats { choice in choices.first { $0.id == choice }?.label ?? "" }
        selected = seats.first?.id ?? ""
        run = preset.run
        refresh()
    }

    @objc private func deletePreset(_ sender: NSMenuItem) {
        presets.removeAll { $0.id == sender.representedObject as? String }
        ChatTeamPresets.store(presets, in: presetDefaults)
    }

    /// Asks for a name, as the Mac's picker does, and keeps the preset on this Mac.
    @objc private func savePreset(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Save Team Preset"
        alert.informativeText = "Save this roster and its run settings for quick reuse."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.placeholderString = "Preset name"
        field.delegate = self
        alert.accessoryView = field
        let save = alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        save.isEnabled = false
        promptField = field
        promptSave = save
        alert.window.initialFirstResponder = field
        onModal?(true)
        let response = alert.runModal()
        onModal?(false)
        promptField = nil
        promptSave = nil
        guard response == .alertFirstButtonReturn, let preset = ChatTeamPreset(name: field.stringValue, seats: seats, run: run) else { return }
        presets.append(preset)
        ChatTeamPresets.store(presets, in: presetDefaults)
    }

    /// The picker's own presets, for the tests.
    var savedPresets: [ChatTeamPreset] { presets }

    /// What the picker shows now, for the tests and the snapshots.
    var shown: (seats: [ChatRosterSeat], selected: String, status: String, warning: Bool, commit: String, enabled: Bool, settings: Bool) {
        (seats, selected, status.stringValue, status.textColor == Theme.failure, commitButton.title, commitButton.isEnabled, settings)
    }
}

/// The picker's root: the popover's glass, or one opaque fill, its children
/// placed by the controller.
private final class PickerRoot: FillView {
    var onLayout: (() -> Void)?
    init() {
        super.init(Theme.pane)
        GlassBackdrop(.popover).install(in: self)
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        onLayout?()
    }
}

/// One seat in the strip: its model's mark and the member's name (for a solo
/// chat, the model's), washed in its accent while selected, as the provider
/// rail marks its choice.
private final class SeatChip: NSButton {
    let seat: String
    let identity: String
    private let presentation: Presentation?
    private let text: String
    var current = false {
        didSet {
            guard current != oldValue else { return }
            setAccessibilityValue(current ? "Selected" : nil)
            needsDisplay = true
        }
    }

    init(seat: String, identity: String, title: String, presentation: Presentation?, target: AnyObject, action: Selector) {
        self.seat = seat
        self.identity = identity
        self.presentation = presentation
        text = title
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        self.title = ""
        translatesAutoresizingMaskIntoConstraints = true
    }
    required init?(coder: NSCoder) { nil }

    private var label: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: text, attributes: [.font: Theme.font(12, current ? .semibold : .regular),
                                                              .foregroundColor: current ? Theme.ink : Theme.secondaryInk, .paragraphStyle: style])
    }
    override var intrinsicContentSize: NSSize {
        let width = NSAttributedString(string: text, attributes: [.font: Theme.font(12, .semibold)]).size().width
        return NSSize(width: 9 + 14 + 6 + min(160, ceil(width)) + 9, height: 30)
    }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 7, yRadius: 7)
        if current {
            (presentation?.accent ?? Theme.secondaryInk).withAlphaComponent(0.16).setFill()
            shape.fill()
        } else {
            Theme.ink.withAlphaComponent(0.13).setStroke()
            shape.lineWidth = 0.5
            shape.stroke()
        }
        let mark = NSRect(x: 9, y: bounds.midY - 7, width: 14, height: 14)
        if let presentation { ProviderMark.draw(presentation, in: mark) } else {
            let unknown = Symbols.tinted("questionmark.circle", size: 12, color: Theme.secondaryInk)
            unknown.draw(in: NSRect(x: mark.midX - unknown.size.width / 2, y: mark.midY - unknown.size.height / 2, width: unknown.size.width, height: unknown.size.height),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let string = label
        let height = ceil(string.size().height)
        string.draw(with: NSRect(x: 9 + 14 + 6, y: bounds.midY - height / 2, width: bounds.width - 9 - 14 - 6 - 9, height: height),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// Words that act, in secondary ink with a wash under the pointer:
/// "Restore Team · 3" in the strip, "Roster" on the run settings page.
final class TextButton: NSButton {
    private let symbol: String?
    /// Space either side of the words; the wash fills it.
    private let inset: CGFloat
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(_ title: String, symbol: String? = nil, inset: CGFloat = 9, target: AnyObject?, action: Selector) {
        self.symbol = symbol
        self.inset = inset
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        font = Theme.font(12, .medium)
        translatesAutoresizingMaskIntoConstraints = true
    }
    required init?(coder: NSCoder) { nil }

    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    private var text: NSAttributedString {
        NSAttributedString(string: title, attributes: [.font: font ?? Theme.font(12, .medium),
                                                       .foregroundColor: Theme.secondaryInk.withAlphaComponent(isEnabled ? 0.6 : 0.25)])
    }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(text.size().width) + inset * 2 + symbolStep, height: font.map { $0.pointSize < 12 ? 22 : 26 } ?? 26)
    }
    /// The symbol and its gap: 14 points, more for a wide glyph such as a folder.
    private var symbolStep: CGFloat {
        guard let symbol else { return 0 }
        return max(14, ceil(Symbols.tinted(symbol, size: 11, weight: .semibold, color: Theme.secondaryInk).size.width) + 4)
    }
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
        if isEnabled, hovered || isHighlighted {
            Theme.ink.withAlphaComponent(isHighlighted ? 0.12 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
        }
        var x = inset
        if let symbol {
            let image = Symbols.tinted(symbol, size: 11, weight: .semibold, color: Theme.secondaryInk)
            image.draw(in: NSRect(x: x, y: bounds.midY - image.size.height / 2, width: image.size.width, height: image.size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += symbolStep
        }
        let string = text
        string.draw(at: NSPoint(x: x, y: bounds.midY - string.size().height / 2))
    }
}

/// A Team's run settings, the roster picker's second page, as
/// ChatRosterRunSettings words them, with the control that goes back.
private final class RunSettingsPage: FillView, NSTextFieldDelegate {
    var onBack: (() -> Void)?
    var onChange: ((ChatRosterRun) -> Void)?
    private var run = ChatRosterRun()
    private let scroll = PaneScrollView()
    private let column = Column(spacing: 12, insets: NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16))
    private lazy var back = TextButton("Roster", symbol: "chevron.left", target: self, action: #selector(goBack(_:)))
    private let mode = NSSegmentedControl(labels: ["Task", "One contribution"], trackingMode: .selectOne, target: nil, action: nil)
    private let modeNote = Make.label("", Theme.font(11), Theme.secondaryInk, lines: 0)
    private let minutes = NSTextField()
    private let tokens = NSTextField()
    private let context = NSPopUpButton(frame: .zero, pullsDown: false)
    private let processes = Make.label("", Theme.font(12), Theme.ink)
    private let stepper = NSStepper()

    init() {
        super.init(Theme.pane)
        back.setAccessibilityLabel("Back to the roster")
        mode.target = self
        mode.action = #selector(changeMode(_:))
        mode.setAccessibilityLabel("Work mode")
        // Two even halves, as the Mac's segmented picker draws them.
        mode.segmentDistribution = .fillEqually
        mode.widthAnchor.constraint(equalToConstant: 246).isActive = true
        for (field, label) in [(minutes, "Time limit in minutes"), (tokens, "Reported token limit")] {
            // The Mac's .roundedBorder fields: AppKit's standard bezel.
            field.bezelStyle = .squareBezel
            field.font = Theme.font(12)
            field.placeholderString = "No limit"
            field.delegate = self
            field.setAccessibilityLabel(label)
            field.translatesAutoresizingMaskIntoConstraints = false
        }
        context.target = self
        context.action = #selector(changeContext(_:))
        context.font = Theme.font(12)
        context.setAccessibilityLabel("Context per member")
        context.toolTip = "Uses the smaller of this ceiling and the model’s window; space is reserved for output and notes."
        stepper.minValue = Double(ChatRosterRun.processRange.lowerBound)
        stepper.maxValue = Double(ChatRosterRun.processRange.upperBound)
        stepper.increment = 1
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(changeProcesses(_:))
        stepper.setAccessibilityLabel("Background processes")
        stepper.toolTip = "Shared across this Team. Extra launches reserve capacity for active peers; 128 processes maximum across all chats."

        let heading = Make.label("Run settings", Theme.font(14, .semibold), Theme.ink)
        let footnote = Make.label("A new message or Resume starts a fresh run allowance; updates to active work keep it. Limits are checked between requests and actions, so work already running can go over. A token limit pauses if usage is unavailable. Spending limits are unavailable because providers do not report reliable charges.",
                                  Theme.font(10.5), Theme.secondaryInk, lines: 0)
        back.translatesAutoresizingMaskIntoConstraints = false
        mode.translatesAutoresizingMaskIntoConstraints = false
        context.translatesAutoresizingMaskIntoConstraints = false
        stepper.translatesAutoresizingMaskIntoConstraints = false
        column.add(back, fill: false)
        column.add(heading)
        column.add(mode, fill: false)
        column.add(modeNote)
        column.add(row("Time limit (minutes)", minutes))
        column.add(row("Reported token limit", tokens))
        column.add(row("Context per member", context, fills: false))
        column.add(Make.stack(.horizontal, spacing: 6, [processes, stepper, Make.spacer()]))
        column.add(footnote)
        column.setCustomSpacing(6, after: back)
        column.setCustomSpacing(8, after: mode)

        let document = FillView()
        document.addSubview(column)
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        embed(scroll)
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            column.topAnchor.constraint(equalTo: document.topAnchor),
            column.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            column.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { nil }

    /// It holds the keyboard while it shows, so Escape comes back to the roster.
    override var acceptsFirstResponder: Bool { true }
    override func cancelOperation(_ sender: Any?) { onBack?() }

    private func row(_ title: String, _ control: NSView, fills: Bool = true) -> NSView {
        let label = Make.label(title, Theme.font(12), Theme.ink)
        label.widthAnchor.constraint(equalToConstant: 150).isActive = true
        return Make.stack(.horizontal, spacing: 12, fills ? [label, control] : [label, control, Make.spacer()])
    }

    func show(_ next: ChatRosterRun) {
        run = next
        mode.selectedSegment = next.mode == "task" ? 0 : 1
        modeNote.stringValue = next.mode == "task" ? "Keep working through checkpoints until finished or stopped."
            : "One contribution per member; members can request another."
        if minutes.currentEditor() == nil, minutes.stringValue != next.minutes { minutes.stringValue = next.minutes }
        if tokens.currentEditor() == nil, tokens.stringValue != next.tokens { tokens.stringValue = next.tokens }
        let values = Array(Set(ChatRosterRun.contextPresets + [next.contextTokens])).sorted()
        if context.itemArray.compactMap({ $0.representedObject as? Int }) != values {
            context.removeAllItems()
            for value in values {
                context.addItem(withTitle: Theme.grouped(value) + " tokens")
                context.lastItem?.representedObject = value
            }
        }
        context.selectItem(at: values.firstIndex(of: next.contextTokens) ?? 0)
        processes.stringValue = "Background processes: \(next.processes)"
        stepper.integerValue = next.processes
    }

    private func change(_ edit: (inout ChatRosterRun) -> Void) {
        var next = run
        edit(&next)
        show(next)
        onChange?(next)
    }

    @objc private func goBack(_ sender: Any?) { onBack?() }
    @objc private func changeMode(_ sender: Any?) { change { $0.mode = mode.selectedSegment == 0 ? "task" : "contribution" } }
    @objc private func changeContext(_ sender: Any?) { change { $0.contextTokens = context.selectedItem?.representedObject as? Int ?? $0.contextTokens } }
    @objc private func changeProcesses(_ sender: Any?) { change { $0.processes = stepper.integerValue } }

    func controlTextDidChange(_ notification: Notification) {
        change { $0.minutes = minutes.stringValue; $0.tokens = tokens.stringValue }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        onBack?()
        return true
    }
}
