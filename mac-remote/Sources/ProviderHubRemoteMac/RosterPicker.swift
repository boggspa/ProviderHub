import AppKit
import ProviderHubRemoteCore

/// The roster picker in the composer chip's popover, as ChatSharedRosterPicker
/// draws it on the Mac and iOS. A solo chat shows only the model browser: a
/// choice applies at once (`onApplySolo`) without closing, and the footer
/// offers borderless `+ Team` (and `Restore · N` for a Team saved but off).
/// A Team adds a header: a sideways-scrolling strip of seats with `+` and `⋯`
/// pinned to its end, then the selected seat's Name field and the control that
/// takes it off; one button commits the whole roster. `⋯` holds run settings
/// (a second page), Team presets and turning the Team off. The roster's rules
/// are ChatRoster's, shared with the other two; this draws them.
final class RosterPicker: NSViewController, NSTextFieldDelegate {
    var onCommit: ((ChatRosterCommit) -> Void)?
    /// When set, a solo model, account, effort or speed choice applies at once
    /// and the picker stays open; nil keeps the one button for a solo chat too.
    var onApplySolo: ((_ choice: String, _ effort: String, _ speed: String) -> Void)?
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
    /// What the roster means now, before the footer words it.
    private var statusText = ""
    private var statusWarning = false

