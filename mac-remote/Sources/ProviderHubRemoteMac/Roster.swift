import AppKit
import ProviderHubRemoteCore

// The composer's roster on Provider Hub Remote: the chip in the composer's
// bottom row and what the roster picker (RosterPicker.swift) starts from and
// sends. The roster's rules and its wire are ProviderHubRemoteCore's
// (ChatPickerRules.swift, CompanionPicker.swift), shared with the Mac app and
// the iOS companion: one seat is a solo chat on that model, two or more a Team.

extension RemoteModel {
    /// The Mac's catalogue as the pickers list it.
    var pickerChoices: [CompanionPickerChoice] { models.map(CompanionPickerChoice.init) }

    /// The roster as the picker starts from it, read as the iOS companion reads it.
    var roster: ChatRosterState {
        CompanionRoster.state(team: team, configuration: configuration, models: models, runIsOpen: runIsOpen)
    }

    /// The Mac has bound this chat here and takes Team changes for it. A
    /// working Team still takes them, at each member's next safe point.
    var teamEditable: Bool { isConnected && controlSurfaceAvailable && selectionBound }

    /// Macs from options version 4 name the request each Team panel answers
    /// (`CompanionStore.controlRequests`); older ones do not.
    var teamAnswersNamed: Bool { (store.controls["options"]?["version"].int ?? 0) >= 4 }

    /// One seat without a Team is the chat's own model, effort and speed;
    /// anything else configures the Team, whose first member's model becomes
    /// the chat's own whether or not it is on (chat_team.configure).
    /// `answered` runs once the Mac has acknowledged a Team change, with its
    /// refusal when the command itself was refused, or else the request the
    /// Team host's verdict will name: that follows in its Team panel, which
    /// RosterPopover waits for. A model change answers at once and reports
    /// through the composer, as the Mac's own picker does.
    func commitRoster(_ commit: ChatRosterCommit, answered: @escaping (_ refusal: String?, _ request: String?) -> Void) {
        switch commit {
        case let .model(choice, effort, speed):
            configure(["choice": .string(choice), "effort": .string(effort), "speed": .string(speed)])
            answered(nil, nil)
        case let .team(enabled, seats, run):
            performControl("configure_team", ["enabled": .bool(enabled), "members": .array(CompanionRoster.members(seats)),
                                               "execution": CompanionRoster.execution(run)]) { [weak self] result in
                // The completion runs as the store takes the ack, so the last
                // acknowledged request is this one.
                if case .failure(let error) = result { answered(error.message, nil) } else { answered(nil, self?.store.lastAcknowledged) }
            }
        }
    }

    /// The chat's context in use against its model's window, for the ring the
    /// Mac draws before the turn time and the header's figure. It comes from
    /// `usage` on the Mac's configuration panel (Provider Hub 0.5.71 on); an
    /// older Mac sends none, and there is no ring. While a Team works the Mac
    /// rings each member instead, and the chat's own figure speaks for none of them.
    var contextUse: (used: Int, limit: Int)? {
        guard selectionBound, let used = configuration["usage"].optionalInt else { return nil }
        if team["enabled"].flag, runIsOpen || team["status"].text == "working" { return nil }
        let choice = configuration["choice"].text
        guard let limit = models.first(where: { $0["id"].text == choice })?["context"].optionalInt, limit > 0 else { return nil }
        return (used, limit)
    }

    /// A member's look: its own route, or before it has run, its chosen model's.
    func brand(member: RemoteValue) -> Presentation {
        let route = member["route"].text.isEmpty ? Branding.route(ofChoice: member["choice"].text) : member["route"].text
        return Branding.presentation(route: route, label: member["label"].text, models: models)
    }

