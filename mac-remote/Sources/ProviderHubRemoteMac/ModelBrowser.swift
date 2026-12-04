import AppKit
import ProviderHubRemoteCore

private var favouriteInk: NSColor {
    Theme.isDark ? .systemYellow : NSColor(srgbRed: 0.61, green: 0.42, blue: 0.03, alpha: 1)
}

/// The model, effort and speed a browser has chosen.
struct PickerSelection: Equatable {
    var choice = ""
    var effort = ""
    var speed = ""
}

/// What every picker browses, as ChatSharedModelBrowser draws it on the Mac
/// and iOS: search and refresh, the provider rail, the model list, then
/// Reasoning (and Speed, where speed is edited) beside it, or as a bottom
/// rail below 460 points. It edits the selection it is handed, so the roster
/// picker can hand it one seat after another. The rules for listing rows are
/// ChatPickerList's, shared with the other two.
///
/// The arrows move through the list while the search field has the keyboard,
/// typing searches, Return commits and Escape closes, through the owner.
final class ModelBrowser: FillView, NSTextFieldDelegate {
    var onChange: ((PickerSelection) -> Void)?
    var onRefresh: (() -> Void)?
    var onCommit: (() -> Void)?
    var onEscape: (() -> Void)?
    /// The roster picker edits a seat's speed too; a new chat takes the default.
    var editsSpeed = false