    private let root = PickerRoot()
    // The Team header.
    private let stripScroll = PaneScrollView(), strip = FillView()
    private let stripFade = CAGradientLayer()
    private var chips: [SeatChip] = []
    private lazy var add = GlyphButton("plus", size: 12.5, weight: .semibold, side: 28, label: "Add a member", target: self, action: #selector(addSeat(_:)))
    private lazy var more = GlyphButton("ellipsis", size: 13, side: 28, label: "Team options", target: self, action: #selector(showOptions(_:)))
    private let nameLabel = Make.label("Name", Theme.font(11.5, .medium), Theme.secondaryInk)
    private let nameWell = FieldWell()
    private let name = NSTextField()
    private lazy var remove = GlyphButton("minus.circle", size: 14, weight: .regular, side: 28, label: "Remove member", target: self, action: #selector(removeSeat(_:)))
    private let topRule = RuleView(), footRule = RuleView()
    let browser = ModelBrowser()
    private let page = RunSettingsPage()
    // The footer.
    private let status = Make.label("", Theme.font(11), Theme.secondaryInk, lines: 2)
    private let dot = StatusDot()
    private lazy var restore = TextButton("", target: self, action: #selector(restoreTeam(_:)))
    private lazy var startTeam = TextButton("+ Team", symbol: "person.2.fill", inset: 6, target: self, action: #selector(addSeat(_:)))
    private let spinner = SpinnerView()
    private lazy var commitButton = PillButton("Use model", height: 22, target: self, action: #selector(commit(_:)))
    private var promptField: NSTextField?
    private var promptSave: NSButton?

    private static let stripHeight: CGFloat = 47, nameHeight: CGFloat = 37, footerHeight: CGFloat = 46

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
        stripScroll.wantsLayer = true
        // Three or more seats fade out at the strip's end, so a hidden seat reads as more to scroll to.
        stripFade.startPoint = CGPoint(x: 0, y: 0.5)
        stripFade.endPoint = CGPoint(x: 1, y: 0.5)
        stripFade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        add.toolTip = "Add a member"
        more.toolTip = "Run settings, presets, Team off"
        restore.toolTip = "Bring back the Team saved with this chat"
        startTeam.toolTip = "Add a member to start a Team"
        startTeam.strong = true
        startTeam.setAccessibilityLabel("Add a member")
        name.isBordered = false
        name.drawsBackground = false
        name.focusRingType = .none
        name.font = Theme.font(12.5, .semibold)
        name.textColor = Theme.ink
        name.placeholderString = "Member name"
        name.setAccessibilityLabel("Member name")
        name.cell?.isScrollable = true
        name.cell?.wraps = false
        name.delegate = self
        nameWell.addSubview(name)
        name.translatesAutoresizingMaskIntoConstraints = true
        remove.toolTip = "Remove from the Team"
        browser.editsSpeed = true
        browser.onChange = { [weak self] in self?.edit($0) }
        browser.onRefresh = { [weak self] in self?.onRefresh?() }
        browser.onCommit = { [weak self] in self?.returnPressed() }
        browser.onEscape = { [weak self] in self?.onClose?() }
        page.onBack = { [weak self] in self?.showSettings(false) }
        page.onChange = { [weak self] run in self?.run = run; self?.refresh() }
        status.alignment = .left
        commitButton.keyEquivalent = "\r"
        for view in [stripScroll, add, more, nameLabel, nameWell, remove, topRule, browser, page, footRule,
                     status, dot, restore, startTeam, spinner, commitButton] as [NSView] {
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
    /// A solo chat whose choices apply as they are made, with no button.
    private var instantSolo: Bool { onApplySolo != nil && !team && commitTitle == nil }
    /// The seat strip and Name row: a Team, a board Team's one seat (still a
    /// member, with a name), or a sheet that drafts a Team.
    private var showsTeamHeader: Bool { seats.count > 1 || roster.board || commitTitle != nil }
    private var canAdd: Bool { seats.count < ChatRoster.maxSeats && choices.contains(where: \.supportsTools) }
    private var problem: String? { ChatRoster.problem(seats, run: run, team: team, choices: choices) }
    private var blocked: Bool { ChatRoster.isBlocked(seats, roster: roster) }
    private var request: ChatRosterCommit { ChatRoster.request(seats, selected: selected, run: run, roster: roster) }
    private var browsed: [CompanionPickerChoice] { team ? choices.filter(\.supportsTools) : choices }
    private var accent: NSColor { choices.first { $0.id == seat?.choice }?.presentation(models: models).accent ?? Theme.approvalManual }

    private func refresh() {
        guard isViewLoaded else { return }
        rebuildStrip()
        if let seat {
            if name.currentEditor() == nil, name.stringValue != seat.name { name.stringValue = seat.name }
            remove.setAccessibilityLabel("Remove " + seat.name)
        }
        remove.isEnabled = seats.count > 1
        remove.alphaValue = seats.count > 1 ? 1 : 0.3
        browser.note = team ? "Tool-ready" : ""
        browser.update(choices: browsed, models: models, selection: PickerSelection(choice: seat?.choice ?? "", effort: seat?.effort ?? "", speed: seat?.speed ?? ""),
                       refreshable: !disabled)
        page.show(run)
        let state = ChatRoster.status(problem: problem, blocked: blocked, refusal: committed == request ? notice : "", roster: roster)
        statusText = state.text
        statusWarning = state.warning
        // Quiet words while nothing is wrong: what the Team is, or that a solo choice applies at once.
        let summary = !state.warning && !roster.working && team && !seats.isEmpty && !instantSolo
        if instantSolo {
            status.stringValue = state.warning || roster.working ? state.text : "Instant apply · " + state.text
        } else {
            status.stringValue = summary ? ChatRoster.teamSummary(seats: seats.count, run: run) : state.text
        }
        status.textColor = state.warning ? Theme.failure : Theme.secondaryInk
        status.toolTip = state.text
        dot.isHidden = !summary
        dot.color = accent
        restore.isHidden = !(instantSolo && roster.stored.count > 1)
        restore.title = "Restore · \(roster.stored.count)"
        restore.setAccessibilityLabel("Restore Team · \(roster.stored.count)")
        startTeam.isHidden = !(instantSolo && canAdd)
        commitButton.isHidden = instantSolo
        commitButton.title = commitTitle ?? ChatRoster.commitTitle(seats, roster: roster)
        commitButton.tint = accent
        commitButton.isEnabled = !disabled && problem == nil && !blocked && !pending
        spinner.isSpinning = pending
        spinner.isHidden = !pending
        spinner.setAccessibilityLabel("Saving")
        root.needsLayout = true
    }

    /// The selected seat takes what the browser chose: the model first, so a
    /// seat still named after its model is renamed, then the effort and speed.
    /// A solo chat that applies at once sends the choice straight away.
    private func edit(_ next: PickerSelection) {
        guard let seat else { return }
        if next.choice != seat.choice { ChatRoster.edit(&seats, seat: selected, \.choice, to: next.choice, choices: choices) }
        if next.effort != seat.effort { ChatRoster.edit(&seats, seat: selected, \.effort, to: next.effort, choices: choices) }
        if next.speed != seat.speed { ChatRoster.edit(&seats, seat: selected, \.speed, to: next.speed, choices: choices) }
        refresh()
        guard instantSolo, !disabled, problem == nil, !blocked, let now = self.seat,
              (now.choice, now.effort, now.speed) != (seat.choice, seat.effort, seat.speed) else { return }
        onApplySolo?(now.choice, now.effort, now.speed)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === promptField { promptSave?.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty; return }
        guard field === name else { return }
        ChatRoster.edit(&seats, seat: selected, \.name, to: field.stringValue, choices: choices)
        refresh()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === name else { return false }
        if selector == #selector(NSResponder.cancelOperation(_:)) { onClose?(); return true }
        if selector == #selector(NSResponder.insertNewline(_:)) { returnPressed(); return true }
        return false
    }

    /// Return commits the roster; a solo choice is already applied, so it closes.
    private func returnPressed() {
        if instantSolo { onClose?() } else { commit(nil) }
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
        root.layoutSubtreeIfNeeded()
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
        guard !commitButton.isHidden, commitButton.isEnabled else { return }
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
    }

    // MARK: Layout

    private func place() {
        let width = root.bounds.width, height = root.bounds.height
        let onPage = settings
        let header = showsTeamHeader && !onPage

        // The footer: what the roster means on the left; the one button, or
        // for a solo chat `Restore · N` and `+ Team`, on the right.
        let footer = Self.footerHeight
        let mid = height - footer / 2
        footRule.frame = NSRect(x: 0, y: height - footer - 1, width: width, height: 1)
        var right = width - 14
        if !commitButton.isHidden {
            let button = commitButton.intrinsicContentSize
            commitButton.frame = NSRect(x: right - button.width, y: mid - button.height / 2, width: button.width, height: button.height)
            right = commitButton.frame.minX - 8
        }
        if !spinner.isHidden {
            spinner.frame = NSRect(x: right - 12, y: mid - 6, width: 12, height: 12)
            right = spinner.frame.minX - 8
        }
        for button in [startTeam, restore] where !button.isHidden {
            let size = button.intrinsicContentSize
            button.frame = NSRect(x: right - size.width, y: mid - size.height / 2, width: size.width, height: size.height)
            right = button.frame.minX - 4
        }
        var left: CGFloat = 14
        if !dot.isHidden {
            dot.frame = NSRect(x: left, y: mid - 3, width: 6, height: 6)
            left += 6 + 7
        }
        let statusWidth = max(40, right - 8 - left)
        let statusHeight = min(30, ceil(status.sizeThatFits(NSSize(width: statusWidth, height: 40)).height))
        status.frame = NSRect(x: left, y: mid - statusHeight / 2, width: statusWidth, height: statusHeight)
        let bottom = footRule.frame.minY

        page.isHidden = !onPage
        browser.isHidden = onPage
        for view in [stripScroll, add, more, nameLabel, nameWell, remove, topRule] as [NSView] { view.isHidden = !header }
        add.isHidden = !header || !canAdd
        if onPage {
            page.frame = NSRect(x: 0, y: 0, width: width, height: bottom)
            return
        }
        var y: CGFloat = 0
        if header {
            // The strip: chips scroll sideways; `+` and `⋯` stay at its end.
            let row: CGFloat = 10
            more.frame = NSRect(x: width - 10 - 28, y: row + 1, width: 28, height: 28)
            var stripRight = more.frame.minX - 4
            if !add.isHidden {
                add.frame = NSRect(x: stripRight - 28, y: row + 1, width: 28, height: 28)
                stripRight = add.frame.minX - 4
            }
            stripScroll.frame = NSRect(x: 10, y: row, width: max(0, stripRight - 10), height: 30)
            var x: CGFloat = 2
            for chip in chips {
                let chipWidth = chip.intrinsicContentSize.width
                chip.frame = NSRect(x: x, y: 0, width: chipWidth, height: 30)
                x += chipWidth + 6
            }
            let fades = seats.count >= 3
            strip.frame = NSRect(x: 0, y: 0, width: max(stripScroll.frame.width, x - 6 + (fades ? 14 : 2)), height: 30)
            let visible = stripScroll.frame.width
            if fades, visible > 18 {
                stripFade.frame = CGRect(x: 0, y: 0, width: visible, height: 30)
                stripFade.locations = [0, NSNumber(value: Double((visible - 18) / visible)), 1]
                stripScroll.layer?.mask = stripFade
            } else {
                stripScroll.layer?.mask = nil
            }
            y = Self.stripHeight
            // The selected seat's name, and the control that takes it off.
            let labelWidth = Make.fitWidth(nameLabel)
            nameLabel.frame = NSRect(x: 12, y: y + (28 - 15) / 2, width: labelWidth, height: 15)
            remove.frame = NSRect(x: width - 12 - 28, y: y, width: 28, height: 28)
            nameWell.frame = NSRect(x: nameLabel.frame.maxX + 8, y: y, width: max(60, remove.frame.minX - 8 - nameLabel.frame.maxX - 8), height: 28)
            let fieldHeight = ceil(name.intrinsicContentSize.height)
            name.frame = NSRect(x: 8, y: (28 - fieldHeight) / 2, width: nameWell.bounds.width - 16, height: fieldHeight)
            y += Self.nameHeight
            topRule.frame = NSRect(x: 0, y: y, width: width, height: 1)
            y += 1
        }
        browser.frame = NSRect(x: 0, y: y, width: width, height: max(0, bottom - y))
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
        (seats, selected, statusText, statusWarning, commitButton.title, commitButton.isEnabled, settings)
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

/// One seat in the strip: its model's mark and the member's name, washed and
/// outlined in its accent while selected, a quiet fill otherwise.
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
        return NSAttributedString(string: text, attributes: [.font: Theme.font(12, current ? .semibold : .medium),
                                                              .foregroundColor: current ? Theme.ink : Theme.secondaryInk, .paragraphStyle: style])
    }
    override var intrinsicContentSize: NSSize {
        let width = NSAttributedString(string: text, attributes: [.font: Theme.font(12, .semibold)]).size().width
        return NSSize(width: 10 + 14 + 6 + min(160, ceil(width)) + 10, height: 30)
    }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let accent = presentation?.accent ?? Theme.secondaryInk
        let inset: CGFloat = current ? 0.5 : 0.25
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: 8, yRadius: 8)
        (current ? accent.withAlphaComponent(dark ? 0.22 : 0.14) : Theme.ink.withAlphaComponent(dark ? 0.06 : 0.05)).setFill()
        shape.fill()
        (current ? accent.withAlphaComponent(dark ? 0.58 : 0.45) : Theme.ink.withAlphaComponent(dark ? 0.08 : 0.07)).setStroke()
        shape.lineWidth = current ? 1 : 0.5
        shape.stroke()
        let mark = NSRect(x: 10, y: bounds.midY - 7, width: 14, height: 14)
        if let presentation { ProviderMark.draw(presentation, in: mark) } else {
            let unknown = Symbols.tinted("questionmark.circle", size: 12, color: Theme.secondaryInk)
            unknown.draw(in: NSRect(x: mark.midX - unknown.size.width / 2, y: mark.midY - unknown.size.height / 2, width: unknown.size.width, height: unknown.size.height),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let string = label
        let height = ceil(string.size().height)
        string.draw(with: NSRect(x: 10 + 14 + 6, y: bounds.midY - height / 2, width: bounds.width - 10 - 14 - 6 - 10, height: height),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// The Name field's well: a quiet rounded fill with a hairline, as the
/// SwiftUI picker's plain field draws it.
private final class FieldWell: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 7, yRadius: 7)
        Theme.ink.withAlphaComponent(dark ? 0.07 : 0.06).setFill()
        shape.fill()
        Theme.ink.withAlphaComponent(dark ? 0.10 : 0.08).setStroke()
        shape.lineWidth = 0.5
        shape.stroke()
    }
}

/// The Team summary's dot, in the selected seat's accent.
private final class StatusDot: NSView {
    var color: NSColor = Theme.secondaryInk { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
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
    /// Words that start something (the picker's `+ Team`) read in near-full ink.
    var strong = false { didSet { needsDisplay = true } }
    private var ink: NSColor { strong ? Theme.ink.withAlphaComponent(isEnabled ? 0.88 : 0.3) : Theme.secondaryInk.withAlphaComponent(isEnabled ? 0.6 : 0.25) }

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
                                                       .foregroundColor: ink])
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
            let image = Symbols.tinted(symbol, size: 11, weight: .semibold, color: strong ? Theme.ink.withAlphaComponent(0.88) : Theme.secondaryInk)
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
