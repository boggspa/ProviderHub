import AppKit

// Settings (⌘,): the Mac app's Appearance settings that are this app's own
// (ChatAppearanceSettingsView), in the same three cards: Theme & Window,
// the seasonal touches and sky, and Typography. Custom Colours opens its
// own window (ColoursWindow.swift). Every control writes straight to the
// preference it shows, and the window follows a change made from the View
// menu while it is open.

/// A card on a pane: a rounded plate one step off the glass, as the Mac's hubCard.
final class SettingsCard: NSView {
    let column = Column(spacing: 12, insets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14))

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        embed(column)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.Radius.card, yRadius: Theme.Radius.card)
        Theme.Pane.card.setFill()
        shape.fill()
        shape.lineWidth = 0.5
        Theme.Pane.hairline.setStroke()
        shape.stroke()
    }

    /// The card's heading, as the Mac's 13-point semibold title.
    func heading(_ text: String) {
        column.add(Make.label(text, Theme.font(13, .semibold), Theme.ink))
    }

    /// A row: what it is and what it does on the left, its control on the right.
    @discardableResult
    func row(_ title: String, _ detail: NSTextField, control: NSView) -> NSView {
        let words = Column(spacing: 2)
        words.add(Make.label(title, Theme.font(12.5, .medium), Theme.ink))
        words.add(detail)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // The words take all the room the control leaves, so a wrapping
        // description is never squeezed to the width of its title.
        words.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = Make.stack(.horizontal, spacing: 12, [words, control])
        row.distribution = .fill
        column.add(row)
        return row
    }

    func rule() { column.add(RuleView()) }
}