    /// The roster chip for the chat on screen, as the Mac's: a solo chat's
    /// model with the account where its provider has several and the effort,
    /// then its speed; a Team's members in roster order, those working ringed
    /// in their accent. A solo chat's chip opens between turns, a Team's
    /// whenever the Mac takes Team changes for it.
    func rosterChip(_ chat: RemoteChat) -> ComposerState.Chip {
        var chip = ComposerState.Chip()
        let bound = selectionBound
        if bound, team["enabled"].flag {
            chip.members = members.map { brand(member: $0) }
            chip.working = members.map { $0["status"].text == "working" }
            chip.opens = teamEditable
            let names = members.map { $0["name"].text }.joined(separator: ", ")
            chip.help = "Team: " + names
            chip.value = "\(members.count) members: " + names
            return chip
        }
        let choice = bound ? configuration["choice"].text : ""
        let row = models.first { $0["id"].text == choice }
        chip.name = row?["label"].text ?? chat.displayModel
        chip.brand = Branding.presentation(route: choice.isEmpty ? chat.route ?? "" : Branding.route(ofChoice: choice), label: chip.name, models: models)
        let effort = bound ? configuration["effort"].text : ""
        let accounts = row.map { row in Set(models.filter { $0["provider"] == row["provider"] }.map { $0["accountLabel"].text }) } ?? []
        let details = [accounts.count > 1 ? row?["accountLabel"].text ?? "" : "", effort.isEmpty ? "" : ChatSharedEffort.title(effort)].filter { !$0.isEmpty }
        chip.detail = details.joined(separator: " · ")
        chip.speed = bound ? configuration["speed"].text : ""
        chip.opens = configurable && !models.isEmpty
        // Who serves it: the provider, then the account where that says more.
        let identity = row.map { CompanionPickerChoice(row: $0) }.map { row in
            row.accountLabel.isEmpty || row.accountLabel == row.connectionLabel ? row.connectionLabel : row.connectionLabel + " · " + row.accountLabel
        }
        chip.help = (identity ?? chip.name) + (runIsOpen ? ". The model can change once the chat is idle." : "")
        chip.value = ([chip.name] + details).joined(separator: ", ")
        return chip
    }
}

extension CompanionPickerChoice {
    /// The row's mark and accent.
    func presentation(models: [RemoteValue]) -> Presentation {
        Branding.presentation(route: row["route"].text, label: label, models: models)
    }
    /// The mark of the connection that serves it, for the provider rail.
    var connectionPresentation: Presentation {
        Branding.connection(row["connectionPresentation"], id: connectionID, label: connectionLabel)
    }
}

