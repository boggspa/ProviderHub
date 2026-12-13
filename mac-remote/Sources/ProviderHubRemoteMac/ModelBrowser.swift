import AppKit
import ProviderHubRemoteCore

private var favouriteInk: NSColor {
    Theme.isDark ? .systemYellow : NSColor(srgbRed: 0.61, green: 0.42, blue: 0.03, alpha: 1)
}

private var speedInk: NSColor {
    Theme.isDark ? .systemOrange : NSColor(srgbRed: 0.72, green: 0.36, blue: 0.0, alpha: 1)
}

private var specialInk: NSColor {
    Theme.isDark ? NSColor(srgbRed: 0.72, green: 0.6, blue: 1, alpha: 1) : .systemPurple
}

/// The model, effort and speed a browser has chosen.
struct PickerSelection: Equatable {
    var choice = ""
    var effort = ""
    var speed = ""
}

/// What every picker browses, as the Synara-adapted v2 picker draws it on
/// the Mac and iOS: a scrolling provider strip (Favourites first, Refresh at
/// its end), search, then one row per model with its accounts as inline
/// toggles, and under the list a borderless bar: Fast, the effort, Default,
/// and the effort slider. It edits the selection it is handed, so the roster
/// picker can hand it one seat after another. The rules for listing and
/// grouping rows are ChatPickerList's, shared with the other shells.
///
/// The arrows move through the list while the search field has the keyboard,
/// typing searches, Return commits and Escape closes, through the owner.
final class ModelBrowser: FillView, NSTextFieldDelegate {
    var onChange: ((PickerSelection) -> Void)?
    var onRefresh: (() -> Void)?
    var onCommit: (() -> Void)?
    var onEscape: (() -> Void)?
    /// The roster picker edits a seat's speed too; a new chat takes the default.
    var editsSpeed = false { didSet { if editsSpeed != oldValue { rebuild() } } }
    /// A word at the right of the list's heading, such as "Tool-ready" for a Team seat.
    var note = "" { didSet { if note != oldValue { rebuild() } } }

    private(set) var selection = PickerSelection()
    private var choices: [CompanionPickerChoice] = []
    private var models: [RemoteValue] = []
    private var provider = ""
    private var showsFavourites = false
    private let defaults: UserDefaults