/// A font as the Mac's Typography grid offers it: its name, and a check
/// while it is the one in use.
final class FontChip: NSButton {
    var on = false { didSet { needsDisplay = true } }
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(_ title: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 30).isActive = true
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
    override var title: String { didSet { needsDisplay = true; setAccessibilityLabel(title) } }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.Radius.row, yRadius: Theme.Radius.row)
        (on || hovered ? Theme.Pane.selection : Theme.Pane.raised).setFill()
        shape.fill()
        shape.lineWidth = on ? 1 : 0.5
        (on ? Theme.composerRimFocused : Theme.Pane.hairline).setStroke()
        shape.stroke()
        let label = NSAttributedString(string: title, attributes: [.font: Theme.font(12, on ? .semibold : .regular), .foregroundColor: Theme.ink])
        let size = label.size()
        let room = bounds.width - 20 - (on ? 16 : 0)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        NSAttributedString(string: title, attributes: [.font: Theme.font(12, on ? .semibold : .regular), .foregroundColor: Theme.ink, .paragraphStyle: style])
            .draw(with: NSRect(x: 10, y: (bounds.height - size.height) / 2, width: room, height: size.height), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if on {
            let check = Symbols.tinted("checkmark", size: 10, weight: .semibold, color: Theme.brand)
            check.draw(in: NSRect(x: bounds.width - 10 - check.size.width, y: (bounds.height - check.size.height) / 2,
                                  width: check.size.width, height: check.size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
    override func accessibilityValue() -> Any? { on ? "Selected" : nil }
}

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: SettingsWindowController?

    /// Opens Settings, or brings it forward.
    static func show() {
        let controller = shared ?? SettingsWindowController()
        shared = controller
        controller.refresh()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// Built without showing it, for snapshots and tests.
    static func make() -> SettingsWindowController { SettingsWindowController() }

    private let theme = NSSegmentedControl(labels: Appearance.Mode.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let surface = NSSegmentedControl(labels: ["Glass", "Opaque"], trackingMode: .selectOne, target: nil, action: nil)
    private let surfaceDetail = Make.label("", Theme.font(11), Theme.secondaryInk, lines: 0)
    private let coloursDetail = Make.label("", Theme.font(11), Theme.secondaryInk, lines: 0)
    private lazy var colours = Make.button("Customize Colours…", target: self, action: #selector(openColours(_:)))
    private let seasonal = NSSwitch()
    private let seasonalDetail = Make.label("", Theme.font(11), Theme.secondaryInk, lines: 0)
    private let season = NSSegmentedControl(labels: ChatSeasonChoice.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private var seasonRows: [NSView] = []
    private let sky = NSSwitch()
    private let skyDetail = Make.label("", Theme.font(11), Theme.secondaryInk, lines: 0)
    private var chips: [FontChip] = []
    private lazy var custom = FontChip("Custom…", target: self, action: #selector(customFont(_:)))
    private let size = NSSlider()
    private let points = NSTextField()
    private let step = NSStepper()
    private lazy var reset = Make.icon("arrow.counterclockwise", label: "Reset to 13 pt", target: self, action: #selector(resetSize(_:)))

    static let width: CGFloat = 560

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        super.init(window: window)
        window.title = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0))
            ? "Settings" : "Preferences"
        window.isReleasedWhenClosed = false
        window.backgroundColor = Theme.surface
        window.delegate = self
        build(in: window)
        for name in [Appearance.changed, Glass.changed, Effects.changed, Hues.changed, Typography.changed] {
            NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(changed(_:)),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        refresh()
        window.center()
    }
    required init?(coder: NSCoder) { nil }

    private func build(in window: NSWindow) {
        for control in [theme, surface, season] {
            control.target = self
            control.segmentStyle = .rounded
            control.controlSize = .small
        }
        theme.action = #selector(themeChosen(_:))
        surface.action = #selector(surfaceChosen(_:))
        season.action = #selector(seasonChosen(_:))
        for control in [size, points, step] as [NSControl] {
            control.target = self
            control.action = #selector(sizeChosen(_:))
            control.controlSize = .small
            control.setAccessibilityLabel("Text size in points")
        }
        size.minValue = Typography.sizeRange.lowerBound
        size.maxValue = Typography.sizeRange.upperBound
        size.widthAnchor.constraint(equalToConstant: 114).isActive = true
        step.minValue = size.minValue
        step.maxValue = size.maxValue
        step.increment = Typography.sizeStep
        step.valueWraps = false
        points.widthAnchor.constraint(equalToConstant: 46).isActive = true
        points.alignment = .right
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.maximumFractionDigits = 1
        points.formatter = formatter
        points.cell?.sendsActionOnEndEditing = true
        reset.toolTip = "Reset to 13 pt"
        for toggle in [seasonal, sky] { toggle.target = self; toggle.controlSize = .small }
        seasonal.action = #selector(seasonalToggled(_:))
        sky.action = #selector(skyToggled(_:))
        theme.setAccessibilityLabel("Theme")
        surface.setAccessibilityLabel("Window surface")
        season.setAccessibilityLabel("Season")
        seasonal.setAccessibilityLabel("Seasonal touches")
        sky.setAccessibilityLabel("Sky effects")
        colours.controlSize = .small

        let windowCard = SettingsCard()
        windowCard.heading("Theme & Window")
        windowCard.row("Theme", Make.label("Follow macOS or pin Light or Dark.", Theme.font(11), Theme.secondaryInk, lines: 0), control: theme)
        windowCard.rule()
        windowCard.row("Window surface", surfaceDetail, control: surface)
        windowCard.rule()
        windowCard.row("Custom Colours", coloursDetail, control: colours)

        let effectsCard = SettingsCard()
        effectsCard.row("Seasonal touches", seasonalDetail, control: seasonal)
        let seasonRule = RuleView()
        effectsCard.column.add(seasonRule)
        let seasonRow = effectsCard.row("Season", Make.label("Follow the calendar automatically or pin a seasonal theme.", Theme.font(11),
                                                             Theme.secondaryInk, lines: 0), control: season)
        seasonRows = [seasonRule, seasonRow]
        effectsCard.rule()
        effectsCard.row("Sky effects", skyDetail, control: sky)

        let typeCard = SettingsCard()
        typeCard.heading("Typography")
        typeCard.column.add(Make.label("Font", Theme.font(12.5, .medium), Theme.ink))
        chips = Typography.choices.map { choice in
            let chip = FontChip(choice.title, target: self, action: #selector(fontChosen(_:)))
            chip.identifier = NSUserInterfaceItemIdentifier(choice.id)
            return chip
        }
        let all = chips + [custom]
        for start in stride(from: 0, to: all.count, by: 3) {
            let row = Make.stack(.horizontal, spacing: 8, Array(all[start..<min(start + 3, all.count)]))
            row.distribution = .fillEqually
            typeCard.column.add(row)
        }
        typeCard.rule()
        typeCard.row("Text size", Make.label("Base reading size before the window's zoom.", Theme.font(11), Theme.secondaryInk, lines: 0),
                     control: Make.stack(.horizontal, spacing: 5, [size, points, Make.label("pt", Theme.font(11)), step, reset]))

        let column = Column(spacing: 14, insets: NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20))
        column.add(Make.label("Appearance", Theme.font(15, .semibold), Theme.ink))
        column.add(windowCard)
        column.add(effectsCard)
        column.add(typeCard)
        let content = FillView(Theme.pane)
        content.embed(column)
        GlassBackdrop(.pane).install(in: content)
        content.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        window.contentView = content
    }

    /// Every control as its preference stands now.
    func refresh() {
        theme.selectedSegment = Appearance.Mode.allCases.firstIndex(of: Appearance.mode) ?? 0
        surface.selectedSegment = Glass.preferred && !Glass.reducedTransparency ? 0 : 1
        surface.isEnabled = !Glass.reducedTransparency
        surfaceDetail.stringValue = Glass.reducedTransparency
            ? "Opaque while Reduce Transparency is on in Accessibility settings."
            : "Glass translucency or opaque window chrome."
        coloursDetail.stringValue = Hues.current.isDefault ? "Using default Light and Dark palette." : "Custom surface hues active."
        seasonal.state = Effects.seasonalEnabled ? .on : .off
        seasonalDetail.stringValue = Effects.seasonalEnabled
            ? (Effects.season.map { $0.summary } ?? "Falling snow, petals, fireflies or leaves, following the calendar.")
            : "Falling snow, petals, fireflies or leaves across the reading pane."
        season.selectedSegment = ChatSeasonChoice.allCases.firstIndex(of: Effects.choice) ?? 0
        seasonRows.forEach { $0.isHidden = !Effects.seasonalEnabled }
        sky.state = Effects.skyEnabled ? .on : .off
        skyDetail.stringValue = "Sun, moon, stars and drifting cloud behind your chats, following your clock."
        let selection = Typography.selection
        for chip in chips { chip.on = chip.identifier?.rawValue == selection }
        custom.on = selection == "custom"
        custom.title = Typography.customTitle
        size.doubleValue = Double(Typography.size)
        step.doubleValue = size.doubleValue
        points.doubleValue = size.doubleValue
        reset.isEnabled = size.doubleValue != Typography.defaultSize
        if let content = window?.contentView { window?.setContentSize(content.fittingSize) }
    }

    @objc private func changed(_ note: Notification) { refresh() }

    @objc private func themeChosen(_ sender: NSSegmentedControl) {
        guard Appearance.Mode.allCases.indices.contains(sender.selectedSegment) else { return }
        Appearance.mode = Appearance.Mode.allCases[sender.selectedSegment]
    }
    @objc private func surfaceChosen(_ sender: NSSegmentedControl) { Glass.preferred = sender.selectedSegment == 0 }
    @objc private func openColours(_ sender: Any?) { ColoursWindowController.show() }
    @objc private func seasonalToggled(_ sender: NSSwitch) { Effects.seasonalEnabled = sender.state == .on }
    @objc private func seasonChosen(_ sender: NSSegmentedControl) {
        guard ChatSeasonChoice.allCases.indices.contains(sender.selectedSegment) else { return }
        Effects.choice = ChatSeasonChoice.allCases[sender.selectedSegment]
    }
    @objc private func skyToggled(_ sender: NSSwitch) { Effects.skyEnabled = sender.state == .on }
    @objc private func fontChosen(_ sender: FontChip) {
        guard let id = sender.identifier?.rawValue else { return }
        Typography.selection = id
    }
    @objc private func customFont(_ sender: Any?) { FontPanelController.shared.show() }
    @objc private func sizeChosen(_ sender: NSControl) {
        if sender === points && points.stringValue.isEmpty { refresh(); return }
        let value = Typography.readingSize(sender.doubleValue)
        if value == Double(Typography.size) { refresh() } else { Typography.size = CGFloat(value) }
    }

    @objc private func resetSize(_ sender: Any?) { Typography.size = CGFloat(Typography.defaultSize) }

    // MARK: Test access

    var shown: (theme: String, surface: String, font: String, size: String) {
        (theme.label(forSegment: theme.selectedSegment) ?? "", surface.label(forSegment: surface.selectedSegment) ?? "",
         (chips + [custom]).first(where: \.on)?.title ?? "", points.stringValue + " pt")
    }
}
