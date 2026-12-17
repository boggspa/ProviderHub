import AppKit
import ProviderHubRemoteCore

/// The roster picker in the composer chip's popover, as ChatSharedRosterPicker
/// draws it on the Mac and iOS. A solo chat shows only the model browser: a
/// choice applies at once (`onApplySolo`) without closing, and the footer
/// offers borderless `+ Team` (and `Restore · N` for a Team saved but off).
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
    private lazy var bookmarks = GlyphButton("bookmark", size: 13, side: 28, label: "Team presets", target: self, action: #selector(showPresets(_:)))
    private lazy var off = GlyphButton("power", size: 13, side: 28, label: "Turn Team off", target: self, action: #selector(confirmTeamOff(_:)))
    private lazy var more = GlyphButton("ellipsis", size: 13, side: 28, label: "Time and token limits", target: self, action: #selector(openSettings(_:)))
    private let structure = StructureSwitch()
    private let structureHint = Make.label("", Theme.font(11), Theme.secondaryInk)
    private let rank = RosterMenu(frame: .zero, pullsDown: false)
    private let mode = RosterMenu(frame: .zero, pullsDown: false)
    private let nameLabel = Make.label("Name", Theme.font(11.5, .medium), Theme.secondaryInk)
    private let nameWell = FieldWell()
    private let name = NSTextField()
    private lazy var remove = GlyphButton("minus.circle", size: 14, weight: .regular, side: 28, label: "Remove member", target: self, action: #selector(removeSeat(_:)))
    private let topRule = RuleView(), footRule = RuleView()
    let browser = ModelBrowser()
    private let contextRule = RuleView()
    private let contextLabel = Make.label("Context per member", Theme.font(12, .medium), Theme.ink)
    private let contextValue = Make.label("", Theme.font(12, .semibold), Theme.ink)
    private static let contextLabels = ChatRosterRun.contextPresets.map { $0 >= 1_000_000 ? "\($0 / 1_000_000)M" : "\($0 / 1_000)K" }
    private lazy var context = PickerSlider(.context, target: self, action: #selector(changeContext(_:)))
    private let page = BudgetPage()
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
        structure.target = self
        structure.action = #selector(changeStructure(_:))
        rank.autoenablesItems = false
        for option in ChatPanelRank.allCases {
            rank.addItem(withTitle: option.title)
            rank.lastItem?.image = Symbols.tinted(option.symbol, size: 9.5, weight: .semibold, color: Theme.secondaryInk)
        }
        rank.target = self
        rank.action = #selector(changeRank(_:))
        mode.addItems(withTitles: ["Task", "One contribution"])
        mode.target = self
        mode.action = #selector(changeMode(_:))
        mode.setAccessibilityLabel("Work mode")
        for menu in [rank, mode] { menu.isBordered = false; menu.font = Theme.font(11.5, .medium) }
        context.toolTip = "Uses the smaller of this ceiling and the model’s window; space is reserved for output and notes."
        contextValue.alignment = .right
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
        page.onChange = { [weak self] minutes, tokens in
            self?.run.minutes = minutes
            self?.run.tokens = tokens
            self?.refresh()
        }
        status.alignment = .left
        commitButton.keyEquivalent = "\r"
        for view in [stripScroll, add, bookmarks, off, more, structure, structureHint, rank, mode, nameLabel, nameWell, remove, topRule, browser,
                     contextRule, contextLabel, contextValue, context, page, footRule,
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
        // Options can arrive separately from the Team. Pick up its saved
        // structure when support first becomes known, keeping local edits.
        if !roster.panelAvailable {
            run.structure = "team"
        } else if !self.roster.panelAvailable && roster.run.panel {
            run.structure = roster.run.structure
            seats = ChatRoster.panelRanks(seats, structure: run.structure)
        }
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
    private var locked: Bool { roster.working && roster.teamOn }
    private var panel: Bool { roster.panelAvailable && run.panel }
    private var canAdd: Bool { seats.count < ChatRoster.maxSeats && choices.contains(where: \.supportsTools) }
    private var problem: String? {
        if seats.isEmpty { return "Choose a model." }
        if locked && run.structure != roster.run.structure { return "Stop the Team to switch between Team and Panel." }
        return ChatRoster.problem(seats, run: run, team: team, choices: choices)
    }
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
        bookmarks.isEnabled = !roster.working
        off.isEnabled = !(roster.working || disabled || problem != nil || pending)
        refreshStructure()
        mode.selectItem(at: run.mode == "task" ? 0 : 1)
        mode.isEnabled = !disabled && !pending
        mode.toolTip = run.mode == "task" ? "Keep working until finished or stopped." : "Each member contributes once and can request another turn."
        context.isEnabled = !disabled
        context.show(values: Self.contextLabels, selected: run.contextStopIndex, accent: accent)
        showContextValue()
        browser.note = team ? "Tool-ready" : ""
        browser.update(choices: browsed, models: models, selection: PickerSelection(choice: seat?.choice ?? "", effort: seat?.effort ?? "", speed: seat?.speed ?? ""),
                       refreshable: !disabled)
        page.show(minutes: run.minutes, tokens: run.tokens)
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
        guard canAdd, let added = ChatRoster.newSeat(after: seat, taken: seats.map(\.name), choices: choices) else { return }
        seats.append(added)
        seats = ChatRoster.panelRanks(seats, structure: run.structure)
        selected = added.id
        refresh()
        root.layoutSubtreeIfNeeded()
        if let chip = chips.last { strip.scrollToVisible(chip.frame.insetBy(dx: -30, dy: 0)) }
    }

    @objc private func removeSeat(_ sender: Any?) {
        guard seats.count > 1, let index = seats.firstIndex(where: { $0.id == selected }) else { return }
        view.window?.makeFirstResponder(browser.searchField)
        seats.remove(at: index)
        seats = ChatRoster.panelRanks(seats, structure: run.structure)
        selected = seats[min(index, seats.count - 1)].id
        refresh()
    }

    @objc private func restoreTeam(_ sender: Any?) {
        seats = ChatRoster.panelRanks(roster.stored, structure: run.structure)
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
            [seat.id, seat.name, seat.choice, choices.first { $0.id == seat.choice }?.label ?? "", panel ? seat.rank : ""].joined(separator: "|")
        }
        let identities = seats.map(identity)
        if chips.map(\.identity) != identities {
            chips.forEach { $0.removeFromSuperview() }
            chips = seats.map { seat in
                let row = choices.first { $0.id == seat.choice }
                let title = seat.name.isEmpty ? row?.label ?? "Unnamed" : seat.name
                let rank = panel ? ChatPanelRank(seat.rank) : .member
                let chip = SeatChip(seat: seat.id, identity: identity(seat), title: title.isEmpty ? "Unnamed" : title,
                                    rank: rank, presentation: row?.presentation(models: models), target: self, action: #selector(chooseSeat(_:)))
                chip.setAccessibilityLabel(title + ", " + (rank.lead ? rank.title + ", " : "") + (row?.label ?? "no model"))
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
        let header = team && !onPage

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
        for view in [stripScroll, bookmarks, more, mode, nameLabel, nameWell, remove, topRule,
                     contextRule, contextLabel, contextValue, context] as [NSView] { view.isHidden = !header }
        structure.isHidden = !header || !roster.panelAvailable
        structureHint.isHidden = structure.isHidden
        rank.isHidden = !header || !panel || seat == nil
        add.isHidden = !header || !canAdd
        off.isHidden = !header || !roster.teamOn
        if onPage {
            page.frame = NSRect(x: 0, y: 0, width: width, height: bottom)
            return
        }
        var y: CGFloat = 0
        if header {
            let row: CGFloat = 10
            var stripRight = width - 10
            for button in [more, off, bookmarks, add] where !button.isHidden {
                button.frame = NSRect(x: stripRight - 28, y: row + 1, width: 28, height: 28)
                stripRight = button.frame.minX - 4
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
            if !structure.isHidden {
                structure.frame = NSRect(x: 12, y: y + 1, width: 116, height: 26)
                rank.frame = NSRect(x: width - 12 - rank.faceWidth, y: y, width: rank.faceWidth, height: 28)
                let end = rank.isHidden ? width - 12 : rank.frame.minX - 8
                structureHint.frame = NSRect(x: structure.frame.maxX + 8, y: y + 6, width: end - structure.frame.maxX - 8, height: 16)
                y += 36
            }
            // The selected seat's name, and the control that takes it off.
            let labelWidth = Make.fitWidth(nameLabel)
            nameLabel.frame = NSRect(x: 12, y: y + (28 - 15) / 2, width: labelWidth, height: 15)
            remove.frame = NSRect(x: width - 12 - 28, y: y, width: 28, height: 28)
            mode.frame = NSRect(x: remove.frame.minX - 8 - mode.faceWidth, y: y, width: mode.faceWidth, height: 28)
            nameWell.frame = NSRect(x: nameLabel.frame.maxX + 8, y: y, width: max(60, mode.frame.minX - nameLabel.frame.maxX - 16), height: 28)
            let fieldHeight = ceil(name.intrinsicContentSize.height)
            name.frame = NSRect(x: 10, y: (28 - fieldHeight) / 2, width: nameWell.bounds.width - 20, height: fieldHeight)
            y += Self.nameHeight
            topRule.frame = NSRect(x: 0, y: y, width: width, height: 1)
            y += 1
            let trackY = bottom - PickerSlider.height - 8
            contextRule.frame = NSRect(x: 0, y: trackY - 30, width: width, height: 1)
            contextLabel.frame = NSRect(x: 16, y: trackY - 22, width: width / 2 - 16, height: 16)
            contextValue.frame = NSRect(x: width / 2, y: trackY - 22, width: width / 2 - 16, height: 16)
            context.frame = NSRect(x: 16, y: trackY, width: width - 32, height: PickerSlider.height)
        }
        browser.frame = NSRect(x: 0, y: y, width: width, height: max(0, (header ? contextRule.frame.minY : bottom) - y))
    }

    // MARK: Options, run settings and presets

    private func refreshStructure() {
        guard roster.panelAvailable else { return }
        structure.selectedSegment = panel ? 1 : 0
        structure.accent = accent
        structure.isEnabled = !locked && !disabled && !pending
        structure.alphaValue = structure.isEnabled ? 1 : 0.55
        structure.toolTip = locked ? "Stop the Team to switch between Team and Panel."
            : panel ? "Panel: the Boss and Captains take your messages and dispatch tasks to members."
            : "Team: every member takes each message."
        structureHint.stringValue = panel ? "Leads dispatch tasks" : "Everyone takes each message"
        guard panel, let seat else { return }
        let current = ChatPanelRank(seat.rank)
        for (index, option) in ChatPanelRank.allCases.enumerated() {
            rank.item(at: index)?.isEnabled = ChatRoster.setRank(seats, seat: seat.id, to: option) != nil
            if option == current { rank.selectItem(at: index) }
        }
        rank.isEnabled = !disabled && !pending
        rank.setAccessibilityLabel("Rank of " + seat.name + ": " + current.title)
        rank.toolTip = current == .boss ? "The Boss. Make another seat Boss to change it."
            : "Boss and Captains take your messages and dispatch tasks. Members work the tasks they are given."
    }

    @objc private func changeStructure(_ sender: NSSegmentedControl) {
        guard roster.panelAvailable, !locked, !disabled, !pending else { refresh(); return }
        run.structure = sender.selectedSegment == 1 ? "panel" : "team"
        seats = ChatRoster.panelRanks(seats, structure: run.structure)
        refresh()
    }

    @objc private func changeRank(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        if panel, !disabled, !pending, ChatPanelRank.allCases.indices.contains(index),
           let ranked = ChatRoster.setRank(seats, seat: selected, to: ChatPanelRank.allCases[index]) {
            seats = ranked
        }
        refresh()
    }

    @objc private func changeMode(_ sender: NSPopUpButton) {
        run.mode = sender.indexOfSelectedItem == 0 ? "task" : "contribution"
        refresh()
    }

    private func showContextValue() {
        contextValue.stringValue = Theme.grouped(run.contextTokens) + " tokens"
        context.setAccessibilityValueDescription(contextValue.stringValue)
    }

    @objc private func changeContext(_ sender: PickerSlider) {
        guard let index = sender.selected else { return }
        run.contextTokens = ChatRosterRun.contextPresets[index]
        // Only a refusal tied to a previous draft can change the footer here.
        if committed != nil && !notice.isEmpty { refresh() } else { showContextValue() }
    }

    @objc private func showPresets(_ sender: NSButton) {
        let menu = presetsMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    func presetsMenu() -> NSMenu {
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
        submenu.font = Theme.font(13)
        return submenu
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

    @objc private func confirmTeamOff(_ sender: NSButton) {
        let menu = NSMenu()
        menu.addItem(item("Turn Team off", #selector(turnTeamOff(_:))))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func turnTeamOff(_ sender: Any?) {
        guard roster.teamOn, off.isEnabled else { return }
        send(.team(enabled: false, seats: seats, run: run))
    }

    @objc private func applyPreset(_ sender: NSMenuItem) {
        guard !roster.working, let preset = presets.first(where: { $0.id == sender.representedObject as? String }) else { return }
        run = preset.run
        if !roster.panelAvailable { run.structure = "team" }
        let draft = preset.seats { choice in choices.first { $0.id == choice }?.label ?? "" }
        seats = ChatRoster.panelRanks(draft, structure: run.structure)
        selected = seats.first?.id ?? ""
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
    private let rank: ChatPanelRank
    private let presentation: Presentation?
    private let text: String
    var current = false {
        didSet {
            guard current != oldValue else { return }
            setAccessibilityValue(current ? "Selected" : nil)
            needsDisplay = true
        }
    }

    init(seat: String, identity: String, title: String, rank: ChatPanelRank, presentation: Presentation?, target: AnyObject, action: Selector) {
        self.seat = seat
        self.identity = identity
        self.rank = rank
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
    private var markX: CGFloat { rank.lead ? 29 : 10 }
    override var intrinsicContentSize: NSSize {
        let width = NSAttributedString(string: text, attributes: [.font: Theme.font(12, .semibold)]).size().width
        return NSSize(width: markX + 30 + min(160, ceil(width)), height: 30)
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
        if rank.lead {
            let glyph = Symbols.tinted(rank.symbol, size: 9, weight: .semibold, color: accent)
            glyph.draw(in: NSRect(x: 10, y: bounds.midY - glyph.size.height / 2, width: glyph.size.width, height: glyph.size.height),
                       from: .zero, operation: .sourceOver, fraction: current ? 1 : 0.8, respectFlipped: true, hints: nil)
        }
        let mark = NSRect(x: markX, y: bounds.midY - 7, width: 14, height: 14)
        if let presentation { ProviderMark.draw(presentation, in: mark) } else {
            let unknown = Symbols.tinted("questionmark.circle", size: 12, color: Theme.secondaryInk)
            unknown.draw(in: NSRect(x: mark.midX - unknown.size.width / 2, y: mark.midY - unknown.size.height / 2, width: unknown.size.width, height: unknown.size.height),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let string = label
        let height = ceil(string.size().height)
        string.draw(with: NSRect(x: mark.maxX + 6, y: bounds.midY - height / 2, width: bounds.width - mark.maxX - 16, height: height),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// The same quiet fill and hairline rim for the Name field, menus and switch.
private final class FieldWell: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { Self.paint(in: self) }

    static func paint(in view: NSView, radius: CGFloat = 7) {
        let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let shape = NSBezierPath(roundedRect: view.bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: radius, yRadius: radius)
        Theme.ink.withAlphaComponent(dark ? 0.07 : 0.06).setFill()
        shape.fill()
        Theme.ink.withAlphaComponent(dark ? 0.10 : 0.08).setStroke()
        shape.lineWidth = 0.5
        shape.stroke()
    }
}

/// Keep native segment tracking, keyboard and accessibility, with the active
/// seat's accent on the selection as in ChatSharedRosterPicker.
private final class StructureSwitch: NSSegmentedControl {
    var accent = Theme.approvalManual { didSet { needsDisplay = true } }

    init() {
        super.init(frame: .zero)
        segmentCount = 2
        setLabel("Team", forSegment: 0)
        setLabel("Panel", forSegment: 1)
        trackingMode = .selectOne
        segmentDistribution = .fillEqually
        setAccessibilityLabel("Team or Panel")
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        FieldWell.paint(in: self, radius: 8)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        for index in 0..<segmentCount {
            let on = index == selectedSegment
            let rect = NSRect(x: index == 0 ? 2 : bounds.midX + 1, y: 2, width: bounds.midX - 3, height: 22)
            if on {
                let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.375, dy: 0.375), xRadius: 6, yRadius: 6)
                accent.withAlphaComponent(dark ? 0.24 : 0.15).setFill()
                shape.fill()
                accent.withAlphaComponent(dark ? 0.55 : 0.42).setStroke()
                shape.lineWidth = 0.75
                shape.stroke()
            }
            let text = NSAttributedString(string: label(forSegment: index) ?? "", attributes: [
                .font: Theme.font(11.5, on ? .semibold : .medium), .foregroundColor: on ? Theme.ink : Theme.secondaryInk])
            text.draw(at: NSPoint(x: rect.midX - text.size().width / 2, y: rect.midY - text.size().height / 2))
        }
    }
}

/// A native menu with the shared picker's compact, text-sized face.
private final class RosterMenu: NSPopUpButton {
    private var labelText: NSAttributedString {
        NSAttributedString(string: titleOfSelectedItem ?? "", attributes: [
            .font: Theme.font(11.5, .medium), .foregroundColor: Theme.ink.withAlphaComponent(isEnabled ? 0.9 : 0.45)])
    }
    private var symbolWidth: CGFloat { selectedItem?.image == nil ? 0 : 19 }
    var faceWidth: CGFloat { 9 + symbolWidth + ceil(labelText.size().width) + 5 + 9 + 9 }

    override func draw(_ dirtyRect: NSRect) {
        FieldWell.paint(in: self)
        func drawSymbol(_ image: NSImage, x: CGFloat) {
            image.draw(in: NSRect(x: x, y: bounds.midY - image.size.height / 2, width: image.size.width, height: image.size.height),
                       from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.5, respectFlipped: true, hints: nil)
        }
        if let image = selectedItem?.image { drawSymbol(image, x: 9) }
        let text = labelText
        text.draw(at: NSPoint(x: 9 + symbolWidth, y: bounds.midY - text.size().height / 2))
        drawSymbol(Symbols.tinted("chevron.up.chevron.down", size: 7.5, weight: .semibold, color: Theme.secondaryInk), x: bounds.width - 18)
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

/// Only the two budget fields are editable on this page.
private final class BudgetPage: FillView, NSTextFieldDelegate {
    var onBack: (() -> Void)?
    var onChange: ((String, String) -> Void)?
    private let scroll = PaneScrollView()
    private let column = Column(spacing: 12, insets: NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16))
    private lazy var back = TextButton("Roster", symbol: "chevron.left", target: self, action: #selector(goBack(_:)))
    private let minutes = NSTextField()
    private let tokens = NSTextField()

    init() {
        super.init(Theme.pane)
        back.setAccessibilityLabel("Back to the roster")
        for (field, label) in [(minutes, "Time limit in minutes"), (tokens, "Reported token limit")] {
            // The Mac's .roundedBorder fields: AppKit's standard bezel.
            field.bezelStyle = .squareBezel
            field.font = Theme.font(12)
            field.placeholderString = "No limit"
            field.delegate = self
            field.setAccessibilityLabel(label)
            field.translatesAutoresizingMaskIntoConstraints = false
        }
        let heading = Make.label("Time and token limits", Theme.font(14, .semibold), Theme.ink)
        let footnote = Make.label("A new message or Resume starts a fresh run allowance; updates to active work keep it. Limits are checked between requests and actions, so work already running can go over. A token limit pauses if usage is unavailable. Spending limits are unavailable because providers do not report reliable charges.",
                                  Theme.font(10.5), Theme.secondaryInk, lines: 0)
        back.translatesAutoresizingMaskIntoConstraints = false
        column.add(back, fill: false)
        column.add(heading)
        column.add(row("Time limit (minutes)", minutes))
        column.add(row("Reported token limit", tokens))
        column.add(footnote)
        column.setCustomSpacing(6, after: back)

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

    private func row(_ title: String, _ control: NSView) -> NSView {
        let label = Make.label(title, Theme.font(12), Theme.ink)
        label.widthAnchor.constraint(equalToConstant: 150).isActive = true
        return Make.stack(.horizontal, spacing: 12, [label, control])
    }

    func show(minutes: String, tokens: String) {
        if self.minutes.currentEditor() == nil, self.minutes.stringValue != minutes { self.minutes.stringValue = minutes }
        if self.tokens.currentEditor() == nil, self.tokens.stringValue != tokens { self.tokens.stringValue = tokens }
    }

    @objc private func goBack(_ sender: Any?) { onBack?() }

    func controlTextDidChange(_ notification: Notification) {
        onChange?(minutes.stringValue, tokens.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        onBack?()
        return true
    }
}