/// The roster chip. A solo chat shows its model: mark, name, then the account
/// where its provider has several and the effort, then speed and a chevron;
/// a Team shows its seats as one row of overlapping plates. A click opens the
/// roster picker. A solo chat mid-turn keeps the model it is using, so its
/// chip is a plain label until the turn ends; a working Team's chip still
/// opens, and its edits land at each member's next safe point.
final class RosterChip: NSButton {
    private(set) var chip = ComposerState.Chip()
    /// Words beside the mark; the composer drops them when its row is short.
    var labels = true { didSet { if labels != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?
    private static let pad: CGFloat = 7, gap: CGFloat = 5, plate: CGFloat = 20, shown = 5

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        setAccessibilityRole(.popUpButton)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { nil }

    func show(_ next: ComposerState.Chip) {
        guard next != chip else { return }
        chip = next
        toolTip = next.help
        setAccessibilityLabel(next.members.isEmpty ? "Model" : "Team")
        setAccessibilityValue(next.value)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    private var name: NSAttributedString {
        NSAttributedString(string: chip.name, attributes: [.font: Theme.font(12, .medium), .foregroundColor: Theme.ink])
    }
    private var detail: NSAttributedString {
        NSAttributedString(string: chip.detail, attributes: [.font: Theme.font(11), .foregroundColor: Theme.secondaryInk])
    }
    private var more: NSAttributedString? {
        chip.members.count > Self.shown ? NSAttributedString(string: "+\(chip.members.count - Self.shown)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: Theme.secondaryInk]) : nil
    }
    private var chevron: NSImage { Symbols.tinted("chevron.down", size: 7.5, weight: .semibold, color: Theme.secondaryInk) }

    /// Each piece's width, left to right, so drawing and measuring agree.
    private func pieces(labels: Bool) -> [CGFloat] {
        var widths: [CGFloat] = []
        if chip.members.isEmpty {
            widths.append(14)
            if labels, !chip.name.isEmpty { widths.append(ceil(name.size().width)) }
            if labels, !chip.detail.isEmpty { widths.append(ceil(detail.size().width)) }
            if !chip.speed.isEmpty { widths.append(chip.speed == "ultrafast" ? 15 : 9) }
        } else {
            let plates = min(chip.members.count, Self.shown)
            widths.append(Self.plate + CGFloat(plates - 1) * Self.plate * 0.7)
            if let more { widths.append(ceil(more.size().width) - Self.gap + Self.plate * 0.2) }
        }
        if chip.opens { widths.append(chevron.size.width) }
        return widths
    }

    private func width(labels: Bool) -> CGFloat {
        let widths = pieces(labels: labels)
        return Self.pad * 2 + widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * Self.gap
    }
    /// Its width with its words, whether or not it shows them now.
    var fullWidth: CGFloat { width(labels: true) }
    override var intrinsicContentSize: NSSize { NSSize(width: width(labels: labels), height: 26) }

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
        if chip.opens, hovered || isHighlighted {
            Theme.ink.withAlphaComponent(isHighlighted ? 0.12 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
        }
        var x = Self.pad
        let mid = bounds.midY
        func text(_ string: NSAttributedString) {
            let size = string.size()
            string.draw(at: NSPoint(x: x, y: mid - size.height / 2))
            x += ceil(size.width) + Self.gap
        }
        if chip.members.isEmpty {
            ProviderMark.draw(chip.brand, in: NSRect(x: x, y: mid - 7, width: 14, height: 14))
            x += 14 + Self.gap
            if labels, !chip.name.isEmpty { text(name) }
            if labels, !chip.detail.isEmpty { text(detail) }
            if !chip.speed.isEmpty {
                let bolt = Symbols.tinted("bolt.fill", size: 8, weight: .semibold, color: chip.brand.accent)
                let count = chip.speed == "ultrafast" ? 2 : 1
                for index in 0..<count {
                    bolt.draw(in: NSRect(x: x + CGFloat(index) * 6, y: mid - bolt.size.height / 2, width: bolt.size.width, height: bolt.size.height),
                              from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                }
                x += (count == 2 ? 15 : 9) + Self.gap
            }
        } else {
            // The first seat on top, as the roster reads left to right.
            let plates = min(chip.members.count, Self.shown)
            for index in stride(from: plates - 1, through: 0, by: -1) {
                let rect = NSRect(x: x + CGFloat(index) * Self.plate * 0.7, y: mid - Self.plate / 2, width: Self.plate, height: Self.plate)
                Theme.composerFill.setFill()
                let disc = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
                disc.fill()
                let working = chip.working.indices.contains(index) && chip.working[index]
                (working ? chip.members[index].accent : Theme.composerRim).setStroke()
                disc.lineWidth = working ? 1.5 : 1
                disc.stroke()
                ProviderMark.draw(chip.members[index], in: rect.insetBy(dx: 3.5, dy: 3.5))
            }
            x += Self.plate + CGFloat(plates - 1) * Self.plate * 0.7 + Self.gap
            if let more { x += Self.plate * 0.2 - Self.gap; text(more) }
        }
        if chip.opens {
            let image = chevron
            image.draw(in: NSRect(x: x, y: mid - image.size.height / 2 + 0.5, width: image.size.width, height: image.size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard chip.opens else { return false }
        return super.accessibilityPerformPress()
    }
}