    // The provider strip.
    private let stripScroll = PaneScrollView(), strip = FillView()
    private lazy var favouritesButton = StripButton(group: nil, label: "Favourites", presentation: nil,
                                                    target: self, action: #selector(chooseProvider(_:)))
    private let stripDivider = RuleView()
    private var stripButtons: [StripButton] = []
    private var shownStrip: [String] = []
    private lazy var refresh = GlyphButton("arrow.clockwise", size: 12, label: "Refresh enabled models", target: self, action: #selector(refreshModels(_:)))
    private let stripRule = RuleView()

    // Search.
    private let field = NSTextField()
    private let magnifier = NSImageView()
    private let searchRule = RuleView()

    // The list.
    private let heading = NSTextField(labelWithString: "")
    private let headingNote = Make.label("", Theme.font(10.5, .medium), Theme.secondaryInk)
    private let listScroll = PaneScrollView(), list = FillView()
    private let empty = Make.label("", Theme.font(12), Theme.secondaryInk, lines: 0)
    private var rows: [GroupRow] = []
    private var shownRows: [[String]] = []

    // The effort bar.
    private let barRule = RuleView()
    private lazy var fast = BarButton("Fast", symbol: "bolt.fill", target: self, action: #selector(cycleSpeed(_:)))
    private let effortTitle = NSTextField(labelWithString: "")
    private lazy var reset = BarButton("Default", symbol: "arrow.counterclockwise", target: self, action: #selector(resetEffort(_:)))
    private lazy var slider = PickerSlider(.effort, target: self, action: #selector(slideEffort(_:)))

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init(Theme.pane)
        magnifier.image = Symbols.image("magnifyingglass", size: 13)
        magnifier.contentTintColor = Theme.secondaryInk
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Theme.font(13)
        field.textColor = Theme.ink
        field.placeholderString = "Search models…"
        field.delegate = self
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel("Search enabled models")
        stripScroll.hasVerticalScroller = false
        stripScroll.hasHorizontalScroller = false
        stripScroll.horizontalScrollElasticity = .allowed
        stripScroll.verticalScrollElasticity = .none
        stripScroll.borderType = .noBorder
        stripScroll.documentView = strip
        strip.addSubview(favouritesButton)
        strip.addSubview(stripDivider)
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.borderType = .noBorder
        listScroll.documentView = list
        heading.isEditable = false
        heading.isSelectable = false
        heading.drawsBackground = false
        heading.isBordered = false
        heading.lineBreakMode = .byTruncatingTail
        effortTitle.alignment = .center
        effortTitle.lineBreakMode = .byTruncatingTail
        fast.setAccessibilityLabel("Speed")
        reset.setAccessibilityLabel("Default effort")
        reset.toolTip = "Use the model's default reasoning effort"
        for view in [stripScroll, refresh, stripRule, magnifier, field, searchRule, heading, headingNote, listScroll,
                     barRule, fast, effortTitle, reset, slider] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        list.addSubview(empty)
        empty.translatesAutoresizingMaskIntoConstraints = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    var searchField: NSTextField { field }
    private var search: String { field.stringValue }
    private var choice: CompanionPickerChoice? { choices.first { $0.id == selection.choice } }
    private var speeds: [ChatPickerSpeed] { editsSpeed ? choice?.speedOptions ?? [] : [] }
    private var favourites: ChatPickerFavourites { ChatPickerFavourites(data: defaults.data(forKey: ChatPickerFavourites.defaultsKey)) }
    private var visible: [CompanionPickerChoice] {
        ChatPickerList.visible(choices, connection: provider, search: search, favourites: showsFavourites ? favourites : nil)
    }
    /// What the list shows: one entry per model, its accounts inside it.
    private var groups: [ChatPickerModelGroup<CompanionPickerChoice>] { ChatPickerList.grouped(visible) }
    /// Marks tell models apart where the list mixes providers.
    private var mixed: Bool { showsFavourites || !search.isEmpty }

    /// The rows to browse and the selection to show. The strip opens on the
    /// selection's provider and follows it when another seat is handed over.
    func update(choices: [CompanionPickerChoice], models: [RemoteValue], selection: PickerSelection, refreshable: Bool) {
        let followed = selection.choice != self.selection.choice || self.choices.isEmpty
        self.choices = choices
        self.models = models
        self.selection = selection
        refresh.isEnabled = refreshable
        if followed, let choice { provider = choice.connectionID }
        if !ChatPickerList.connections(choices).contains(provider) { provider = choice?.connectionID ?? ChatPickerList.connections(choices).first ?? "" }
        rebuild()
        if followed { revealSelected() }
    }

    // MARK: Layout

    static let stripHeight: CGFloat = 46
    static let searchHeight: CGFloat = 40

    /// The effort bar's height: its words, and the slider under them where the model has efforts.
    private var barHeight: CGFloat { (choice?.efforts.isEmpty ?? true) ? 44 : 44 + PickerSlider.height + 10 }

    override func layout() {
        super.layout()
        let width = bounds.width, height = bounds.height
        // The strip, Refresh pinned at its end.
        refresh.frame = NSRect(x: width - 12 - 28, y: (Self.stripHeight - 28) / 2, width: 28, height: 28)
        stripScroll.frame = NSRect(x: 0, y: 0, width: max(0, refresh.frame.minX - 4), height: Self.stripHeight)
        layoutStrip()
        stripRule.frame = NSRect(x: 0, y: Self.stripHeight, width: width, height: 1)
        // Search.
        let top = Self.stripHeight + 1
        magnifier.frame = NSRect(x: 16, y: top + (Self.searchHeight - 16) / 2, width: 16, height: 16)
        let fieldHeight = ceil(field.intrinsicContentSize.height)
        field.frame = NSRect(x: 16 + 16 + 8, y: top + (Self.searchHeight - fieldHeight) / 2, width: max(40, width - 40 - 16), height: fieldHeight)
        searchRule.frame = NSRect(x: 0, y: top + Self.searchHeight, width: width, height: 1)
        // The heading and the list.
        let listTop = top + Self.searchHeight + 1
        let noteWidth = headingNote.stringValue.isEmpty ? 0 : Make.fitWidth(headingNote)
        headingNote.frame = NSRect(x: width - 16 - noteWidth, y: listTop + 10, width: noteWidth, height: 15)
        heading.frame = NSRect(x: 16, y: listTop + 9, width: max(0, width - 32 - noteWidth - 8), height: 17)
        let bar = barHeight
        let listY = listTop + 32
        listScroll.frame = NSRect(x: 0, y: listY, width: width, height: max(0, height - listY - bar - 1))
        layoutRows()
        // The effort bar.
        let barY = height - bar
        barRule.frame = NSRect(x: 0, y: barY - 1, width: width, height: 1)
        let rowY = barY + 10
        let fastWidth = fast.isHidden ? 0 : fast.intrinsicContentSize.width
        fast.frame = NSRect(x: 8, y: rowY, width: fastWidth, height: 26)
        let resetWidth = reset.intrinsicContentSize.width
        reset.frame = NSRect(x: width - 8 - resetWidth, y: rowY, width: resetWidth, height: 26)
        let side = max(fastWidth, resetWidth) + 12
        let titleHeight = ceil(effortTitle.intrinsicContentSize.height)
        effortTitle.frame = NSRect(x: 8 + side, y: rowY + (26 - titleHeight) / 2, width: max(0, width - 16 - side * 2), height: titleHeight)
        slider.frame = NSRect(x: 16, y: rowY + 34, width: max(0, width - 32), height: PickerSlider.height)
    }

    private func layoutStrip() {
        var x: CGFloat = 10
        let side: CGFloat = 36, y = (Self.stripHeight - side) / 2
        favouritesButton.frame = NSRect(x: x, y: y, width: side, height: side)
        x += side + 6
        stripDivider.frame = NSRect(x: x, y: 14, width: 1, height: Self.stripHeight - 28)
        x += 1 + 6
        for button in stripButtons {
            button.frame = NSRect(x: x, y: y, width: side, height: side)
            x += side + 4
        }
        strip.frame = NSRect(x: 0, y: 0, width: max(stripScroll.frame.width, x + 6), height: Self.stripHeight)
    }

    private func layoutRows() {
        let width = listScroll.frame.width
        var y: CGFloat = 2
        for row in rows {
            let height = row.height
            row.frame = NSRect(x: 8, y: y, width: width - 16, height: height)
            y += height + 2
        }
        if rows.isEmpty {
            let size = empty.sizeThatFits(NSSize(width: width - 32, height: 200))
            empty.frame = NSRect(x: 16, y: 8, width: width - 32, height: ceil(size.height))
            y = 8 + ceil(size.height)
        }
        list.frame = NSRect(x: 0, y: 0, width: width, height: max(listScroll.frame.height, y + 8))
    }

    // MARK: Building

    private func rebuild() {
        let shown = groups
        let ids = shown.map { $0.rows.map(\.id) }
        if ids != shownRows || rows.count != ids.count {
            rows.forEach { $0.removeFromSuperview() }
            rows = shown.map { group in
                let row = GroupRow(group, choices: choices, models: models, owner: self)
                list.addSubview(row)
                return row
            }
            shownRows = ids
        }
        let bank = favourites
        for row in rows {
            row.show(selected: selection.choice, marks: mixed, speeds: editsSpeed, starred: bank.contains(row.active(selection.choice).id))
        }
        buildStrip()
        buildHeading()
        empty.stringValue = showsFavourites ? (search.isEmpty ? "Star a model to add it to Favourites." : "No matching favourites.")
            : (search.isEmpty ? "Tick models in Provider Hub to list them here." : "No matching enabled models.")
        empty.isHidden = !rows.isEmpty
        buildBar()
        needsLayout = true
    }

    private func buildStrip() {
        let connections = ChatPickerList.connections(choices)
        if connections != shownStrip {
            stripButtons.forEach { $0.removeFromSuperview() }
            stripButtons = connections.compactMap { group in
                guard let row = choices.first(where: { $0.connectionID == group }) else { return nil }
                let button = StripButton(group: group, label: row.connectionLabel, presentation: row.connectionPresentation,
                                         target: self, action: #selector(chooseProvider(_:)))
                strip.addSubview(button)
                return button
            }
            shownStrip = connections
        }
        favouritesButton.selected = showsFavourites && search.isEmpty
        for button in stripButtons { button.selected = !showsFavourites && button.group == provider && search.isEmpty }
    }

    private func buildHeading() {
        let text = NSMutableAttributedString()
        if !search.isEmpty || showsFavourites {
            let word = search.isEmpty ? "FAVOURITES" : "MATCHES"
            text.append(NSAttributedString(string: word, attributes: [.font: Theme.font(10.5, .semibold), .kern: 1.2,
                                                                      .foregroundColor: search.isEmpty ? favouriteInk : Theme.secondaryInk]))
        } else if let first = choices.first(where: { $0.connectionID == provider }) {
            text.append(NSAttributedString(string: first.connectionLabel, attributes: [.font: Theme.font(12, .semibold),
                                                                                         .foregroundColor: first.connectionPresentation.accent]))
            let source = ChatPickerList.sharedSourceLabel(choices.filter { $0.connectionID == provider })
            if !source.isEmpty {
                text.append(NSAttributedString(string: "  " + source, attributes: [.font: Theme.font(11), .foregroundColor: Theme.secondaryInk]))
            }
        } else {
            text.append(NSAttributedString(string: "Models", attributes: [.font: Theme.font(12, .semibold), .foregroundColor: Theme.secondaryInk]))
        }
        heading.attributedStringValue = text
        headingNote.stringValue = note
    }

    private func buildBar() {
        let accent = choice?.presentation(models: models).accent ?? Theme.secondaryInk
        let efforts = choice?.efforts ?? []
        let title = efforts.isEmpty ? "Provider default" : ChatSharedEffort.title(selection.effort)
        let text = NSMutableAttributedString(string: "● ", attributes: [.font: Theme.font(9), .baselineOffset: 2,
                                                                         .foregroundColor: efforts.isEmpty ? Theme.secondaryInk : accent])
        text.append(NSAttributedString(string: title, attributes: [.font: Theme.font(14, .semibold), .foregroundColor: Theme.ink]))
        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        centred.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: centred, range: NSRange(location: 0, length: text.length))
        effortTitle.attributedStringValue = text
        effortTitle.setAccessibilityLabel("Reasoning effort: " + title)

        let options = speeds
        fast.isHidden = options.isEmpty
        if let option = options.first(where: { $0.id == selection.speed }) {
            fast.title = option.label + (option.shortTag.map { " · " + $0 } ?? "")
            fast.ink = speedInk
            fast.toolTip = option.detail
            fast.setAccessibilityValue(option.label)
        } else {
            fast.title = options.first?.label ?? "Fast"
            fast.ink = nil
            fast.toolTip = options.isEmpty ? nil : "Standard speed. Click for " + options.map(\.label).joined(separator: ", then ")
            fast.setAccessibilityValue("Standard")
        }
        reset.isHidden = efforts.isEmpty
        reset.isEnabled = !selection.effort.isEmpty
        slider.isHidden = efforts.isEmpty
        slider.show(values: efforts, selected: efforts.firstIndex(of: selection.effort), accent: accent)
    }

    // MARK: Choosing

    private func change(_ next: PickerSelection) {
        guard next != selection else { return }
        selection = next
        rebuild()
        onChange?(next)
    }

    /// A model or one of its accounts: the strip follows its connection, for when the search is cleared.
    fileprivate func choose(_ row: CompanionPickerChoice) {
        provider = row.connectionID
        change(PickerSelection(choice: row.id, effort: ChatPickerList.effort(selection.effort, on: row),
                               speed: editsSpeed ? ChatPickerList.speed(selection.speed, on: row) : selection.speed))
    }

    fileprivate func toggleFavourite(_ id: String) {
        var bank = favourites
        bank.toggle(id)
        defaults.set(bank.data, forKey: ChatPickerFavourites.defaultsKey)
        rebuild()
    }

    @objc private func chooseProvider(_ sender: StripButton) {
        showsFavourites = sender.group == nil
        if let group = sender.group { provider = group }
        field.stringValue = ""
        rebuild()
        layoutSubtreeIfNeeded()
        listScroll.contentView.scroll(to: .zero)
        listScroll.reflectScrolledClipView(listScroll.contentView)
    }

    @objc private func cycleSpeed(_ sender: Any?) {
        change(PickerSelection(choice: selection.choice, effort: selection.effort, speed: ChatPickerList.nextSpeed(after: selection.speed, on: choice)))
    }
    @objc private func resetEffort(_ sender: Any?) { change(PickerSelection(choice: selection.choice, effort: "", speed: selection.speed)) }
    @objc private func slideEffort(_ sender: PickerSlider) {
        guard let index = sender.selected, let efforts = choice?.efforts, efforts.indices.contains(index) else { return }
        change(PickerSelection(choice: selection.choice, effort: efforts[index], speed: selection.speed))
    }
    @objc private func refreshModels(_ sender: Any?) { onRefresh?() }

    private func revealSelected() {
        guard let row = rows.first(where: { $0.group.contains(choiceID: selection.choice) }) else { return }
        layoutSubtreeIfNeeded()
        list.scrollToVisible(row.frame.insetBy(dx: 0, dy: -6))
    }

    /// The next or previous model in the list, kept in view.
    private func step(_ offset: Int) {
        let shown = groups
        guard !shown.isEmpty else { return }
        let current = shown.firstIndex { $0.contains(choiceID: selection.choice) }
        let next = current.map { min(max(0, $0 + offset), shown.count - 1) } ?? (offset > 0 ? 0 : shown.count - 1)
        choose(shown[next].activeRow(selectedID: selection.choice))
        revealSelected()
    }

    func controlTextDidChange(_ notification: Notification) { rebuild() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): step(1); return true
        case #selector(NSResponder.moveUp(_:)): step(-1); return true
        case #selector(NSResponder.insertNewline(_:)): onCommit?(); return true
        case #selector(NSResponder.cancelOperation(_:)): onEscape?(); return true
        default: return false
        }
    }
}

/// Starts a hover wash: the views below that wash under the pointer share it.
private class HoverButton: NSButton {
    var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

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
}

/// One connection on the provider strip, or Favourites: its mark, with a bar
/// of its accent under it while chosen.
private final class StripButton: HoverButton {
    let group: String?
    private let presentation: Presentation?
    var selected = false {
        didSet {
            guard selected != oldValue else { return }
            setAccessibilityValue(selected ? "Selected" : nil)
            needsDisplay = true
        }
    }

    init(group: String?, label: String, presentation: Presentation?, target: AnyObject, action: Selector) {
        self.group = group
        self.presentation = presentation
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        toolTip = label
        setAccessibilityLabel(label)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let accent = presentation?.accent ?? favouriteInk
        if hovered || isHighlighted {
            Theme.ink.withAlphaComponent(isHighlighted ? 0.1 : 0.06).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        }
        let mark = NSRect(x: bounds.midX - 10, y: bounds.midY - 12, width: 20, height: 20)
        if let presentation {
            ProviderMark.draw(presentation, in: mark)
        } else {
            let star = Symbols.tinted(selected ? "star.fill" : "star", size: 17, weight: .medium, color: selected ? favouriteInk : Theme.secondaryInk)
            star.draw(in: NSRect(x: mark.midX - star.size.width / 2, y: mark.midY - star.size.height / 2, width: star.size.width, height: star.size.height),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        if selected {
            accent.setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.midX - 9, y: bounds.maxY - 4, width: 18, height: 2.5), xRadius: 1.25, yRadius: 1.25).fill()
        }
    }
}

/// One model in the list: its mark where the list mixes providers, its name,
/// its context window, a bolt where it offers more speed, a tick while
/// chosen and its star; under them, its accounts as inline toggles where it
/// has more than one. A click on the row chooses its active account.
private final class GroupRow: HoverButton {
    let group: ChatPickerModelGroup<CompanionPickerChoice>
    private weak var owner: ModelBrowser?
    private let presentation: Presentation
    private let showsAccounts: Bool
    private lazy var star = GlyphButton("star", size: 12, side: 28, label: "Add to Favourites", target: self, action: #selector(toggleStar(_:)))
    private var toggles: [AccountToggle] = []
    private var selectedID = ""
    private var marks = false, speeds = false, starred = false

    static let line: CGFloat = 40
    static let accounts: CGFloat = 28
    var height: CGFloat { showsAccounts ? Self.line + Self.accounts : Self.line }

    init(_ group: ChatPickerModelGroup<CompanionPickerChoice>, choices: [CompanionPickerChoice], models: [RemoteValue], owner: ModelBrowser) {
        self.group = group
        self.owner = owner
        presentation = group.rows[0].presentation(models: models)
        showsAccounts = ChatPickerList.showsAccounts(for: group, in: choices)
        super.init(frame: .zero)
        target = self
        action = #selector(pick(_:))
        isBordered = false
        title = ""
        star.translatesAutoresizingMaskIntoConstraints = true
        addSubview(star)
        if showsAccounts {
            let source = ChatPickerList.sharedSourceLabel(choices.filter { $0.connectionID == group.rows[0].connectionID })
            toggles = group.rows.map { row in
                let toggle = AccountToggle(row, title: ChatPickerList.shortAccountLabel(row, headerSource: source), target: self, action: #selector(pickAccount(_:)))
                addSubview(toggle)
                return toggle
            }
        }
        setAccessibilityLabel(group.rows[0].label)
    }
    required init?(coder: NSCoder) { nil }

    /// The account the row stands for: the chosen one where it is this model's, otherwise its first.
    func active(_ selected: String) -> CompanionPickerChoice { group.activeRow(selectedID: selected) }
    private var chosen: Bool { group.contains(choiceID: selectedID) }

    func show(selected: String, marks: Bool, speeds: Bool, starred: Bool) {
        selectedID = selected
        self.marks = marks
        self.speeds = speeds
        self.starred = starred
        let row = active(selected)
        let action = starred ? "Remove from Favourites" : "Add to Favourites"
        star.symbol = starred ? "star.fill" : "star"
        star.tint = starred ? favouriteInk : Theme.secondaryInk.withAlphaComponent(0.7)
        star.toolTip = action
        star.identifier = NSUserInterfaceItemIdentifier(row.id)
        star.setAccessibilityLabel(action + ": " + row.label + (showsAccounts ? ", " + row.accountLabel : ""))
        for toggle in toggles { toggle.show(on: toggle.choice.id == row.id, chosen: chosen, accent: presentation.accent) }
        setAccessibilityLabel(row.label + (showsAccounts ? ", " + row.accountLabel : ""))
        setAccessibilityValue(chosen ? "Selected" : nil)
        toolTip = speeds && !row.speedOptions.isEmpty ? "Offers " + row.speedOptions.map(\.label).joined(separator: " and ") : nil
        needsLayout = true
        needsDisplay = true
    }

    private var textX: CGFloat { marks ? 12 + 16 + 9 : 12 }

    override func layout() {
        super.layout()
        star.frame = NSRect(x: bounds.width - 6 - 28, y: (Self.line - 28) / 2, width: 28, height: 28)
        var x = textX
        let limit = bounds.width - 10
        for toggle in toggles {
            let width = min(toggle.intrinsicContentSize.width, max(0, limit - x))
            toggle.frame = NSRect(x: x, y: Self.line - 6, width: width, height: 22)
            toggle.isHidden = width < 28
            x += width + 6
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9)
        if chosen {
            presentation.accent.withAlphaComponent(Theme.isDark ? 0.16 : 0.1).setFill()
            shape.fill()
        } else if hovered || isHighlighted {
            Theme.ink.withAlphaComponent(isHighlighted ? 0.08 : 0.045).setFill()
            shape.fill()
        }
        let row = active(selectedID)
        if marks {
            ProviderMark.draw(presentation, in: NSRect(x: 12, y: (Self.line - 16) / 2, width: 16, height: 16))
        }
        var right = bounds.width - 6 - 28 - 6
        func glyph(_ image: NSImage, fraction: CGFloat = 1) {
            right -= image.size.width
            image.draw(in: NSRect(x: right, y: (Self.line - image.size.height) / 2, width: image.size.width, height: image.size.height),
                       from: .zero, operation: .sourceOver, fraction: fraction, respectFlipped: true, hints: nil)
            right -= 8
        }
        if chosen { glyph(Symbols.tinted("checkmark", size: 11, weight: .semibold, color: presentation.accent)) }
        if speeds, !row.speedOptions.isEmpty { glyph(Symbols.tinted("bolt.fill", size: 9, color: speedInk), fraction: 0.85) }
        if let badge = ChatPickerList.contextBadge(row.context) {
            let text = NSAttributedString(string: badge, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
                                                                      .foregroundColor: Theme.secondaryInk])
            let size = text.size()
            right -= ceil(size.width)
            text.draw(at: NSPoint(x: right, y: (Self.line - size.height) / 2))
            right -= 10
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let name = NSAttributedString(string: row.label, attributes: [.font: Theme.font(13, chosen ? .semibold : .regular),
                                                                      .foregroundColor: Theme.ink, .paragraphStyle: style])
        let height = ceil(name.size().height)
        name.draw(with: NSRect(x: textX, y: (Self.line - height) / 2, width: max(0, right - textX), height: height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    @objc private func pick(_ sender: Any?) { owner?.choose(active(selectedID)) }
    @objc private func pickAccount(_ sender: AccountToggle) { owner?.choose(sender.choice) }
    @objc private func toggleStar(_ sender: Any?) { owner?.toggleFavourite(active(selectedID).id) }
}

/// One account of a model, inline under its name: a quiet capsule, filled
/// with the provider's accent while it is the model's active account.
private final class AccountToggle: HoverButton {
    let choice: CompanionPickerChoice
    private var on = false, chosen = false
    private var accent = Theme.secondaryInk

    init(_ choice: CompanionPickerChoice, title: String, target: AnyObject, action: Selector) {
        self.choice = choice
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        self.title = title
        translatesAutoresizingMaskIntoConstraints = true
        toolTip = choice.accountLabel
        setAccessibilityLabel(choice.label + ", " + choice.accountLabel)
    }
    required init?(coder: NSCoder) { nil }

    func show(on: Bool, chosen: Bool, accent: NSColor) {
        guard on != self.on || chosen != self.chosen || accent != self.accent else { return }
        self.on = on
        self.chosen = chosen
        self.accent = accent
        setAccessibilityValue(on && chosen ? "Selected" : nil)
        needsDisplay = true
    }

    private var text: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: title, attributes: [.font: Theme.font(11, on ? .semibold : .regular), .paragraphStyle: style,
                                                              .foregroundColor: on ? (chosen ? accent : Theme.ink) : Theme.secondaryInk])
    }

    override var intrinsicContentSize: NSSize { NSSize(width: ceil(text.size().width) + 20, height: 22) }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: bounds.height / 2 - 0.5, yRadius: bounds.height / 2 - 0.5)
        if on {
            (chosen ? accent.withAlphaComponent(Theme.isDark ? 0.24 : 0.16) : Theme.ink.withAlphaComponent(0.08)).setFill()
            shape.fill()
        } else if hovered || isHighlighted {
            Theme.ink.withAlphaComponent(isHighlighted ? 0.1 : 0.06).setFill()
            shape.fill()
        }
        (on && chosen ? accent.withAlphaComponent(0.55) : Theme.ink.withAlphaComponent(on ? 0.16 : 0.12)).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        let words = text
        let height = ceil(words.size().height)
        words.draw(with: NSRect(x: 10, y: (bounds.height - height) / 2, width: max(0, bounds.width - 20), height: height),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// A borderless word on the effort bar, its symbol before it: Fast and
/// Default. `ink` colours it while it is in force.
private final class BarButton: HoverButton {
    private let symbol: String
    var ink: NSColor? { didSet { needsDisplay = true } }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }

    init(_ title: String, symbol: String, target: AnyObject, action: Selector) {
        self.symbol = symbol
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        self.title = title
    }
    required init?(coder: NSCoder) { nil }

    private var colour: NSColor { (ink ?? Theme.secondaryInk).withAlphaComponent(isEnabled ? 1 : 0.4) }
    private var text: NSAttributedString {
        NSAttributedString(string: title, attributes: [.font: Theme.font(12, ink == nil ? .medium : .semibold), .foregroundColor: colour])
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 10 + Symbols.image(symbol, size: 11, weight: .semibold).size.width + 5 + ceil(text.size().width) + 10, height: 26)
    }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hovered || isHighlighted) {
            Theme.ink.withAlphaComponent(isHighlighted ? 0.1 : 0.06).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
        let image = Symbols.tinted(symbol, size: 11, weight: .semibold, color: colour)
        image.draw(in: NSRect(x: 10, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        let words = text
        words.draw(at: NSPoint(x: 10 + image.size.width + 5, y: (bounds.height - words.size().height) / 2))
    }
}

/// The model and Team pickers share stop geometry, keyboard and VoiceOver steps.
/// Only Effort can step below the first stop to the provider's default.
final class PickerSlider: NSSlider {
    enum Kind { case effort, context }
    private let kind: Kind
    static let track: CGFloat = 26
    static let height: CGFloat = track + 5 + 14
    private(set) var selected: Int?
    private var values: [String] = []
    private var accent = Theme.secondaryInk

    init(_ kind: Kind, target: AnyObject, action: Selector) {
        self.kind = kind
        super.init(frame: .zero)
        self.target = target
        self.action = action
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(kind == .effort ? "Reasoning effort" : "Context per member")
        allowsTickMarkValuesOnly = true
    }
    required init?(coder: NSCoder) { nil }

    func show(values: [String], selected: Int?, accent: NSColor) {
        guard values != self.values || selected != self.selected || accent != self.accent else { return }
        self.values = values
        self.selected = selected
        self.accent = accent
        numberOfTickMarks = values.count
        maxValue = Double(max(0, values.count - 1))
        updateValue()
        needsDisplay = true
    }

    private func updateValue() {
        integerValue = selected ?? 0
        if kind == .effort { setAccessibilityValueDescription(ChatSharedEffort.title(selected.map { values[$0] } ?? "")) }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !values.isEmpty }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var inset: CGFloat { Self.track / 2 }
    private func stopX(_ index: Int) -> CGFloat {
        guard values.count > 1 else { return bounds.width / 2 }
        return inset + max(1, bounds.width - inset * 2) * CGFloat(index) / CGFloat(values.count - 1)
    }
    private func nearest(_ x: CGFloat) -> Int {
        guard values.count > 1 else { return 0 }
        let fraction = min(max((x - inset) / max(1, bounds.width - inset * 2), 0), 1)
        return Int((fraction * CGFloat(values.count - 1)).rounded())
    }

    private func pick(_ index: Int?) {
        guard isEnabled, index != selected else { return }
        selected = index
        updateValue()
        needsDisplay = true
        sendAction(action, to: target)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !values.isEmpty else { return }
        var location = convert(event.locationInWindow, from: nil)
        pick(nearest(location.x))
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            location = convert(next.locationInWindow, from: nil)
            pick(nearest(location.x))
            if next.type == .leftMouseUp { break }
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .rightArrow?, .upArrow?: _ = accessibilityPerformIncrement()
        case .leftArrow?, .downArrow?: _ = accessibilityPerformDecrement()
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformIncrement() -> Bool {
        let next = (selected ?? -1) + 1
        guard isEnabled, values.indices.contains(next) else { return false }
        pick(next)
        return true
    }
    /// Below the lowest effort is the model's Default.
    override func accessibilityPerformDecrement() -> Bool {
        guard isEnabled, let selected, selected > 0 || kind == .effort else { return false }
        pick(selected > 0 ? selected - 1 : nil)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !values.isEmpty else { return }
        let track = NSRect(x: 0, y: 0, width: bounds.width, height: Self.track)
        let pill = NSBezierPath(roundedRect: track, xRadius: Self.track / 2, yRadius: Self.track / 2)
        Theme.ink.withAlphaComponent(Theme.isDark ? 0.08 : 0.07).setFill()
        pill.fill()
        let active = selected.map(stopX)
        if let active {
            let fill = NSRect(x: 0, y: 0, width: min(track.width, max(Self.track, active + inset)), height: Self.track)
            let gradient = NSGradient(starting: accent.withAlphaComponent(Theme.isDark ? 0.34 : 0.28), ending: accent.withAlphaComponent(Theme.isDark ? 0.88 : 0.82))
            gradient?.draw(in: NSBezierPath(roundedRect: fill, xRadius: Self.track / 2, yRadius: Self.track / 2), angle: 0)
        }
        Theme.ink.withAlphaComponent(Theme.isDark ? 0.14 : 0.11).setStroke()
        let edge = NSBezierPath(roundedRect: track.insetBy(dx: 0.25, dy: 0.25), xRadius: Self.track / 2 - 0.25, yRadius: Self.track / 2 - 0.25)
        edge.lineWidth = 0.5
        edge.stroke()
        for (index, value) in values.enumerated() where index != selected {
            let x = stopX(index), covered = selected.map { index <= $0 } ?? false
            if ChatSharedEffort.isTopSpecial(value) {
                let sparkle = Symbols.tinted("sparkle", size: 10, weight: .semibold, color: covered ? .white : specialInk)
                sparkle.draw(in: NSRect(x: x - sparkle.size.width / 2, y: inset - sparkle.size.height / 2, width: sparkle.size.width, height: sparkle.size.height),
                             from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else {
                (covered ? NSColor.white.withAlphaComponent(0.85) : Theme.secondaryInk.withAlphaComponent(0.5)).setFill()
                NSBezierPath(ovalIn: NSRect(x: x - 2, y: inset - 2, width: 4, height: 4)).fill()
            }
        }
        if let active {
            let knob = Self.track - 4
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(Theme.isDark ? 0.35 : 0.22)
            shadow.shadowBlurRadius = 2.5
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.set()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: active - knob / 2, y: 2, width: knob, height: knob)).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        let shown = ChatSharedEffort.sliderLabelIndices(count: values.count, selectedIndex: selected)
        for (index, value) in values.enumerated() where shown.contains(index) {
            let picked = index == selected
            let colour = picked ? accent : ChatSharedEffort.isTopSpecial(value) ? specialInk : Theme.secondaryInk
            let text = NSAttributedString(string: kind == .effort ? ChatSharedEffort.shortTitle(value) : value, attributes: [.font: Theme.font(10, picked ? .semibold : .medium), .foregroundColor: colour])
            let width = ceil(text.size().width)
            let x: CGFloat
            if values.count == 1 { x = (bounds.width - width) / 2 }
            else if index == 0 { x = 2 }
            else if index == values.count - 1 { x = bounds.width - 2 - width }
            else { x = stopX(index) - width / 2 }
            text.draw(at: NSPoint(x: x, y: Self.track + 5))
        }
        if window?.firstResponder === self {
            NSGraphicsContext.saveGraphicsState()
            NSFocusRingPlacement.only.set()
            pill.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
}
