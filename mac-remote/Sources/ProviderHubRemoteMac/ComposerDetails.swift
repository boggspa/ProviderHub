import AppKit
import ProviderHubRemoteCore

final class WorkspaceFooter: NSStackView {
    var onShowChanges: (() -> Void)?
    var onComputer: (() -> Void)?
    var onWorkspace: (() -> Void)?
    private let computer = NSButton()
    private let place = NSButton()
    private let changes = NSButton()
    private(set) var folder = ""
    private(set) var git: CompanionGitSummary?

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        translatesAutoresizingMaskIntoConstraints = false
        changes.isBordered = false
        changes.target = self
        changes.action = #selector(openChanges)
        changes.setContentCompressionResistancePriority(.required, for: .horizontal)
        for button in [computer, place] {
            button.isBordered = false; button.font = Theme.font(11)
            button.contentTintColor = Theme.secondaryInk; button.lineBreakMode = .byTruncatingMiddle
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            button.target = self
        }
        computer.image = Symbols.image("laptopcomputer", size: 11); computer.imagePosition = .imageLeading
        computer.action = #selector(chooseComputer)
        place.action = #selector(chooseWorkspace)
        let icon = NSImageView(image: Symbols.image("folder", size: 11))
        icon.contentTintColor = Theme.secondaryInk
        [computer, icon, place, Make.spacer(), changes].forEach(addArrangedSubview)
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    func update(folder: String, git: CompanionGitSummary?) {
        guard folder != self.folder || git != self.git else { return }
        self.folder = folder
        self.git = git
        isHidden = folder.isEmpty && git == nil
        place.title = [folder.isEmpty ? "" : RemoteWorkspaceChoice.name(folder), git?.branch ?? ""]
            .filter { !$0.isEmpty }.joined(separator: "  ·  ")
        place.toolTip = folder == RemoteWorkspaceChoice.noFolder ? "No Folder" : folder
        changes.isHidden = git == nil
        if let git {
            let title = NSMutableAttributedString()
            func add(_ text: String, _ color: NSColor) {
                title.append(NSAttributedString(string: text, attributes: [.font: Theme.mono(11, .medium), .foregroundColor: color]))
            }
            add("\(git.files) \(git.files == 1 ? "file" : "files")  ", Theme.secondaryInk)
            add("+\(git.added)", Theme.gitAdded)
            add(" −\(git.deleted)", Theme.gitRemoved)
            if git.ahead > 0 { add("  ↑\(git.ahead)", Theme.gitAhead) }
            if let behind = git.behind, behind > 0 { add("  ↓\(behind)", Theme.gitBehind) }
            changes.attributedTitle = title
            changes.toolTip = git.explanation
            changes.setAccessibilityLabel("Show changes, " + title.string)
        }
    }

    func showHost(_ name: String, canPick: Bool) {
        computer.title = " " + name
        computer.toolTip = "Commands run on " + name + ". Choose a computer."
        computer.setAccessibilityLabel(computer.toolTip!)
        place.isEnabled = canPick
    }
    @objc private func chooseComputer() { onComputer?() }
    @objc private func chooseWorkspace() { onWorkspace?() }
    @objc private func openChanges() { onShowChanges?() }
}

final class ContextButton: NSButton {
    private(set) var context: CompanionContext?
    private var brands: [String: Presentation] = [:]
    private let panel = NSPopover()
    private var owner = ""

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(openContext)
        setAccessibilityRole(.popUpButton)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        panel.behavior = .transient
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: 26, height: 26) }

    func update(_ next: CompanionContext?, chat: String, brands: [String: Presentation]) {
        if chat != owner || next?.seats.isEmpty != false { panel.performClose(nil) }
        owner = chat
        guard context != next || self.brands != brands else { return }
        context = next
        self.brands = brands
        isHidden = next?.seats.isEmpty != false
        guard let next else { return }
        setAccessibilityLabel(next.title)
        setAccessibilityValue(next.total.readout)
        toolTip = next.title + " · " + next.total.readout
        needsDisplay = true
        if panel.isShown { populate(next) }
    }

    private static func ring(in rect: NSRect, fraction: Double, color: NSColor) {
        let circle = NSBezierPath(ovalIn: rect)
        color.withAlphaComponent(0.24).setStroke()
        circle.lineWidth = 2
        circle.stroke()
        if fraction > 0 {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: NSPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2,
                          startAngle: 90, endAngle: 90 - CGFloat(fraction * 360), clockwise: true)
            arc.lineCapStyle = .round
            arc.lineWidth = 2
            color.setStroke()
            arc.stroke()
        }
    }

    override var isFlipped: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        Self.ring(in: NSRect(x: bounds.midX - 7, y: bounds.midY - 7, width: 14, height: 14),
                  fraction: context?.total.fraction ?? 0, color: Theme.ink)
    }

    @objc private func openContext() {
        guard let context else { return }
        if panel.isShown { panel.performClose(nil); return }
        populate(context)
        panel.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
    }

    private func populate(_ context: CompanionContext) {
        let column = Column(spacing: 10, insets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14))
        var heading: [NSView] = [Make.label(context.title, Theme.font(13, .semibold)), Make.spacer()]
        if context.isTeam { heading.append(Make.label(context.total.readout, Theme.mono(11), Theme.secondaryInk)) }
        column.add(Make.stack(.horizontal, spacing: 6, heading))
        column.add(RuleView())
        for seat in context.seats {
            let brand = brands[seat.id] ?? Branding.presentation(route: seat.route, label: seat.model)
            let mark = NSImageView(image: ProviderMark.image(brand, size: 18))
            let fraction = seat.usage.fraction
            let color = fraction >= 0.95 ? Theme.failure : fraction >= 0.8 ? Theme.contextWarn : brand.accent
            let gauge = NSImageView(image: NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
                Self.ring(in: rect.insetBy(dx: 2, dy: 2), fraction: fraction, color: color)
                return true
            })
            let labels = Column(spacing: 2)
            labels.add(Make.label(seat.name, Theme.font(12, seat.working ? .semibold : .regular)))
            if !seat.model.isEmpty, seat.model != seat.name {
                labels.add(Make.label(seat.model, Theme.font(11), Theme.secondaryInk))
            }
            let count = Make.label(seat.usage.readout, Theme.mono(11), Theme.secondaryInk)
            count.setContentCompressionResistancePriority(.required, for: .horizontal)
            column.add(Make.stack(.horizontal, spacing: 8, [mark, gauge, labels, count]))
        }
        column.widthAnchor.constraint(equalToConstant: 320).isActive = true
        let height = ceil(column.fittingSize.height)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = height > 320
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = column
        column.setFrameSize(NSSize(width: 320, height: height))
        let vc = NSViewController()
        vc.view = scroll
        panel.contentViewController = vc
        panel.contentSize = NSSize(width: 320, height: min(height, 320))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, height - 320)))
    }
}