    private(set) var selection = PickerSelection()
    private var choices: [CompanionPickerChoice] = []
    private var models: [RemoteValue] = []
    private var provider = ""
    private var showsFavourites = false
    private let defaults: UserDefaults
    private let field = NSTextField()
    private let magnifier = NSImageView()
    private lazy var refresh = GlyphButton("arrow.clockwise", size: 12, label: "Refresh enabled models", target: self, action: #selector(refreshModels(_:)))
    private let searchRule = RuleView()
    private let railScroll = PaneScrollView(), rail = FillView()
    private let listScroll = PaneScrollView(), list = FillView()
    private let header = Make.label("", Theme.font(11, .semibold), Theme.secondaryInk)
    private let empty = Make.label("", Theme.font(12), Theme.secondaryInk, lines: 0)
    private let options = FillView()
    private let railRule = RuleView(), optionsRule = RuleView()
    private var rows: [ModelRow] = []
    private var stars: [GlyphButton] = []
    private lazy var favouritesButton = RailButton(group: nil, label: "Favourites", presentation: nil,
                                                    target: self, action: #selector(chooseProvider(_:)))
    private var railButtons: [RailButton] = []
    private var shownRows: [String] = []
    private var shownRail: [String] = []
    /// What the options column was built from, so a click that changes nothing leaves it alone.
    private var shownOptions: (choice: String?, effort: String, speed: String, compact: Bool, width: CGFloat)?

    static let compactWidth: CGFloat = 460

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init(Theme.pane)
        magnifier.image = Symbols.image("magnifyingglass", size: 12)
        magnifier.contentTintColor = Theme.secondaryInk
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Theme.font(12)
        field.textColor = Theme.ink
        field.placeholderString = "Find an enabled model"
        field.delegate = self
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel("Find an enabled model")
        for scroll in [railScroll, listScroll] {
            scroll.hasVerticalScroller = scroll === listScroll
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
        }
        railScroll.documentView = rail
        rail.addSubview(favouritesButton)
        listScroll.documentView = list
        for view in [magnifier, field, refresh, searchRule, railScroll, railRule, header, listScroll, optionsRule, options] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        list.addSubview(empty)
        empty.translatesAutoresizingMaskIntoConstraints = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    var searchField: NSTextField { field }
    private var compact: Bool { bounds.width < Self.compactWidth }
    private var search: String { field.stringValue }
    private var choice: CompanionPickerChoice? { choices.first { $0.id == selection.choice } }
    private var speeds: [ChatPickerSpeed] { editsSpeed ? choice?.speedOptions ?? [] : [] }
    private var favourites: ChatPickerFavourites { ChatPickerFavourites(data: defaults.data(forKey: ChatPickerFavourites.defaultsKey)) }
    private var visible: [CompanionPickerChoice] {
        ChatPickerList.visible(choices, connection: provider, search: search, favourites: showsFavourites ? favourites : nil)
    }

    /// The rows to browse and the selection to show. The rail opens on the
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
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let width = bounds.width, height = bounds.height
        let searchHeight: CGFloat = 40
        magnifier.frame = NSRect(x: 14, y: (searchHeight - 16) / 2, width: 16, height: 16)
        refresh.frame = NSRect(x: width - 14 - 22, y: (searchHeight - 24) / 2, width: 24, height: 24)
        let fieldHeight = ceil(field.intrinsicContentSize.height)
        field.frame = NSRect(x: 14 + 16 + 5, y: (searchHeight - fieldHeight) / 2, width: max(40, refresh.frame.minX - 35 - 8), height: fieldHeight)
        searchRule.frame = NSRect(x: 0, y: searchHeight, width: width, height: 1)
        let top = searchHeight + 1
        let railWidth: CGFloat = compact ? 56 : 64
        let optionsWidth: CGFloat = compact ? 0 : speeds.isEmpty ? 120 : 138
        let bottom = compact ? optionsHeight(width: width) : 0
        let body = max(0, height - top - bottom)
        railScroll.frame = NSRect(x: 0, y: top, width: railWidth, height: body)
        railRule.frame = NSRect(x: railWidth, y: top, width: 1, height: body)
        let listX = railWidth + 1, listWidth = max(80, width - listX - (compact ? 0 : optionsWidth + 1))
        header.frame = NSRect(x: listX + 14, y: top + 12, width: listWidth - 28, height: 14)
        listScroll.frame = NSRect(x: listX, y: top + 30, width: listWidth, height: max(0, body - 30))
        if compact {
            optionsRule.frame = NSRect(x: 0, y: top + body, width: width, height: 1)
            options.frame = NSRect(x: 0, y: top + body + 1, width: width, height: max(0, bottom - 1))
        } else {
            optionsRule.frame = NSRect(x: listX + listWidth, y: top, width: 1, height: body)
            options.frame = NSRect(x: listX + listWidth + 1, y: top, width: optionsWidth, height: body)
        }
        layoutRail()
        layoutRows()
        buildOptions()
    }

    private func rebuild() {
        let visibleRows = visible
        let ids = visibleRows.map(\.id)
        if ids != shownRows || rows.count != ids.count {
            rows.forEach { $0.removeFromSuperview() }
            stars.forEach { $0.removeFromSuperview() }
            stars.removeAll()
            rows = visibleRows.map { row in
                let view = ModelRow(row, presentation: row.presentation(models: models), target: self, action: #selector(chooseRow(_:)))
                list.addSubview(view)
                let star = GlyphButton("star", size: 11, side: 30, label: "", target: self, action: #selector(toggleFavourite(_:)))
                star.identifier = NSUserInterfaceItemIdentifier(row.id)
                list.addSubview(star)
                stars.append(star)
                return view
            }
            shownRows = ids
        }
        for row in rows { row.show(selected: row.choice.id == selection.choice, speeds: editsSpeed) }
        let bank = favourites
        for (row, star) in zip(rows, stars) {
            let starred = bank.contains(row.choice.id)
            let action = starred ? "Remove from Favourites" : "Add to Favourites"
            star.symbol = starred ? "star.fill" : "star"
            star.tint = favouriteInk
            star.toolTip = action
            star.setAccessibilityLabel(action + ": " + row.choice.label + ", " + row.choice.accountLabel)
        }
        let groups = ChatPickerList.connections(choices)
        if groups != shownRail {
            railButtons.forEach { $0.removeFromSuperview() }
            railButtons = groups.compactMap { group in
                guard let row = choices.first(where: { $0.connectionID == group }) else { return nil }
                let button = RailButton(group: group, label: row.connectionLabel, presentation: row.connectionPresentation,
                                        target: self, action: #selector(chooseProvider(_:)))
                rail.addSubview(button)
                return button
            }
            shownRail = groups
        }
        favouritesButton.selected = showsFavourites
        for button in railButtons { button.selected = !showsFavourites && button.group == provider && search.isEmpty }
        header.stringValue = showsFavourites ? "Favourites" : search.isEmpty ? choices.first(where: { $0.connectionID == provider })?.connectionLabel ?? "Models" : "Matches"
        empty.stringValue = showsFavourites ? (search.isEmpty ? "Star a model to add it to Favourites." : "No matching favourites.")
            : (search.isEmpty ? "Tick models in Provider Hub to list them here." : "No matching enabled models.")
        empty.isHidden = !rows.isEmpty
        needsLayout = true
    }

    private func layoutRail() {
        let width = railScroll.frame.width
        var y: CGFloat = 10
        for button in [favouritesButton] + railButtons {
            button.frame = NSRect(x: (width - 40) / 2, y: y, width: 40, height: 36)
            y += 36 + 6
        }
        rail.frame = NSRect(x: 0, y: 0, width: width, height: max(railScroll.frame.height, y + 4))
    }

    private func layoutRows() {
        let width = listScroll.frame.width
        var y: CGFloat = 6
        for (row, star) in zip(rows, stars) {
            row.frame = NSRect(x: 8, y: y, width: width - 16, height: ModelRow.height)
            star.frame = NSRect(x: row.frame.maxX - 32, y: y + (ModelRow.height - 30) / 2, width: 30, height: 30)
            y += ModelRow.height + 2
        }
        if rows.isEmpty {
            let size = empty.sizeThatFits(NSSize(width: width - 24, height: 200))
            empty.frame = NSRect(x: 12, y: 12, width: width - 24, height: ceil(size.height))
            y = 12 + ceil(size.height)
        }
        list.frame = NSRect(x: 0, y: 0, width: width, height: max(listScroll.frame.height, y + 6))
    }

    // MARK: Reasoning and Speed

    private var effortValues: [String] { (choice?.efforts.reversed() ?? []) + [""] }
    private var speedValues: [String] { [""] + speeds.map(\.id) }

    /// The bottom rail's height in the compact layout: Reasoning's row, and Speed's under it.
    private func optionsHeight(width: CGFloat) -> CGFloat {
        let reasoning: CGFloat = 8 + 14 + 6 + 24
        let speed: CGFloat = speeds.isEmpty ? 0 : 6 + 14 + 6 + 30
        return reasoning + speed + 8 + 1
    }

    private func buildOptions() {
        let key = (choice: choice?.id, effort: selection.effort, speed: selection.speed, compact: compact, width: options.frame.width)
        if let shown = shownOptions, shown.choice == key.choice, shown.effort == key.effort, shown.speed == key.speed,
           shown.compact == key.compact, shown.width == key.width { return }
        shownOptions = key
        options.subviews.forEach { $0.removeFromSuperview() }
        let accent = choice?.presentation(models: models).accent ?? Theme.secondaryInk
        func title(_ text: String) -> NSTextField {
            let label = Make.label(text, Theme.font(11, .semibold), Theme.secondaryInk)
            label.translatesAutoresizingMaskIntoConstraints = true
            options.addSubview(label)
            return label
        }
        let efforts = (choice?.efforts.isEmpty ?? true) ? [] : effortValues
        let effortRows = efforts.map { value in
            OptionRow(value: value, title: ChatSharedEffort.title(value), detail: "", glyph: .dot, accent: accent,
                      selected: selection.effort == value, label: "Reasoning: " + ChatSharedEffort.title(value), target: self, action: #selector(chooseEffort(_:)))
        }
        let speedRows = speeds.isEmpty ? [] : speedValues.map { value -> OptionRow in
            let option = speeds.first { $0.id == value }
            let name = option?.label ?? "Standard"
            return OptionRow(value: value, title: name, detail: compact ? "" : option?.detail ?? "", glyph: .speed(value), accent: accent,
                             selected: selection.speed == value, label: "Speed: " + name + (option.map { ", " + $0.detail } ?? ""),
                             target: self, action: #selector(chooseSpeed(_:)))
        }
        if compact {
            var y: CGFloat = 8
            title("Reasoning").frame = NSRect(x: 14, y: y, width: 200, height: 14)
            y += 20
            if effortRows.isEmpty {
                let none = Make.label("Provider default", Theme.font(11), Theme.secondaryInk)
                none.translatesAutoresizingMaskIntoConstraints = true
                none.frame = NSRect(x: 14, y: y + 5, width: 200, height: 14)
                options.addSubview(none)
            }
            var x: CGFloat = 14
            for row in effortRows {
                row.frame = NSRect(x: x, y: y, width: row.intrinsicContentSize.width, height: 24)
                options.addSubview(row)
                x += row.frame.width + 16
            }
            guard !speedRows.isEmpty else { return }
            y += 30
            title("Speed").frame = NSRect(x: 14, y: y, width: 200, height: 14)
            y += 20
            x = 14
            for row in speedRows {
                row.frame = NSRect(x: x, y: y, width: row.intrinsicContentSize.width, height: 24)
                options.addSubview(row)
                x += row.frame.width + 16
            }
            return
        }
        let width = options.frame.width - 20
        var y: CGFloat = 10
        title("Reasoning").frame = NSRect(x: 10, y: y, width: width, height: 14)
        y += 22
        if effortRows.isEmpty {
            let none = Make.label("Provider default", Theme.font(11), Theme.secondaryInk)
            none.translatesAutoresizingMaskIntoConstraints = true
            none.frame = NSRect(x: 10, y: y, width: width, height: 14)
            options.addSubview(none)
            y += 22
        }
        for row in effortRows {
            row.frame = NSRect(x: 10, y: y, width: width, height: 23)
            options.addSubview(row)
            y += 26
        }
        guard !speedRows.isEmpty else { return }
        let rule = RuleView()
        rule.frame = NSRect(x: 10, y: y + 2, width: width, height: 1)
        options.addSubview(rule)
        y += 11
        title("Speed").frame = NSRect(x: 10, y: y, width: width, height: 14)
        y += 20
        for row in speedRows {
            let height = row.intrinsicHeight(width: width)
            row.frame = NSRect(x: 10, y: y, width: width, height: height)
            options.addSubview(row)
            y += height + 2
        }
    }

    // MARK: Choosing

    private func change(_ next: PickerSelection) {
        guard next != selection else { return }
        selection = next
        rebuild()
        onChange?(next)
    }

    @objc private func chooseRow(_ sender: ModelRow) { choose(sender.choice) }

    /// The rail follows the chosen row's connection, for when the search is cleared.
    private func choose(_ row: CompanionPickerChoice) {
        provider = row.connectionID
        change(PickerSelection(choice: row.id, effort: ChatPickerList.effort(selection.effort, on: row),
                               speed: editsSpeed ? ChatPickerList.speed(selection.speed, on: row) : selection.speed))
    }

    @objc private func chooseProvider(_ sender: RailButton) {
        showsFavourites = sender.group == nil
        if let group = sender.group { provider = group }
        field.stringValue = ""
        rebuild()
        listScroll.contentView.scroll(to: .zero)
        listScroll.reflectScrolledClipView(listScroll.contentView)
    }

    @objc private func toggleFavourite(_ sender: GlyphButton) {
        guard let id = sender.identifier?.rawValue else { return }
        var bank = favourites
        bank.toggle(id)
        defaults.set(bank.data, forKey: ChatPickerFavourites.defaultsKey)
        rebuild()
    }

    @objc private func chooseEffort(_ sender: OptionRow) { change(PickerSelection(choice: selection.choice, effort: sender.value, speed: selection.speed)) }
    @objc private func chooseSpeed(_ sender: OptionRow) { change(PickerSelection(choice: selection.choice, effort: selection.effort, speed: sender.value)) }
    @objc private func refreshModels(_ sender: Any?) { onRefresh?() }

    /// The next or previous row in the list, kept in view.
    private func step(_ offset: Int) {
        let shown = visible
        guard !shown.isEmpty else { return }
        let current = shown.firstIndex { $0.id == selection.choice }
        let next = current.map { min(max(0, $0 + offset), shown.count - 1) } ?? (offset > 0 ? 0 : shown.count - 1)
        choose(shown[next])
        if let row = rows.first(where: { $0.choice.id == shown[next].id }) { list.scrollToVisible(row.frame.insetBy(dx: 0, dy: -6)) }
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

/// One connection on the provider rail: its mark, washed in its accent while chosen.
private final class RailButton: NSButton {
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

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        if selected {
            (presentation?.accent ?? favouriteInk).withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        if let presentation {
            ProviderMark.draw(presentation, in: NSRect(x: bounds.midX - 12, y: bounds.midY - 12, width: 24, height: 24))
        } else {
            let star = Symbols.tinted("star.fill", size: 19, weight: .medium, color: favouriteInk)
            star.draw(in: NSRect(x: bounds.midX - star.size.width / 2, y: bounds.midY - star.size.height / 2,
                                 width: star.size.width, height: star.size.height),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
}

/// One model in the list: its mark, its name, and under it the account and
/// context window; a bolt where it offers more speed, a tick when chosen.
private final class ModelRow: NSButton {
    static let height: CGFloat = 42
    let choice: CompanionPickerChoice
    private let presentation: Presentation
    private var selected = false
    private var speeds = false

    init(_ choice: CompanionPickerChoice, presentation: Presentation, target: AnyObject, action: Selector) {
        self.choice = choice
        self.presentation = presentation
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        setAccessibilityLabel(choice.label + ", " + choice.accountLabel)
    }
    required init?(coder: NSCoder) { nil }

    func show(selected: Bool, speeds: Bool) {
        guard selected != self.selected || speeds != self.speeds else { return }
        self.selected = selected
        self.speeds = speeds
        setAccessibilityValue(selected ? "Selected" : nil)
        toolTip = speeds && !choice.speedOptions.isEmpty ? "Offers " + choice.speedOptions.map(\.label).joined(separator: " and ") : nil
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        if selected {
            presentation.accent.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        ProviderMark.draw(presentation, in: NSRect(x: 8, y: bounds.midY - 7, width: 14, height: 14))
        var right = bounds.width - 36
        if selected {
            let tick = Symbols.tinted("checkmark", size: 10, weight: .semibold, color: presentation.accent)
            right -= tick.size.width
            tick.draw(in: NSRect(x: right, y: bounds.midY - tick.size.height / 2, width: tick.size.width, height: tick.size.height),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            right -= 7
        }
        if speeds, !choice.speedOptions.isEmpty {
            let bolt = Symbols.tinted("bolt.fill", size: 8, color: Theme.secondaryInk)
            right -= bolt.size.width
            bolt.draw(in: NSRect(x: right, y: bounds.midY - bolt.size.height / 2, width: bolt.size.width, height: bolt.size.height),
                      from: .zero, operation: .sourceOver, fraction: 0.7, respectFlipped: true, hints: nil)
            right -= 7
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let x: CGFloat = 8 + 14 + 7
        let name = NSAttributedString(string: choice.label, attributes: [.font: Theme.font(12, selected ? .medium : .regular),
                                                                         .foregroundColor: Theme.ink, .paragraphStyle: style])
        let detail = NSAttributedString(string: choice.accountLabel + (choice.context.map { " · \($0 / 1000)K" } ?? ""),
                                        attributes: [.font: Theme.font(10), .foregroundColor: Theme.secondaryInk, .paragraphStyle: style])
        name.draw(with: NSRect(x: x, y: 7, width: max(0, right - x), height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        detail.draw(with: NSRect(x: x, y: 24, width: max(0, right - x), height: 13), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// A reasoning effort or a speed: its mark, its name and, for a speed, what it costs.
private final class OptionRow: NSButton {
    enum Glyph { case dot, speed(String) }
    let value: String
    private let name: String
    private let detail: String
    private let glyph: Glyph
    private let accent: NSColor
    private let selected: Bool

    init(value: String, title: String, detail: String, glyph: Glyph, accent: NSColor, selected: Bool, label: String, target: AnyObject, action: Selector) {
        self.value = value
        name = title
        self.detail = detail
        self.glyph = glyph
        self.accent = accent
        self.selected = selected
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        self.title = ""
        setAccessibilityLabel(label)
        setAccessibilityValue(selected ? "Selected" : nil)
        translatesAutoresizingMaskIntoConstraints = true
    }
    required init?(coder: NSCoder) { nil }

    private var titleText: NSAttributedString {
        NSAttributedString(string: name, attributes: [.font: Theme.font(11, selected ? .semibold : .regular),
                                                       .foregroundColor: selected ? Theme.ink : Theme.secondaryInk])
    }
    private var detailText: NSAttributedString {
        NSAttributedString(string: detail, attributes: [.font: Theme.font(9.5), .foregroundColor: Theme.secondaryInk])
    }
    private var glyphWidth: CGFloat { if case .speed = glyph { return 14 } else { return 6 } }

    override var intrinsicContentSize: NSSize { NSSize(width: glyphWidth + 7 + ceil(titleText.size().width) + 2, height: 24) }

    func intrinsicHeight(width: CGFloat) -> CGFloat {
        guard !detail.isEmpty else { return 23 }
        let rect = detailText.boundingRect(with: NSSize(width: width - glyphWidth - 7, height: 100), options: [.usesLineFragmentOrigin])
        return 4 + 14 + 1 + ceil(rect.height) + 4
    }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        // SwiftUI's secondary at 55% for a speed's mark and 30% for an effort's dot.
        let tone = selected ? accent : Theme.ink.withAlphaComponent(0.33)
        let lineY: CGFloat = detail.isEmpty ? bounds.midY : 4 + 7
        switch glyph {
        case .dot:
            (selected ? accent : Theme.ink.withAlphaComponent(0.2)).setFill()
            NSBezierPath(ovalIn: NSRect(x: 0, y: lineY - 3, width: 6, height: 6)).fill()
        case .speed(let speed):
            if speed.isEmpty {
                tone.setFill()
                NSBezierPath(ovalIn: NSRect(x: 0, y: lineY - 3, width: 6, height: 6)).fill()
            } else {
                let bolt = Symbols.tinted("bolt.fill", size: 9, weight: .semibold, color: tone)
                for index in 0..<(speed == "ultrafast" ? 2 : 1) {
                    bolt.draw(in: NSRect(x: CGFloat(index) * 5, y: lineY - bolt.size.height / 2, width: bolt.size.width, height: bolt.size.height),
                              from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                }
            }
        }
        let x = glyphWidth + 7
        let text = titleText
        text.draw(at: NSPoint(x: x, y: lineY - text.size().height / 2))
        if !detail.isEmpty {
            detailText.draw(with: NSRect(x: x, y: lineY + 8, width: bounds.width - x, height: bounds.height - lineY - 8),
                            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}
