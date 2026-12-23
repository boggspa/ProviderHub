import AppKit
import ProviderHubRemoteCore

// The Tasks part of the window, as the Mac's Tasks tab draws it
// (ChatTasksBoard.swift): one card per Team in even columns, or one Team
// opened out into lanes. Cards and lanes are drawn, not laid out, so a board
// of a dozen Teams costs no auto layout; only their buttons are views.

// MARK: - Drawing helpers

/// Text measured and drawn in a box, wrapped to a number of lines.
enum TaskText {
    static func lineHeight(_ font: NSFont) -> CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: font)) }

    static func width(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The height `text` takes at `width`, at most `lines` lines.
    static func height(_ text: String, _ font: NSFont, width: CGFloat, lines: Int) -> CGFloat {
        guard !text.isEmpty, width > 4 else { return 0 }
        // Counted in whole lines of the height `draw` gives each, so the box
        // it is drawn in always holds the last of them.
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: style]
        let bound = (text as NSString).boundingRect(with: NSSize(width: width, height: 10_000), options: [.usesLineFragmentOrigin], attributes: attributes)
        let one = ("Xg" as NSString).boundingRect(with: NSSize(width: 10_000, height: 10_000), options: [.usesLineFragmentOrigin], attributes: attributes)
        let count = max(1, Int((bound.height / max(1, one.height)).rounded()))
        return lineHeight(font) * CGFloat(min(count, lines))
    }

    static func draw(_ text: String, _ font: NSFont, _ color: NSColor, in rect: NSRect, lines: Int = 1, middle: Bool = false) {
        guard rect.width > 4, !text.isEmpty else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = lines == 1 ? (middle ? .byTruncatingMiddle : .byTruncatingTail) : .byWordWrapping
        // Drawn lines run a fraction of a point past the layout manager's
        // line height; under half a line more holds them and never a whole extra one.
        let box = NSRect(x: rect.minX, y: rect.minY, width: rect.width,
                         height: min(rect.height, lineHeight(font) * CGFloat(lines)) + lineHeight(font) * 0.4)
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
            .draw(with: box, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// The pieces every card, lane and sheet draws.
enum TaskPaint {
    /// A seat's look: its route, or before it has run, its chosen model's.
    static func brand(_ seat: RemoteBoardSeat, models: [RemoteValue]) -> Presentation {
        let route = seat.route.isEmpty ? Branding.route(ofChoice: seat.choice) : seat.route
        return Branding.presentation(route: route, label: modelLabel(seat, models: models), models: models)
    }

    /// The catalogue's name for a seat's model: its choice's, else its route's.
    static func modelLabel(_ seat: RemoteBoardSeat, models: [RemoteValue]) -> String {
        let route = seat.route.isEmpty ? Branding.route(ofChoice: seat.choice) : seat.route
        return (models.first { $0["id"].text == seat.choice } ?? models.first { $0["route"].text == route })?["label"].text ?? ""
    }

    /// A task's state mark, centred on `centre`.
    static func glyph(_ status: String, accent: NSColor? = nil, centre: NSPoint, size: CGFloat = 11) {
        let image = Symbols.tinted(TaskStatus.symbol(status), size: size, color: TaskStatus.color(status, accent: accent))
        image.draw(in: NSRect(x: centre.x - image.size.width / 2, y: centre.y - image.size.height / 2, width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    static func symbol(_ name: String, size: CGFloat, color: NSColor, centre: NSPoint) {
        let image = Symbols.tinted(name, size: size, color: color)
        image.draw(in: NSRect(x: centre.x - image.size.width / 2, y: centre.y - image.size.height / 2, width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// A folder chip; returns its width.
    @discardableResult
    static func folder(_ name: String, at origin: NSPoint, draw: Bool = true) -> CGFloat {
        let font = Theme.font(11)
        let width = 6 + 12 + 4 + min(140, TaskText.width(name, font)) + 6
        guard draw else { return width }
        let rect = NSRect(x: origin.x, y: origin.y, width: width, height: 20)
        Theme.raised.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        symbol("folder", size: 9.5, color: Theme.secondaryInk, centre: NSPoint(x: rect.minX + 12, y: rect.midY))
        TaskText.draw(name, font, Theme.secondaryInk, in: NSRect(x: rect.minX + 22, y: rect.midY - 7.5, width: width - 28, height: 15))
        return width
    }

    static let approvalTitles = [("manual", "Manual"), ("accept_edits", "Accept Edits"), ("yolo", "YOLO")]
    static func approvalTitle(_ mode: String) -> String { approvalTitles.first { $0.0 == mode }?.1 ?? "Manual" }

    /// The approval mode as the composer's pill shows it, its colour on the
    /// dot; quiet unless it is YOLO. Drawn ending at `right`; returns its width.
    @discardableResult
    static func approval(_ mode: String, right: CGFloat, middle: CGFloat) -> CGFloat {
        let title = approvalTitle(mode), font = Theme.font(11)
        let width = 6 + 5 + TaskText.width(title, font)
        let accent = Theme.approvalColor(mode)
        accent.setFill()
        NSBezierPath(ovalIn: NSRect(x: right - width, y: middle - 3, width: 6, height: 6)).fill()
        TaskText.draw(title, font, mode == "yolo" ? accent : Theme.secondaryInk, in: NSRect(x: right - width + 11, y: middle - 7.5, width: width, height: 15))
        return width
    }

    /// How a Team's seats split between writers and reviewers, in one quiet
    /// capsule (the Mac's ChatTasksRolesChip). Drawn ending at `right`;
    /// returns its width.
    @discardableResult
    static func roles(_ seats: [RemoteBoardSeat], right: CGFloat, middle: CGFloat, draw: Bool = true) -> CGFloat {
        let label = BoardRoles.label(seats), font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        let width = ceil(7 + TaskText.width(label, font) + 7)
        guard draw else { return width }
        let rect = NSRect(x: right - width, y: middle - 9, width: width, height: 18)
        let capsule = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: 9, yRadius: 9)
        capsule.lineWidth = 0.5
        Theme.rim.setStroke()
        capsule.stroke()
        TaskText.draw(label, font, Theme.secondaryInk, in: NSRect(x: rect.minX + 7, y: middle - 7, width: width - 12, height: 14))
        return width
    }

    /// A Team's marks as the composer's roster chip draws them: one plate per
    /// seat, a working seat ringed in its accent. Returns the width.
    @discardableResult
    static func stack(_ seats: [RemoteBoardSeat], models: [RemoteValue], at origin: NSPoint, size: CGFloat, draw: Bool = true) -> CGFloat {
        let shown = Array(seats.prefix(5)), step = (size * 0.62).rounded()
        let width = shown.isEmpty ? 0 : size + CGFloat(shown.count - 1) * step
        guard draw else { return width + (seats.count > 5 ? 20 : 0) }
        for (index, seat) in shown.enumerated().reversed() {
            let rect = NSRect(x: origin.x + CGFloat(index) * step, y: origin.y, width: size, height: size)
            let brand = brand(seat, models: models)
            Theme.composerFill.setFill()
            NSBezierPath(ovalIn: rect).fill()
            let rim = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            rim.lineWidth = seat.isWorking ? 1.5 : 1
            (seat.isWorking ? brand.accent : Theme.composerRim).setStroke()
            rim.stroke()
            let mark = (size * 0.62).rounded()
            ProviderMark.draw(brand, in: NSRect(x: rect.midX - mark / 2, y: rect.midY - mark / 2, width: mark, height: mark))
        }
        if seats.count > 5 {
            TaskText.draw("+\(seats.count - 5)", Theme.font(10.5), Theme.secondaryInk,
                          in: NSRect(x: origin.x + width + 4, y: origin.y + size / 2 - 7, width: 20, height: 14))
            return width + 20
        }
        return width
    }

    /// The Team's one state in a capsule: working in its first working
    /// member's accent, waiting on the user in the approval blue, failed in
    /// red, queued and idle quietly. Drawn ending at `right`; returns its
    /// rect, so a spinner can be redrawn in it.
    @discardableResult
    static func state(_ team: RemoteBoardTeam, models: [RemoteValue], right: CGFloat, middle: CGFloat, draw: Bool = true) -> NSRect {
        let (label, tone, mark) = stateLook(team, models: models)
        let font = Theme.font(11, .medium)
        let width = 8 + (mark.isEmpty ? 0 : 15) + TaskText.width(label, font) + 8
        let rect = NSRect(x: right - width, y: middle - 10, width: width, height: 20)
        guard draw else { return rect }
        (tone?.withAlphaComponent(0.16) ?? Theme.raised).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
        var x = rect.minX + 8
        if mark == "spinner" {
            Spinner.draw(in: NSRect(x: x, y: middle - 5.5, width: 11, height: 11), color: tone ?? Theme.secondaryInk)
            x += 15
        } else if !mark.isEmpty {
            symbol(mark, size: 9.5, color: tone ?? Theme.secondaryInk, centre: NSPoint(x: x + 5.5, y: middle))
            x += 15
        }
        TaskText.draw(label, font, tone == nil ? Theme.secondaryInk : Theme.ink, in: NSRect(x: x, y: middle - 7.5, width: rect.maxX - x - 4, height: 15))
        return rect
    }

    static func stateLook(_ team: RemoteBoardTeam, models: [RemoteValue]) -> (label: String, tone: NSColor?, mark: String) {
        switch team.state {
        case .working:
            let seat = team.members.first(where: \.isWorking)
            return ("Working", seat.map { brand($0, models: models).accent } ?? Theme.secondaryInk, "spinner")
        case .needsApproval: return ("Needs approval", Theme.approvalManual, "hand.raised.fill")
        case .failed: return ("Failed", Theme.failure, "exclamationmark.triangle.fill")
        case .queued: return ("Queued", nil, "")
        case .idle: return team.finished ? ("Done", Theme.added, "checkmark") : ("Idle", nil, "")
        }
    }

    /// "1 of 3 done · 2m", or what a queued Team waits for.
    static func progress(_ team: RemoteBoardTeam, now: Date = Date()) -> String {
        let count = team.tasks.isEmpty ? "No tasks yet" : "\(team.done) of \(team.tasks.count) done"
        let when = team.state == .queued ? "starts when a slot frees" : team.updated.map { ChatRailTime.short(Date(timeIntervalSince1970: $0), now: now) } ?? ""
        return when.isEmpty ? count : count + " · " + when
    }
}

/// "Open in Code ↗": the way from the board to the thread where a Team works.
final class OpenInCodeButton: NSButton {
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?
    init(team name: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        self.target = target; self.action = action
        isBordered = false
        title = ""
        toolTip = "Open \(name)'s thread in Code"
        setAccessibilityLabel("Open \(name) in Code")
    }
    required init?(coder: NSCoder) { nil }
    static let size = NSSize(width: 96, height: 22)
    override var intrinsicContentSize: NSSize { Self.size }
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
        if hovered {
            Theme.raised.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        let text = NSAttributedString(string: "Open in Code ↗", attributes: [.font: Theme.font(11), .foregroundColor: Theme.secondaryInk])
        let size = text.size()
        text.draw(at: NSPoint(x: bounds.maxX - 6 - size.width, y: (bounds.height - size.height) / 2))
    }
}

/// How a Team's seats split between writers and reviewers (the Mac's
/// ChatTasksRoles). A seat's responsibility is free text, so a seat reviews
/// when its line opens with a review word and writes otherwise: a reading,
/// not a setting.
enum BoardRoles {
    private static let reviewWords: Set<String> = ["review", "reviews", "reviewer", "reviewers", "reviewing", "audit", "auditor", "qa", "verify"]

    static func counts(_ seats: [RemoteBoardSeat]) -> (writers: Int, reviewers: Int) {
        var writers = 0, reviewers = 0
        for seat in seats {
            let first = (seat.responsibility ?? "").lowercased().split(whereSeparator: { !$0.isLetter }).first.map(String.init) ?? ""
            if reviewWords.contains(first) { reviewers += 1 } else { writers += 1 }
        }
        return (writers, reviewers)
    }

    static func label(_ seats: [RemoteBoardSeat]) -> String {
        let (writers, reviewers) = counts(seats)
        return "\(writers) writer\(writers == 1 ? "" : "s") · \(reviewers) reviewer\(reviewers == 1 ? "" : "s")"
    }

    /// Shown for a Team of two or more, once the Mac sends each seat's
    /// responsibility (extension 10); before that every seat would read as a writer.
    static func shows(_ seats: [RemoteBoardSeat]) -> Bool { seats.count > 1 && seats.allSatisfy { $0.responsibility != nil } }
}

/// A Team's menu, as the Mac's ChatTasksTeamMenu: open it out (from its
/// card), its thread in Code, the tasks it holds sent now, and off the board.
enum TeamMenu {
    static func make(_ team: RemoteBoardTeam, expand: (() -> Void)?, open: (() -> Void)?, sendNow: (() -> Void)?,
                     remove: (() -> Void)?) -> NSMenu {
        let menu = NSMenu(title: team.title)
        func add(_ title: String, _ run: (() -> Void)?, tip: String? = nil) {
            guard let run else { return }
            let action = RailMenuAction(run)
            let item = NSMenuItem(title: title, action: #selector(RailMenuAction.fire(_:)), keyEquivalent: "")
            item.target = action
            // The item keeps its action alive while the menu is up.
            item.representedObject = action
            item.toolTip = tip
            menu.addItem(item)
        }
        add("Open the Team", expand)
        add("Open in Code", open)
        if team.held > 0 {
            add(team.held == 1 ? "Send the waiting task now" : "Send the \(team.held) waiting tasks now", sendNow,
                tip: "Post the tasks given from the board to the Team now, without waiting for the board to start it.")
        }
        if remove != nil, !menu.items.isEmpty { menu.addItem(.separator()) }
        add("Remove from Board", remove, tip: "The chat and its tasks stay as they are in Code.")
        return menu
    }
}

// MARK: - A Team's card

/// A Team on the board: its marks, name and state; its folders and approval
/// mode; each member with the task in hand; what is left unassigned; the
/// approval it waits on, answered here; its progress and the way to Code.
final class TeamCard: NSView {
    let team: RemoteBoardTeam
    private let models: [RemoteValue]
    var onExpand: (() -> Void)?
    var onOpen: (() -> Void)?
    var onDecide: ((Bool) -> Void)?
    /// Send the waiting tasks now and Remove from Board, from the card's menu.
    var onSendNow: (() -> Void)?
    var onRemove: (() -> Void)?
    /// An Inbox task dropped on the card is given to the Team.
    private(set) lazy var drops = TaskDropState(self)
    private lazy var deny = PillButton("Deny", target: self, action: #selector(denyPressed(_:)))
    private lazy var allow = PillButton("Allow once", filled: true, target: self, action: #selector(allowPressed(_:)))
    private lazy var open = OpenInCodeButton(team: team.title, target: self, action: #selector(openPressed(_:)))
    private var stateRect = NSRect.zero

    init(_ team: RemoteBoardTeam, models: [RemoteValue]) {
        self.team = team
        self.models = models
        super.init(frame: .zero)
        for view in [deny, allow, open] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = true; addSubview(view) }
        let asks = Self.showsApproval(team)
        deny.isHidden = !asks; allow.isHidden = !asks
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(team.title)
        if team.state == .working { Spinner.shared.add(self) { [weak self] in self?.stateRect ?? .zero } }
        _ = drops
    }
    required init?(coder: NSCoder) { nil }
    deinit { Spinner.shared.remove(self) }

    override var isFlipped: Bool { true }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { drops.entered(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { drops.entered(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { drops.exited() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { drops.perform(sender) }

    /// The Team's menu, as the Mac's card offers it on a right click.
    override func menu(for event: NSEvent) -> NSMenu? {
        TeamMenu.make(team, expand: onExpand, open: onOpen, sendNow: onSendNow, remove: onRemove)
    }

    private static let pad: CGFloat = 14
    private static func showsApproval(_ team: RemoteBoardTeam) -> Bool { team.state == .needsApproval && team.approval != nil }

    // The approval's heading and the action, as Code's docked card says them.
    private static func approvalParts(_ approval: RemoteBoardApproval) -> (heading: String, command: String) {
        let lines = approval.summary.components(separatedBy: "\n")
        let first = lines.first ?? ""
        if first.hasPrefix("Run in "), lines.count > 1 {
            let folder = folderLabel(String(first.dropFirst(7)).trimmingCharacters(in: CharacterSet(charactersIn: ": ")))
            return ("asks to run in " + folder, lines.dropFirst().joined(separator: "\n"))
        }
        return ("asks: " + first.trimmingCharacters(in: CharacterSet(charactersIn: ":")), approval.summary)
    }

    /// The card's height at `width`, which the board's columns balance on.
    static func height(_ team: RemoteBoardTeam, width: CGFloat) -> CGFloat {
        var y = pad + 20 + 8 + 20 + 12
        y += CGFloat(max(1, team.members.count)) * 19 + CGFloat(max(0, team.members.count - 1)) * 7
        let unassigned = team.unassigned.count
        if unassigned > 0 { y += 14 + 14 + CGFloat(min(2, unassigned)) * 21 + (unassigned > 2 ? 18 : 0) }
        if showsApproval(team), let approval = team.approval {
            let command = approvalParts(approval).command
            y += 12 + 1 + 12 + 16 + 8 + TaskText.height(command, Theme.mono(11), width: width - pad * 2 - 18, lines: 3) + 14 + 8 + 26
        }
        y += 12 + 22 + pad
        return ceil(y)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        let footer = bounds.height - Self.pad - 22
        open.frame = NSRect(x: bounds.width - Self.pad - OpenInCodeButton.size.width + 6, y: footer, width: OpenInCodeButton.size.width, height: 22)
        let buttons = footer - 12 - 26
        let allowWidth = allow.intrinsicContentSize.width, denyWidth = deny.intrinsicContentSize.width
        allow.frame = NSRect(x: bounds.width - Self.pad - allowWidth, y: buttons, width: allowWidth, height: 26)
        deny.frame = NSRect(x: allow.frame.minX - 8 - denyWidth, y: buttons, width: denyWidth, height: 26)
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.Radius.card, yRadius: Theme.Radius.card)
        Theme.card.setFill()
        shape.fill()
        shape.lineWidth = team.state == .needsApproval ? 1 : 0.5
        (team.state == .needsApproval ? Theme.approvalManual.withAlphaComponent(0.45) : Theme.hairline).setStroke()
        shape.stroke()

        let pad = Self.pad, inner = bounds.width - pad * 2
        var y = pad
        // Marks, name and state.
        let stackWidth = TaskPaint.stack(team.members, models: models, at: NSPoint(x: pad, y: y), size: 20)
        stateRect = TaskPaint.state(team, models: models, right: bounds.width - pad, middle: y + 10)
        TaskText.draw(team.title, Theme.font(13, .semibold), Theme.ink,
                      in: NSRect(x: pad + stackWidth + 8, y: y + 2, width: stateRect.minX - 6 - (pad + stackWidth + 8), height: 17))
        y += 28
        // Folders, then the roles and the approval mode; the roles give way
        // where the first folder would not fit beside them.
        let approvalWidth = TaskPaint.approval(team.approvalMode, right: bounds.width - pad, middle: y + 10)
        var trailing = approvalWidth
        if BoardRoles.shows(team.members) {
            let rolesWidth = TaskPaint.roles(team.members, right: 0, middle: 0, draw: false)
            let first = team.folders.first.map { TaskPaint.folder($0.name, at: .zero, draw: false) } ?? 0
            if pad + first + 10 + rolesWidth + 8 + approvalWidth <= bounds.width - pad {
                TaskPaint.roles(team.members, right: bounds.width - pad - approvalWidth - 8, middle: y + 10)
                trailing += 8 + rolesWidth
            }
        }
        var x = pad
        for (index, folder) in team.folders.prefix(2).enumerated() {
            let width = TaskPaint.folder(folder.name, at: .zero, draw: false)
            guard x + width < bounds.width - pad - trailing - 10 else { break }
            TaskPaint.folder(folder.name, at: NSPoint(x: x, y: y))
            x += width + 6
            if index == 1, team.folders.count > 2 {
                TaskText.draw("+\(team.folders.count - 2)", Theme.font(11), Theme.secondaryInk, in: NSRect(x: x, y: y + 2.5, width: 30, height: 15))
            }
        }
        y += 20 + 12
        // Each member with the task in hand.
        if team.members.isEmpty {
            TaskText.draw("No members yet", Theme.font(12), Theme.secondaryInk, in: NSRect(x: pad, y: y + 1.5, width: inner, height: 16))
            y += 19
        }
        for (index, seat) in team.members.enumerated() {
            if index > 0 { y += 7 }
            memberRow(seat, y: y)
            y += 19
        }
        // What is left for whoever is free.
        let unassigned = team.unassigned
        if !unassigned.isEmpty {
            y += 14
            TaskText.draw("Unassigned · \(unassigned.count)", Theme.font(11, .semibold), Theme.secondaryInk, in: NSRect(x: pad, y: y, width: inner, height: 14))
            y += 14
            for task in unassigned.prefix(2) {
                y += 6
                TaskPaint.glyph(task.status, centre: NSPoint(x: pad + 7, y: y + 7.5))
                TaskText.draw(task.title, Theme.font(12), Theme.secondaryInk, in: NSRect(x: pad + 22, y: y, width: inner - 22, height: 15))
                y += 15
            }
            if unassigned.count > 2 {
                y += 3
                TaskText.draw("\(unassigned.count - 2) more", Theme.font(11), Theme.secondaryInk, in: NSRect(x: pad + 22, y: y, width: inner - 22, height: 15))
                y += 15
            }
        }
        // The approval it waits on.
        if Self.showsApproval(team), let approval = team.approval {
            y += 12
            NSRect(x: pad, y: y, width: inner, height: 1).paint(Theme.hairline)
            y += 13
            let parts = Self.approvalParts(approval)
            var left = pad
            if let seat = team.members.first(where: { $0.name == approval.member }) {
                ProviderMark.draw(TaskPaint.brand(seat, models: models), in: NSRect(x: left, y: y + 1.5, width: 13, height: 13))
                left += 19
                let name = NSAttributedString(string: seat.name, attributes: [.font: Theme.font(12, .semibold), .foregroundColor: Theme.ink])
                name.draw(at: NSPoint(x: left, y: y))
                left += ceil(name.size().width) + 6
            }
            TaskText.draw(parts.heading, Theme.font(12), Theme.secondaryInk, in: NSRect(x: left, y: y, width: bounds.width - pad - left, height: 16))
            y += 16 + 8
            let commandHeight = TaskText.height(parts.command, Theme.mono(11), width: inner - 18, lines: 3)
            let well = NSRect(x: pad, y: y, width: inner, height: commandHeight + 14)
            Theme.raised.setFill()
            NSBezierPath(roundedRect: well, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row).fill()
            TaskText.draw(parts.command, Theme.mono(11), Theme.ink, in: well.insetBy(dx: 9, dy: 7), lines: 3)
        }
        // Progress, and the way to Code.
        let footer = bounds.height - pad - 22
        TaskText.draw(TaskPaint.progress(team), Theme.font(11), Theme.secondaryInk,
                      in: NSRect(x: pad, y: footer + 3.5, width: inner - OpenInCodeButton.size.width, height: 15))
        drops.drawRing(in: bounds, radius: Theme.Radius.card)
    }

    /// The member, then the task it holds, or why it stopped, or what it last
    /// finished; then how many more it has queued.
    private func memberRow(_ seat: RemoteBoardSeat, y: CGFloat) {
        let pad = Self.pad
        let brand = TaskPaint.brand(seat, models: models)
        ProviderMark.draw(brand, in: NSRect(x: pad, y: y + 2.5, width: 14, height: 14))
        TaskText.draw(seat.name, Theme.font(12, .medium), Theme.ink, in: NSRect(x: pad + 22, y: y + 1.5, width: 58, height: 16))
        let held = team.tasks(of: seat.id).filter { !$0.done }
        let current = held.first { $0.status == "in_progress" } ?? held.first { $0.status == "blocked" || $0.status == "paused" } ?? held.first
        let finished = team.tasks(of: seat.id).filter(\.done).max { ($0.completedAt ?? $0.updated ?? 0) < ($1.completedAt ?? $1.updated ?? 0) }
        let more = max(0, held.count - 1)
        let moreWidth: CGFloat = more > 0 ? 24 : 0
        let x = pad + 22 + 58 + 8, width = bounds.width - pad - moreWidth - x
        if seat.status == "error", !seat.failure.isEmpty {
            TaskPaint.symbol("exclamationmark.triangle.fill", size: 9.5, color: Theme.failure, centre: NSPoint(x: x + 6, y: y + 9.5))
            TaskText.draw(seat.failure, Theme.font(12), Theme.failure, in: NSRect(x: x + 18, y: y + 1.5, width: width - 18, height: 16))
        } else if let task = current ?? finished {
            TaskPaint.glyph(task.status, accent: seat.isWorking ? brand.accent : nil, centre: NSPoint(x: x + 6, y: y + 9.5))
            TaskText.draw(task.title, Theme.font(12), task.status == "in_progress" ? Theme.ink : Theme.secondaryInk,
                          in: NSRect(x: x + 18, y: y + 1.5, width: width - 18, height: 16))
        } else {
            TaskText.draw("No task yet", Theme.font(12), Theme.secondaryInk, in: NSRect(x: x, y: y + 1.5, width: width, height: 16))
        }
        if more > 0 {
            TaskText.draw("+\(more)", NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), Theme.secondaryInk,
                          in: NSRect(x: bounds.width - pad - 20, y: y + 2.5, width: 20, height: 14))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onExpand?() }
    }
    override func accessibilityPerformPress() -> Bool { onExpand?(); return true }

    @objc private func denyPressed(_ sender: Any?) { onDecide?(false) }
    @objc private func allowPressed(_ sender: Any?) { onDecide?(true) }
    @objc private func openPressed(_ sender: Any?) { onOpen?() }

    /// For tests: what the card says, row by row.
    var shown: [String] {
        var rows = [team.title + " · " + TaskPaint.stateLook(team, models: models).label]
        for seat in team.members {
            let held = team.tasks(of: seat.id).filter { !$0.done }
            rows.append(seat.name + ": " + (seat.status == "error" && !seat.failure.isEmpty ? seat.failure : held.first?.title ?? "No task yet"))
        }
        if !team.unassigned.isEmpty { rows.append("Unassigned · \(team.unassigned.count)") }
        if !deny.isHidden { rows.append("Deny | Allow once") }
        rows.append(TaskPaint.progress(team))
        return rows
    }
}

// MARK: - One Team opened out

/// A lane of the opened-out Team: Unassigned, or one member with its tasks
/// grouped by state. Its task cards take a right click to reassign them.
final class TaskLane: NSView, NSDraggingSource {
    enum Kind: Equatable { case unassigned, member(RemoteBoardSeat) }
    let kind: Kind
    private let team: RemoteBoardTeam
    private let models: [RemoteValue]
    /// Only a member's tasks, without the lane's card or its member heading:
    /// the inspector's Team section, under that member's own card.
    let bare: Bool
    var onAddTask: (() -> Void)?
    /// A task moved to a member ("" for Unassigned), taken back to the Inbox, or deleted.
    var onAssign: ((RemoteTaskItem, String) -> Void)?
    var onTakeBack: ((RemoteTaskItem) -> Void)?
    var onDelete: ((RemoteTaskItem) -> Void)?
    /// A held task's words, edited in the task sheet.
    var onEdit: ((RemoteTaskItem) -> Void)?
    /// Post the Team's held tasks now.
    var onSendNow: (() -> Void)?
    /// The inspector's: a task's status set, or context pinned to it.
    var onStatus: ((RemoteTaskItem, String) -> Void)?
    var onPin: ((RemoteTaskItem, TaskPin) -> Void)?
    /// What the inspector offers to pin: the chat's Blackboard posts and files, and its to-dos.
    var pins: [TaskPin] = []
    /// Status and pins are the chat's own controls: only the inspector offers them.
    var annotates = false
    /// A task dropped here: given to this lane's member, or moved to it.
    private(set) lazy var drops = TaskDropState(self)
    private var pressed: (point: NSPoint, task: RemoteTaskItem)?
    private lazy var add = TextButton("Task", symbol: "plus", inset: 4, target: self, action: #selector(addPressed(_:)))
    /// "+ Task", for a popover to hang from.
    var addButton: NSView { add }
    private var taskRects: [(NSRect, RemoteTaskItem)] = []

    init(_ kind: Kind, team: RemoteBoardTeam, models: [RemoteValue], bare: Bool = false) {
        self.kind = kind; self.team = team; self.models = models; self.bare = bare
        super.init(frame: .zero)
        if kind == .unassigned {
            add.translatesAutoresizingMaskIntoConstraints = true
            add.toolTip = "Write a task for this Team"
            addSubview(add)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        if case .member(let seat) = kind { setAccessibilityLabel(seat.name) } else { setAccessibilityLabel("Unassigned tasks") }
        _ = drops
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    /// The member this lane stands for: its id, or "" for Unassigned.
    var owner: String { if case .member(let seat) = kind { return seat.id }; return "" }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { drops.entered(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { drops.entered(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { drops.exited() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { drops.perform(sender) }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    // An open task can be dragged onto another lane of its Team.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if taskRects.isEmpty { measure(width: bounds.width, draw: false) }
        pressed = taskRects.first { $0.0.contains(point) && $0.1.isOpen }.map { (point, $0.1) }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let pressed, let rect = taskRects.first(where: { $0.1.id == pressed.task.id })?.0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - pressed.point.x, point.y - pressed.point.y) > 4 else { return }
        self.pressed = nil
        TaskDrag(pressed.task, team: team.chat).begin(from: self, rect: rect, event: event)
    }
    override func mouseUp(with event: NSEvent) { pressed = nil }

    private static let pad: CGFloat = 12
    private static let note = "Members take these as they finish their own. Drag one onto a member to assign it."

    private var groups: [(String, [RemoteTaskItem])] {
        switch kind {
        case .unassigned: return [("", team.unassigned)]
        case .member(let seat):
            let rows = team.tasks(of: seat.id)
            return [("In progress", rows.filter { $0.status == "in_progress" }),
                    ("Needs attention", rows.filter { $0.status == "blocked" || $0.status == "paused" }),
                    ("Queued", rows.filter { $0.status == "pending" }),
                    ("Completed", rows.filter(\.done))].filter { !$0.1.isEmpty }
        }
    }

    private static func taskHeight(_ task: RemoteTaskItem, width: CGFloat) -> CGFloat {
        if task.done { return 26 }
        var height = 7 + max(15, TaskText.height(task.title, Theme.font(12, .medium), width: width - 16 - 18, lines: 3))
        if !task.detail.isEmpty { height += 4 + TaskText.height(task.detail, Theme.font(11), width: width - 16 - 18, lines: 2) }
        if !task.references.isEmpty || task.pins > 0 { height += 4 + 14 }
        return ceil(height + 7)
    }

    static func height(_ kind: Kind, team: RemoteBoardTeam, width: CGFloat, bare: Bool = false) -> CGFloat {
        let lane = TaskLane(kind, team: team, models: [], bare: bare)
        return lane.measure(width: width)
    }

    /// Lays the lane out at `width`; draws when `draw` is set.
    @discardableResult
    private func measure(width: CGFloat, draw: Bool = false) -> CGFloat {
        let pad = bare ? 0 : Self.pad, inner = width - pad * 2
        var y = pad
        taskRects = []
        if bare, case .member = kind {
            // Under the member's card: its tasks, or nothing at all.
            guard !groups.isEmpty else { return 0 }
        } else {
        switch kind {
        case .unassigned:
            if draw {
                TaskText.draw("Unassigned · \(team.unassigned.count)", Theme.font(12, .semibold), Theme.ink, in: NSRect(x: pad, y: y + 2, width: inner - 50, height: 16))
            }
            y += 20 + 8
            if team.unassigned.isEmpty {
                if draw { TaskText.draw("Nothing waiting.", Theme.font(10.5), Theme.secondaryInk, in: NSRect(x: pad, y: y, width: inner, height: 14)) }
                y += 14 + 8
            }
        case .member(let seat):
            let brand = TaskPaint.brand(seat, models: models)
            if draw {
                ProviderMark.draw(brand, in: NSRect(x: pad, y: y + 1, width: 16, height: 16))
                let label = BoardMemberChip.look(seat)
                let chipWidth = 8 + TaskText.width(label.0, Theme.font(10.5, .medium)) + 8
                let chip = NSRect(x: width - pad - chipWidth, y: y, width: chipWidth, height: 18)
                (label.1?.withAlphaComponent(0.16) ?? Theme.raised).setFill()
                NSBezierPath(roundedRect: chip, xRadius: 9, yRadius: 9).fill()
                TaskText.draw(label.0, Theme.font(10.5, .medium), label.1 ?? Theme.secondaryInk, in: chip.insetBy(dx: 8, dy: 2))
                TaskText.draw(seat.name, Theme.font(13, .semibold), Theme.ink, in: NSRect(x: pad + 22, y: y + 1, width: chip.minX - pad - 28, height: 17))
                let model = TaskPaint.modelLabel(seat, models: models)
                TaskText.draw(model, Theme.font(11), Theme.secondaryInk, in: NSRect(x: pad, y: y + 21, width: inner, height: 15))
                if seat.status == "error", !seat.failure.isEmpty {
                    TaskText.draw(seat.failure, Theme.font(11), Theme.failure, in: NSRect(x: pad, y: y + 38, width: inner, height: 30), lines: 2)
                }
            }
            y += 38
            if seat.status == "error", !seat.failure.isEmpty { y += TaskText.height(seat.failure, Theme.font(11), width: inner, lines: 2) + 4 }
            if draw { NSRect(x: pad, y: y + 2, width: inner, height: 1).paint(Theme.hairline) }
            y += 12
            if groups.isEmpty {
                if draw { TaskText.draw("No tasks yet", Theme.font(10.5), Theme.secondaryInk, in: NSRect(x: pad, y: y, width: inner, height: 14)) }
                y += 14 + 4
            }
        }
        }
        let accent: NSColor? = { if case .member(let seat) = kind, seat.isWorking { return TaskPaint.brand(seat, models: models).accent }; return nil }()
        for (title, rows) in groups {
            if !title.isEmpty {
                if draw { TaskText.draw(title, Theme.font(10, .semibold), Theme.secondaryInk, in: NSRect(x: pad, y: y, width: inner, height: 13)) }
                y += 13 + 6
            }
            for task in rows {
                let height = Self.taskHeight(task, width: inner)
                let rect = NSRect(x: pad, y: y, width: inner, height: height)
                taskRects.append((rect, task))
                if draw { drawTask(task, in: rect, accent: title == "In progress" ? accent : nil) }
                y += height + 6
            }
            y += 4
        }
        if bare, case .member = kind { return ceil(max(0, y - 10)) }
        if kind == .unassigned {
            let height = TaskText.height(Self.note, Theme.font(10.5), width: inner, lines: 3)
            if draw { TaskText.draw(Self.note, Theme.font(10.5), Theme.secondaryInk, in: NSRect(x: pad, y: y, width: inner, height: height), lines: 3) }
            y += height
        }
        return ceil(y + pad)
    }

    private func drawTask(_ task: RemoteTaskItem, in rect: NSRect, accent: NSColor?) {
        let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: Theme.Radius.row, yRadius: Theme.Radius.row)
        let tone = task.done ? nil : TaskStatus.tone(task.status)
        if !task.done { Theme.raised.setFill(); shape.fill() }
        if let tone { tone.withAlphaComponent(0.10).setFill(); shape.fill() }
        shape.lineWidth = 0.5
        (tone?.withAlphaComponent(0.55) ?? Theme.secondaryInk.withAlphaComponent(task.done ? 0.12 : 0.2)).setStroke()
        shape.stroke()
        let left = rect.minX + 8 + 18, width = rect.width - 16 - 18
        if task.done {
            TaskPaint.glyph(task.status, centre: NSPoint(x: rect.minX + 14, y: rect.midY))
            TaskText.draw(task.title, Theme.font(12), Theme.secondaryInk, in: NSRect(x: left, y: rect.midY - 8, width: width, height: 16))
            return
        }
        var y = rect.minY + 7
        TaskPaint.glyph(task.status, accent: accent, centre: NSPoint(x: rect.minX + 14, y: y + 8))
        let titleHeight = max(15, TaskText.height(task.title, Theme.font(12, .medium), width: width, lines: 3))
        TaskText.draw(task.title, Theme.font(12, .medium), Theme.ink, in: NSRect(x: left, y: y, width: width, height: titleHeight), lines: 3)
        y += titleHeight
        if !task.detail.isEmpty {
            let height = TaskText.height(task.detail, Theme.font(11), width: width, lines: 2)
            TaskText.draw(task.detail, Theme.font(11), Theme.secondaryInk, in: NSRect(x: left, y: y + 4, width: width, height: height), lines: 2)
            y += 4 + height
        }
        if !task.references.isEmpty || task.pins > 0 {
            TaskMeta.draw(task, at: NSPoint(x: left, y: y + 4), width: width, showsAge: false)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if bare, case .member = kind {
            measure(width: bounds.width, draw: true)
            drops.drawRing(in: bounds, radius: Theme.Radius.row)
            return
        }
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.Radius.card, yRadius: Theme.Radius.card)
        Theme.card.setFill()
        shape.fill()
        var working: NSColor?
        if case .member(let seat) = kind, seat.isWorking { working = TaskPaint.brand(seat, models: models).accent }
        shape.lineWidth = working == nil ? 0.5 : 1
        (working?.withAlphaComponent(0.55) ?? Theme.hairline).setStroke()
        shape.stroke()
        measure(width: bounds.width, draw: true)
        drops.drawRing(in: bounds, radius: Theme.Radius.card)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        let size = add.intrinsicContentSize
        add.frame = NSRect(x: bounds.width - Self.pad - size.width + 4, y: Self.pad, width: size.width, height: 20)
    }

    // A task's menu: who holds it, and for one given from the board and not
    // yet posted, back to the Inbox or away.
    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        if taskRects.isEmpty { measure(width: bounds.width, draw: false) }
        guard let task = taskRects.first(where: { $0.0.contains(point) })?.1 else { return nil }
        return menu(for: task)
    }

    func menu(for task: RemoteTaskItem) -> NSMenu {
        let menu = NSMenu(title: task.title)
        let assign = NSMenuItem(title: "Assign to", action: nil, keyEquivalent: "")
        let people = NSMenu(title: "Assign to")
        for (id, name) in [("", "Unassigned")] + team.members.map({ ($0.id, $0.name) }) {
            let item = NSMenuItem(title: name, action: #selector(assignChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [task.id, id]
            item.state = task.owner == id ? .on : .off
            people.addItem(item)
        }
        assign.submenu = people
        menu.addItem(assign)
        if annotates {
            let status = NSMenuItem(title: "Status", action: nil, keyEquivalent: "")
            let states = NSMenu(title: "Status")
            for state in TaskStatus.order {
                let item = NSMenuItem(title: TaskStatus.label(state), action: #selector(statusChosen(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = [task.id, state]; item.state = task.status == state ? .on : .off
                states.addItem(item)
            }
            status.submenu = states
            menu.addItem(status)
            let pin = NSMenuItem(title: task.pins > 0 ? "Pin (\(task.pins) pinned)" : "Pin", action: nil, keyEquivalent: "")
            let choices = NSMenu(title: "Pin")
            var kind = ""
            for (index, choice) in pins.enumerated() {
                if choice.kind != kind {
                    if !kind.isEmpty { choices.addItem(.separator()) }
                    kind = choice.kind
                    let heading = NSMenuItem(title: choice.heading, action: nil, keyEquivalent: "")
                    heading.isEnabled = false
                    choices.addItem(heading)
                }
                let item = NSMenuItem(title: choice.label, action: #selector(pinChosen(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = [task.id, "\(index)"]
                choices.addItem(item)
            }
            if pins.isEmpty {
                let none = NSMenuItem(title: "Nothing to pin: open the To-dos or the Blackboard first", action: nil, keyEquivalent: "")
                none.isEnabled = false
                choices.addItem(none)
            }
            pin.submenu = choices
            pin.toolTip = "Links context to the task so whoever holds it next starts from it. Unpin in Provider Hub on your Mac."
            menu.addItem(pin)
        }
        if task.isHeld, task.status == "pending" {
            menu.addItem(.separator())
            let edit = NSMenuItem(title: "Edit Task…", action: #selector(editChosen(_:)), keyEquivalent: "")
            edit.target = self; edit.representedObject = task.id
            menu.addItem(edit)
            let send = NSMenuItem(title: "Send Held Tasks Now", action: #selector(sendNowChosen(_:)), keyEquivalent: "")
            send.target = self
            send.toolTip = "Posts every task given to this Team and not yet sent, without waiting for the board."
            menu.addItem(send)
            let back = NSMenuItem(title: "Take Back to Inbox", action: #selector(takeBackChosen(_:)), keyEquivalent: "")
            back.target = self; back.representedObject = task.id
            menu.addItem(back)
            let delete = NSMenuItem(title: "Delete Task", action: #selector(deleteChosen(_:)), keyEquivalent: "")
            delete.target = self; delete.representedObject = task.id
            menu.addItem(delete)
        }
        return menu
    }

    private func task(_ id: Any?) -> RemoteTaskItem? { team.tasks.first { $0.id == id as? String } }
    @objc private func statusChosen(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2, let task = task(pair[0]) else { return }
        onStatus?(task, pair[1])
    }
    @objc private func pinChosen(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2, let task = task(pair[0]),
              let index = Int(pair[1]), pins.indices.contains(index) else { return }
        onPin?(task, pins[index])
    }
    @objc private func editChosen(_ sender: NSMenuItem) { if let task = task(sender.representedObject) { onEdit?(task) } }
    @objc private func sendNowChosen(_ sender: Any?) { onSendNow?() }

    @objc private func assignChosen(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2, let task = team.tasks.first(where: { $0.id == pair[0] }) else { return }
        onAssign?(task, pair[1])
    }
    @objc private func takeBackChosen(_ sender: NSMenuItem) {
        if let task = team.tasks.first(where: { $0.id == sender.representedObject as? String }) { onTakeBack?(task) }
    }
    @objc private func deleteChosen(_ sender: NSMenuItem) {
        if let task = team.tasks.first(where: { $0.id == sender.representedObject as? String }) { onDelete?(task) }
    }
    @objc private func addPressed(_ sender: Any?) { onAddTask?() }

    /// For tests: the lane's tasks as listed.
    var listed: [String] { groups.flatMap { $0.1.map(\.title) } }
}

/// A member's state as the inspector's chip says it.
enum BoardMemberChip {
    static func look(_ seat: RemoteBoardSeat) -> (String, NSColor?) {
        switch seat.status {
        case "working": return ("Working", Theme.contextWarn)
        case "error": return ("Failed", Theme.failure)
        case "needs_input": return ("Needs input", Theme.contextWarn)
        case "queued": return ("Queued", nil)
        case "done", "complete", "completed": return ("Done", Theme.added)
        case "": return ("Idle", nil)
        default: return (seat.status.prefix(1).uppercased() + seat.status.dropFirst().replacingOccurrences(of: "_", with: " "), nil)
        }
    }
}

/// A task's references as quiet counts, then the folder it is about and its age.
enum TaskMeta {
    static func text(_ task: RemoteTaskItem, showsWorkspace: Bool = false, showsAge: Bool = true, now: Date = Date()) -> String {
        [showsWorkspace ? task.workspace?.name : nil,
         showsAge ? task.updated.map { ChatRailTime.short(Date(timeIntervalSince1970: $0), now: now) } : nil].compactMap { $0 }.joined(separator: " · ")
    }

    static func draw(_ task: RemoteTaskItem, at origin: NSPoint, width: CGFloat, showsWorkspace: Bool = false, showsAge: Bool = true) {
        var x = origin.x
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let images = task.images, others = task.references.count - images
        for (symbol, count) in [("photo", images), ("link", others), ("pin", task.pins)] where count > 0 {
            TaskPaint.symbol(symbol, size: 9.5, color: Theme.secondaryInk, centre: NSPoint(x: x + 6, y: origin.y + 7))
            TaskText.draw("\(count)", font, Theme.secondaryInk, in: NSRect(x: x + 14, y: origin.y, width: 20, height: 14))
            x += 14 + TaskText.width("\(count)", font) + 8
        }
        let place = text(task, showsWorkspace: showsWorkspace, showsAge: showsAge)
        TaskText.draw(place, Theme.font(11), Theme.secondaryInk, in: NSRect(x: x, y: origin.y, width: origin.x + width - x, height: 14))
    }
}

// MARK: - The board

/// What the Tasks part's header and pane show and do.
struct BoardState: Equatable {
    var board: RemoteTasksBoard?
    var models: [RemoteValue] = []
    var connected = false
    var available = false
    var railVisible = true
    /// The Mac takes extension 10's board edits: the archive's Clear, and a
    /// Team's own folders taken away.
    var edits = false
}

/// A chat's leading lane on the board, or all its lanes in the detail view.
final class ChatActivityCard: NSView {
    let thread: RemoteChatActivity
    var onExpand: (() -> Void)?
    var onOpen: (() -> Void)?

    init(_ thread: RemoteChatActivity, expanded: Bool, width: CGFloat, showsFolder: Bool = true) {
        self.thread = thread
        super.init(frame: .zero)
        let pad: CGFloat = 12, inner = max(1, width - 2 * pad)
        let column = Column(spacing: 5)
        let title: NSView
        if expanded { title = Make.label(thread.title, Theme.font(14, .semibold)) }
        else {
            let button = NSButton(title: thread.title + " ›", target: self, action: #selector(details))
            button.isBordered = false
            button.font = Theme.font(13, .semibold)
            button.lineBreakMode = .byTruncatingTail
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            button.toolTip = "Show task activity for \(thread.title)"
            title = button
        }
        let open = OpenInCodeButton(team: thread.title, target: self, action: #selector(openChat))
        column.add(Make.stack(.horizontal, spacing: 6, [title, Make.spacer(), open]))
        let metadata = [thread.stateLabel, showsFolder ? thread.folders.first?.name ?? "" : "", Theme.relativeTime(thread.updated)].filter { !$0.isEmpty }
        column.add(Make.label(metadata.joined(separator: " · "), Theme.font(11), Theme.secondaryInk))
        for lane in expanded ? thread.lanes : Array(thread.lanes.prefix(1)) {
            let summary = "\(lane.name) · \(lane.progress) · \(TaskStatus.label(lane.status))"
            column.add(Make.label(summary, Theme.font(11), Theme.secondaryInk))
            let label = Make.label(lane.title, Theme.font(12), lines: expanded ? 0 : 2)
            label.preferredMaxLayoutWidth = inner
            column.add(label)
        }
        addSubview(column)
        column.widthAnchor.constraint(equalToConstant: inner).isActive = true
        column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad).isActive = true
        column.topAnchor.constraint(equalTo: topAnchor, constant: pad).isActive = true
        frame.size = NSSize(width: width, height: ceil(column.fittingSize.height) + 2 * pad)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        Theme.card.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.card, yRadius: Theme.Radius.card).fill()
    }
    @objc private func details() { onExpand?() }
    @objc private func openChat() { onOpen?() }
}

/// The board's pane: the header band on glass, then every Team's card in
/// even columns on the transcript's paper, or one Team opened out.
final class TasksBoardView: FillView {
    var onToggleRail: (() -> Void)?
    var onNewTask: ((_ team: String?) -> Void)?
    var onOpenInCode: ((String) -> Void)?
    var onDecide: ((RemoteBoardTeam, Bool) -> Void)?
    var onLimit: ((Int?) -> Void)?
    var onAssign: ((RemoteBoardTeam, RemoteTaskItem, String) -> Void)?
    var onTakeBack: ((RemoteBoardTeam, RemoteTaskItem) -> Void)?
    var onDelete: ((RemoteBoardTeam, RemoteTaskItem) -> Void)?
    /// An Inbox task dropped on a Team or one of its lanes: task, Team, member ("" for anyone).
    var onGive: ((String, String, String) -> Void)?
    var onEdit: ((RemoteBoardTeam, RemoteTaskItem) -> Void)?
    var onSendNow: ((RemoteBoardTeam) -> Void)?
    var onRemove: ((RemoteBoardTeam) -> Void)?
    /// The archive asked for again (the header's back closes it).
    var onArchiveRefresh: (() -> Void)?
    /// Clear… in the archive: the window asks first, then empties it.
    var onClearArchive: (() -> Void)?
    /// A Team's own folders after one is taken away (team_folders).
    var onTeamFolders: ((RemoteBoardTeam, [String]) -> Void)?
    /// A project's to-do opened, or deleted from its menu.
    var onOpenTask: ((RemoteTaskItem) -> Void)?
    var onDeleteTask: ((RemoteTaskItem) -> Void)?
    /// The project shown alone changed; nil shows them all.
    var onChoose: ((String?) -> Void)?
    /// The Team opened out, if any.
    private(set) var expanded: String?
    /// The archive on show: nil while the board shows; empty rows while loading or empty.
    private(set) var archive: (rows: [RemoteArchivedTask], loading: Bool)?
    /// The project the board is narrowed to, or from a Mac that sends no projects the folder.
    private(set) var folder: String?
    /// Projects folded to their headers, and those whose idle and finished
    /// work is flipped from how it starts: folded on the whole board, open
    /// where the project is shown alone. This Mac's own, never sent.
    private(set) var foldedProjects = Set(UserDefaults.standard.stringArray(forKey: "tasksFoldedProjects") ?? [])
    private var quietFlipped: Set<String> = []
    private var showsAllCalls = false

    let header = TasksHeader()
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private var state = BoardState()
    private var drawnKey: (BoardState, String?, String?, CGFloat)?

    init() {
        super.init(Theme.paper)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.paper
        addSubview(scroll)
        addSubview(header)
        header.onToggleRail = { [weak self] in self?.onToggleRail?() }
        header.onBack = { [weak self] in self?.expand(nil) }
        header.onFolder = { [weak self] folder in
            self?.choose(folder)
        }
        header.onLimit = { [weak self] in self?.onLimit?($0) }
        header.onNewTask = { [weak self] in self?.onNewTask?(nil) }
    }
    required init?(coder: NSCoder) { nil }

    func update(_ next: BoardState) {
        state = next
        if let expanded, next.board?.contains(chat: expanded) != true { self.expanded = nil }
        if let folder, next.board?.filters.contains(where: { $0.path == folder }) != true { self.folder = nil; onChoose?(nil) }
        header.update(next, expanded: expanded, folder: folder, archive: archive != nil)
        rebuild()
    }

    /// Shows one project alone, or (nil) all of them, on the board.
    func choose(_ id: String?) {
        folder = id
        expanded = nil
        archive = nil
        header.update(state, expanded: nil, folder: folder, archive: false)
        scroll.contentView.scroll(to: .zero)
        rebuild(force: true)
        onChoose?(folder)
    }

    /// Opens one Team out, or (nil) goes back to the board; either leaves the archive.
    func expand(_ chat: String?) {
        expanded = chat
        archive = nil
        header.update(state, expanded: chat, folder: folder, archive: archive != nil)
        scroll.contentView.scroll(to: .zero)
        rebuild(force: true)
    }

    /// Shows the archive: `rows` newest first, or nil to go back to the board.
    func showArchive(_ rows: [RemoteArchivedTask]?, loading: Bool = false) {
        archive = rows.map { ($0, loading) }
        if rows != nil { expanded = nil }
        header.update(state, expanded: nil, folder: folder, archive: archive != nil)
        scroll.contentView.scroll(to: .zero)
        rebuild(force: true)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        // As Code's header: 36 high, its controls on the traffic lights' row.
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 36)
        scroll.frame = NSRect(x: 0, y: 36, width: bounds.width, height: max(0, bounds.height - 36))
        rebuild()
    }

    private func rebuild(force: Bool = false) {
        let width = scroll.contentSize.width
        guard width > 0 else { return }
        if !force, let drawn = drawnKey, drawn.0 == state, drawn.1 == expanded, drawn.2 == folder, drawn.3 == width { return }
        drawnKey = (state, expanded, folder, width)
        document.subviews.forEach { $0.removeFromSuperview() }
        var height: CGFloat
        if let archive {
            height = layoutArchive(archive.rows, loading: archive.loading, width: width)
        } else if let board = state.board, let chat = expanded, let team = board.team(chat) {
            height = layoutTeam(team, width: width)
        } else if let chat = expanded, let thread = state.board?.thread(chat) {
            height = addActivity(thread, expanded: true, y: 20, width: width)
            if thread.truncated { height = addNote(Self.truncatedNote, y: height, width: width) }
        } else if let board = state.board {
            height = layoutBoard(board, width: width)
        } else {
            height = layoutEmpty(width: width)
        }
        height = max(height, scroll.contentSize.height)
        document.frame = NSRect(x: 0, y: 0, width: width, height: height)
    }

    private func layoutEmpty(width: CGFloat) -> CGFloat {
        let title = state.available ? (state.connected ? "Loading the board…" : "Your Mac is offline") : "Tasks needs a newer Provider Hub"
        let detail = state.available ? "Teams and the tasks you give them appear here." : "Update Provider Hub on your Mac to give tasks to Teams from here."
        let column = Column(spacing: 6)
        column.add(Make.label(title, Theme.font(15, .semibold), Theme.ink), fill: false)
        column.add(Make.label(detail, Theme.font(12), Theme.secondaryInk, lines: 0), fill: false)
        column.alignment = .centerX
        column.translatesAutoresizingMaskIntoConstraints = true
        column.frame = NSRect(x: 20, y: 120, width: width - 40, height: 60)
        document.addSubview(column)
        return 240
    }

    /// The board by project: what needs the user, then each project's cards,
    /// its to-dos, and its idle and finished work in one line.
    private func layoutProjects(_ board: RemoteTasksBoard, _ sections: [RemoteTasksBoard.Section], width: CGFloat) -> CGFloat {
        let inner = width - 40
        var y: CGFloat = 16
        func line(_ kind: BoardLine.Kind, _ title: String, detail: String = "", trailing: String = "", inset: CGFloat = 0, _ press: @escaping () -> Void) {
            let view = BoardLine(kind, title, detail: detail, trailing: trailing)
            view.onPress = press
            view.frame = NSRect(x: 20 + inset, y: y, width: inner - 2 * inset, height: BoardLine.height(kind))
            document.addSubview(view)
            y = view.frame.maxY
        }
        // Shown alone, a project's own cards say what needs the user; the
        // strip then has only what the other projects would hide.
        let own = Set(sections.first { $0.id == folder }?.calls.map(\.id) ?? [])
        let calls = board.calls.filter { !own.contains($0.card.id) }
        if !calls.isEmpty {
            let plate = BoardCallPlate(), top = y
            document.addSubview(plate)
            y += 4
            for call in showsAllCalls ? calls : Array(calls.prefix(3)) {
                line(.call(symbol: call.card.callSymbol), call.card.title, detail: call.card.call ?? "", trailing: call.project, inset: 4) { [weak self] in
                    self?.expand(call.card.id)
                }
            }
            if calls.count > 3 {
                line(.more, showsAllCalls ? "Show fewer" : "\(calls.count - 3) more", inset: 4) { [weak self] in
                    self?.showsAllCalls.toggle()
                    self?.rebuild(force: true)
                }
            }
            y += 4
            plate.frame = NSRect(x: 20, y: top, width: inner, height: y - top)
            y += 16
        }
        let shown = sections.filter { folder == nil || $0.id == folder }
        if shown.contains(where: { !$0.live.isEmpty }) {
            document.addSubview(TasksKey(frame: NSRect(x: 20, y: y, width: inner, height: 16)))
            y += 28
        }
        for section in shown {
            let id = section.id, alone = folder != nil
            let onlyQuiet = section.live.isEmpty && section.inbox.isEmpty
            let quietOpen = quietFlipped.contains((alone ? "alone/" : "board/") + id) != alone
            let open = alone || (onlyQuiet ? quietOpen : !foldedProjects.contains(id))
            if !alone {
                line(.project(open: open), section.project.name, detail: section.summary) { [weak self] in
                    if onlyQuiet { self?.flipQuiet(id) } else { self?.fold(id, open) }
                }
                y += 12
            }
            guard open else { y += 6; continue }
            if !section.live.isEmpty { y = layoutCards(section.live, from: y, width: width, showsFolder: false) }
            if !section.inbox.isEmpty {
                let caption = Make.label("To do  \(section.inbox.count)", Theme.font(11, .semibold), Theme.secondaryInk)
                caption.translatesAutoresizingMaskIntoConstraints = true
                caption.frame = NSRect(x: 30, y: y, width: inner - 20, height: 16)
                document.addSubview(caption)
                y += 20
                for task in section.inbox {
                    let row = InboxRow(task, width: inner, showsWorkspace: false)
                    row.frame = NSRect(x: 20, y: y, width: inner, height: row.height)
                    row.onOpen = { [weak self] in self?.onOpenTask?(task) }
                    row.onDelete = { [weak self] in self?.onDeleteTask?(task) }
                    document.addSubview(row)
                    y += row.height + 2
                }
                y += 6
            }
            if !section.quiet.isEmpty {
                let folds = alone || !onlyQuiet
                if folds { line(.fold(open: quietOpen), section.quietSummary) { [weak self] in self?.flipQuiet(id) } }
                if quietOpen || !folds {
                    for card in section.quiet {
                        line(.quiet(done: card.isDone), card.title, trailing: card.quietDetail) { [weak self] in self?.expand(card.id) }
                    }
                }
            }
            y += 18
        }
        if board.truncated || board.teams.contains(where: \.truncated) { y = addNote(Self.truncatedNote, y: y, width: width) }
        return y
    }

    private func fold(_ id: String, _ on: Bool) {
        if on { foldedProjects.insert(id) } else { foldedProjects.remove(id) }
        UserDefaults.standard.set(foldedProjects.sorted(), forKey: "tasksFoldedProjects")
        rebuild(force: true)
    }
    private func flipQuiet(_ id: String) {
        let key = (folder != nil ? "alone/" : "board/") + id
        if quietFlipped.remove(key) == nil { quietFlipped.insert(key) }
        rebuild(force: true)
    }

    private func layoutBoard(_ board: RemoteTasksBoard, width: CGFloat) -> CGFloat {
        let sections = board.sections
        if !sections.isEmpty { return layoutProjects(board, sections, width: width) }
        let cards = board.orderedCards.filter { card in folder == nil || card.folders.contains { $0.path == folder } }
        if cards.isEmpty {
            let label = Make.label(folder == nil ? "No Teams or recent chat activity. New Team (⇧⌘N) makes a Team." : "No Teams or recent chat activity in that folder.",
                                   Theme.font(12), Theme.secondaryInk, lines: 0)
            label.translatesAutoresizingMaskIntoConstraints = true
            label.frame = NSRect(x: 20, y: 24, width: width - 40, height: 40)
            document.addSubview(label)
            return board.truncated ? addNote(Self.truncatedNote, y: 70, width: width) : 100
        }
        // The key: each status's glyph and its word, over the cards.
        let key = TasksKey(frame: NSRect(x: 20, y: 12, width: width - 40, height: 16))
        document.addSubview(key)
        var bottom = layoutCards(cards, from: 40, width: width) - 12
        // A board the Mac cut to fit says so, quietly, under the cards.
        if board.truncated || board.teams.contains(where: \.truncated) {
            bottom = addNote(Self.truncatedNote, y: bottom, width: width)
        }
        return bottom
    }

    /// Cards in even columns, each going to the shortest so far; returns the
    /// bottom of the longest, with its gap.
    private func layoutCards(_ cards: [RemoteTasksBoard.Card], from top: CGFloat, width: CGFloat, showsFolder: Bool = true) -> CGFloat {
        let columns = max(1, min(4, Int((width - 40 + 16) / (300 + 16))))
        let cardWidth = floor((width - 40 - CGFloat(columns - 1) * 16) / CGFloat(columns))
        var heights = Array(repeating: top, count: columns)
        for item in cards {
            let column = heights.indices.min { heights[$0] < heights[$1] } ?? 0
            let x = 20 + CGFloat(column) * (cardWidth + 16)
            if case .chat(let thread) = item {
                let card = activityCard(thread, expanded: false, width: cardWidth, showsFolder: showsFolder)
                card.frame.origin = NSPoint(x: x, y: heights[column])
                document.addSubview(card)
                heights[column] = card.frame.maxY + 16
                continue
            }
            guard case .team(let team) = item else { continue }
            let height = TeamCard.height(team, width: cardWidth)
            let card = TeamCard(team, models: state.models)
            card.frame = NSRect(x: x, y: heights[column], width: cardWidth, height: height)
            card.onExpand = { [weak self] in self?.expand(team.chat) }
            card.onOpen = { [weak self] in self?.onOpenInCode?(team.chat) }
            card.onDecide = { [weak self] in self?.onDecide?(team, $0) }
            card.onSendNow = { [weak self] in self?.onSendNow?(team) }
            card.onRemove = { [weak self] in self?.onRemove?(team) }
            card.drops.accepts = { $0.team == nil }
            card.drops.onDrop = { [weak self] in self?.onGive?($0.task, team.chat, "") }
            document.addSubview(card)
            heights[column] += height + 16
        }
        return heights.max() ?? top
    }

    static let truncatedNote = "Some lists are shortened to fit. Provider Hub on your Mac shows them in full."

    private func addActivity(_ thread: RemoteChatActivity, expanded: Bool, y: CGFloat, width: CGFloat) -> CGFloat {
        let card = activityCard(thread, expanded: expanded, width: width - 40)
        card.frame.origin = NSPoint(x: 20, y: y)
        document.addSubview(card)
        return card.frame.maxY + 12
    }

    private func activityCard(_ thread: RemoteChatActivity, expanded: Bool, width: CGFloat, showsFolder: Bool = true) -> ChatActivityCard {
        let card = ChatActivityCard(thread, expanded: expanded, width: width, showsFolder: showsFolder)
        card.onExpand = { [weak self] in self?.expand(thread.chat) }
        card.onOpen = { [weak self] in self?.onOpenInCode?(thread.chat) }
        return card
    }

    private func addNote(_ text: String, y: CGFloat, width: CGFloat) -> CGFloat {
        let note = Make.label(text, Theme.font(11), Theme.secondaryInk, lines: 0)
        note.translatesAutoresizingMaskIntoConstraints = true
        note.frame = NSRect(x: 20, y: y + 4, width: width - 40, height: TaskText.height(text, Theme.font(11), width: width - 40, lines: 3) + 4)
        note.setAccessibilityIdentifier("truncated")
        document.addSubview(note)
        return note.frame.maxY + 16
    }

    /// The archive: finished tasks, newest first, each with its Team, who
    /// finished it and when. The Mac keeps it; from extension 10 Clear…
    /// empties it from here, as on the Mac.
    private func layoutArchive(_ rows: [RemoteArchivedTask], loading: Bool, width: CGFloat) -> CGFloat {
        var y: CGFloat = 20
        let intro = rows.isEmpty
            ? (loading ? "Loading the archive…" : "Nothing finished yet. Tasks a Team completes come here.")
            : (rows.count == 1 ? "1 finished task" : "\(rows.count) finished tasks") + ", newest first. Provider Hub on your Mac keeps the latest 500."
        let label = Make.label(intro, Theme.font(12), Theme.secondaryInk, lines: 0)
        label.translatesAutoresizingMaskIntoConstraints = true
        let column = min(760, width - 40)
        var labelWidth = column
        if !rows.isEmpty, !loading, state.edits {
            let clear = PillButton("Clear…", target: self, action: #selector(clearArchive(_:)))
            clear.toolTip = "Empty the archive. The Teams’ own task boards keep what they have."
            clear.setAccessibilityIdentifier("clear-archive")
            clear.translatesAutoresizingMaskIntoConstraints = true
            let size = clear.intrinsicContentSize
            clear.frame = NSRect(x: 20 + column - size.width, y: y + 9 - size.height / 2, width: size.width, height: size.height)
            document.addSubview(clear)
            labelWidth -= size.width + 12
        }
        label.frame = NSRect(x: 20, y: y, width: labelWidth, height: 18)
        document.addSubview(label)
        y += 30
        for (index, group) in RemoteArchivedTask.sections(rows).enumerated() {
            if let name = group.name {
                let caption = Make.label("\(name)  \(group.rows.count)", Theme.font(13, .semibold), Theme.ink)
                caption.translatesAutoresizingMaskIntoConstraints = true
                y += index == 0 ? 0 : 12
                caption.frame = NSRect(x: 20, y: y, width: column, height: 18)
                caption.setAccessibilityIdentifier("archive-project")
                document.addSubview(caption)
                y += 24
            }
            for row in group.rows {
                let view = ArchiveRow(row, width: column)
                view.frame = NSRect(x: 20, y: y, width: column, height: view.height)
                document.addSubview(view)
                y += view.height + 4
            }
        }
        return y + 16
    }

    @objc private func clearArchive(_ sender: Any?) { onClearArchive?() }

    private func layoutTeam(_ team: RemoteBoardTeam, width: CGFloat) -> CGFloat {
        let identity = TeamIdentity(team, models: state.models)
        identity.frame = NSRect(x: 20, y: 20, width: width - 40, height: TeamIdentity.height)
        identity.onOpen = { [weak self] in self?.onOpenInCode?(team.chat) }
        identity.onSendNow = { [weak self] in self?.onSendNow?(team) }
        identity.onRemove = { [weak self] in self?.onRemove?(team) }
        // One of the Team's own folders taken away: the rest of them stay.
        if state.edits {
            identity.onRemoveFolder = { [weak self] path in
                self?.onTeamFolders?(team, team.folders.filter { $0.own && $0.path != path }.map(\.path))
            }
        }
        document.addSubview(identity)
        let lanes: [TaskLane.Kind] = [.unassigned] + team.members.map { .member($0) }
        let columns = max(1, min(lanes.count, Int((width - 40 + 12) / (196 + 12))))
        let laneWidth = floor((width - 40 - CGFloat(columns - 1) * 12) / CGFloat(columns))
        let top = 20 + TeamIdentity.height + 18
        var heights = Array(repeating: top, count: columns)
        for kind in lanes {
            let column = heights.indices.min { heights[$0] < heights[$1] } ?? 0
            let height = TaskLane.height(kind, team: team, width: laneWidth)
            let lane = TaskLane(kind, team: team, models: state.models)
            lane.frame = NSRect(x: 20 + CGFloat(column) * (laneWidth + 12), y: heights[column], width: laneWidth, height: height)
            lane.onAddTask = { [weak self] in self?.onNewTask?(team.chat) }
            lane.onAssign = { [weak self] task, owner in self?.onAssign?(team, task, owner) }
            lane.onTakeBack = { [weak self] in self?.onTakeBack?(team, $0) }
            lane.onDelete = { [weak self] in self?.onDelete?(team, $0) }
            lane.onEdit = { [weak self] in self?.onEdit?(team, $0) }
            lane.onSendNow = { [weak self] in self?.onSendNow?(team) }
            // An Inbox task is given to this lane's member; one of the Team's own moves to it.
            let owner = lane.owner
            lane.drops.accepts = { drag in drag.team == nil || drag.team == team.chat && drag.owner != owner }
            lane.drops.onDrop = { [weak self] drag in
                guard let self else { return }
                if drag.team == nil { self.onGive?(drag.task, team.chat, owner); return }
                if let task = team.tasks.first(where: { $0.id == drag.task }) { self.onAssign?(team, task, owner) }
            }
            document.addSubview(lane)
            heights[column] += height + 12
        }
        var bottom = (heights.max() ?? 0) + 8
        if team.truncated { bottom = addNote(Self.truncatedNote, y: bottom, width: width) }
        return bottom
    }

    // MARK: Test access

    var cards: [TeamCard] { document.subviews.compactMap { $0 as? TeamCard } }
    var identity: TeamIdentity? { document.subviews.lazy.compactMap { $0 as? TeamIdentity }.first }
    var showsKey: Bool { document.subviews.contains { $0 is TasksKey } }
    var clearButton: NSButton? {
        document.subviews.first { $0.accessibilityIdentifier() == "clear-archive" } as? NSButton
    }
    var archived: [String] { document.subviews.compactMap { ($0 as? ArchiveRow)?.row.title } }
    var notes: [String] { document.subviews.compactMap { $0.accessibilityIdentifier() == "truncated" ? ($0 as? NSTextField)?.stringValue : nil } }
    var lanes: [TaskLane] { document.subviews.compactMap { $0 as? TaskLane } }
}

/// A plain flipped container.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The opened-out Team's identity: marks, name, state, the way to Code and
/// the Team's menu; then its folders, roles, approval mode, work mode and
/// progress. One of the Team's own folders takes a right click to take it away.
final class TeamIdentity: NSView {
    static let height: CGFloat = 58
    private let team: RemoteBoardTeam
    private let models: [RemoteValue]
    var onOpen: (() -> Void)?
    var onSendNow: (() -> Void)?
    var onRemove: (() -> Void)?
    /// Takes one of the Team's own folders away; nil where the Mac cannot.
    var onRemoveFolder: ((String) -> Void)? { didSet { describeFolders() } }
    private lazy var open = OpenInCodeButton(team: team.title, target: self, action: #selector(openPressed(_:)))
    private lazy var more = GlyphButton("ellipsis", size: 12, weight: .medium, side: 24, label: "More for \(team.title)",
                                        target: self, action: #selector(morePressed(_:)))
    private var stateRect = NSRect.zero
    /// Where each folder chip was drawn, for the right click.
    private var folderRects: [(folder: RemoteFolder, rect: NSRect)] = []

    init(_ team: RemoteBoardTeam, models: [RemoteValue]) {
        self.team = team; self.models = models
        super.init(frame: .zero)
        for view in [open, more] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = true; addSubview(view) }
        more.toolTip = "More for this Team"
        if team.state == .working { Spinner.shared.add(self) { [weak self] in self?.stateRect ?? .zero } }
    }
    required init?(coder: NSCoder) { nil }
    deinit { Spinner.shared.remove(self) }
    override var isFlipped: Bool { true }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        more.frame = NSRect(x: bounds.width - 24, y: 1, width: 24, height: 22)
        open.frame = NSRect(x: more.frame.minX - 2 - OpenInCodeButton.size.width + 6, y: 1, width: OpenInCodeButton.size.width, height: 22)
    }

    /// The Team's own folders past its primary: the ones a right click takes away.
    private var removable: [RemoteFolder] { onRemoveFolder == nil ? [] : Array(team.folders.dropFirst().filter(\.own)) }

    /// VoiceOver reaches the drawn chips through actions on the identity.
    private func describeFolders() {
        setAccessibilityCustomActions(removable.map { folder in
            NSAccessibilityCustomAction(name: "Remove \(folder.name) from this Team") { [weak self] in
                self?.onRemoveFolder?(folder.path)
                return true
            }
        })
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = folderRects.first(where: { $0.rect.contains(point) }), removable.contains(hit.folder) else { return nil }
        let menu = NSMenu(title: hit.folder.name)
        let item = NSMenuItem(title: "Remove from this Team", action: #selector(removeFolder(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = hit.folder.path
        item.toolTip = "The Team stops working in \(hit.folder.path). The folder itself is untouched."
        menu.addItem(item)
        return menu
    }
    @objc private func removeFolder(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { onRemoveFolder?(path) }
    }

    @objc private func morePressed(_ sender: NSView) {
        TeamMenu.make(team, expand: nil, open: onOpen, sendNow: onSendNow, remove: onRemove)
            .popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    override func draw(_ dirtyRect: NSRect) {
        let stackWidth = TaskPaint.stack(team.members, models: models, at: NSPoint(x: 0, y: 0), size: 24)
        let title = NSAttributedString(string: team.title, attributes: [.font: Theme.font(17, .semibold), .foregroundColor: Theme.ink])
        let titleWidth = min(ceil(title.size().width), bounds.width - stackWidth - 260)
        TaskText.draw(team.title, Theme.font(17, .semibold), Theme.ink, in: NSRect(x: stackWidth + 10, y: 1, width: titleWidth, height: 22))
        let chip = TaskPaint.state(team, models: models, right: 0, middle: 12, draw: false)
        stateRect = TaskPaint.state(team, models: models, right: stackWidth + 10 + titleWidth + 10 + chip.width, middle: 12)
        var x: CGFloat = 0
        let roles = BoardRoles.shows(team.members) ? TaskPaint.roles(team.members, right: 0, middle: 0, draw: false) : 0
        folderRects = []
        for folder in team.folders {
            let width = TaskPaint.folder(folder.name, at: .zero, draw: false)
            guard x + width < bounds.width - 260 - (roles > 0 ? roles + 6 : 0) else { break }
            TaskPaint.folder(folder.name, at: NSPoint(x: x, y: 36))
            folderRects.append((folder, NSRect(x: x, y: 36, width: width, height: 20)))
            x += width + 6
        }
        if roles > 0 {
            TaskPaint.roles(team.members, right: x + roles, middle: 46)
            x += roles + 6
        }
        x += 4
        let mode = TaskPaint.approvalTitle(team.approvalMode)
        let approvalWidth = 11 + TaskText.width(mode, Theme.font(11))
        TaskPaint.approval(team.approvalMode, right: x + approvalWidth, middle: 46)
        x += approvalWidth + 10
        TaskText.draw(team.mode == "task" ? "Task mode" : "One contribution each", Theme.font(11), Theme.secondaryInk,
                      in: NSRect(x: x, y: 38.5, width: 160, height: 15))
        let done = "\(team.done) of \(team.tasks.count) done"
        let doneWidth = TaskText.width(done, Theme.font(11))
        TaskText.draw(done, NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), Theme.secondaryInk,
                      in: NSRect(x: bounds.width - doneWidth - 2, y: 38.5, width: doneWidth + 2, height: 15))
    }

    @objc private func openPressed(_ sender: Any?) { onOpen?() }

    // MARK: Test access

    /// The folders a right click takes away, by name.
    var removableFolders: [String] { removable.map(\.name) }
    func folderMenu(_ name: String) -> NSMenu? {
        guard let hit = folderRects.first(where: { $0.folder.name == name }) else { return nil }
        let point = NSPoint(x: hit.rect.midX, y: hit.rect.midY)
        guard let window, let event = NSEvent.mouseEvent(with: .rightMouseDown, location: convert(point, to: nil), modifierFlags: [],
                                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                         eventNumber: 0, clickCount: 1, pressure: 1) else { return nil }
        return menu(for: event)
    }
    var moreMenu: NSMenu { TeamMenu.make(team, expand: nil, open: onOpen, sendNow: onSendNow, remove: onRemove) }
}

/// The board's key: each status's glyph and its word, drawn with the glyphs
/// the cards and lanes use, so the shapes read without colour (ChatTasksKey).
final class TasksKey: NSView {
    static let items = [("completed", "Done"), ("in_progress", "In progress"), ("blocked", "Blocked or paused"), ("pending", "Waiting")]

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Key: done, in progress, blocked or paused, waiting")
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        var x: CGFloat = 0
        let font = Theme.font(11)
        for (status, label) in Self.items {
            TaskPaint.glyph(status, accent: Theme.approvalManual, centre: NSPoint(x: x + 6, y: bounds.midY))
            x += 17
            let width = ceil(TaskText.width(label, font))
            TaskText.draw(label, font, Theme.secondaryInk, in: NSRect(x: x, y: bounds.midY - 7.5, width: width + 2, height: 15))
            x += width + 14
        }
    }
}

/// The board's header, as Code's chat header: the rail toggle, the title or
/// the way back, and the folder filter on the left; on the right what needs
/// the user, what failed, what works and waits, and how many Teams may run.
final class TasksHeader: FillView {
    var onToggleRail: (() -> Void)?
    var onBack: (() -> Void)?
    var onFolder: ((String?) -> Void)?
    var onLimit: ((Int?) -> Void)?
    var onNewTask: (() -> Void)?

    private let backdrop = GlassBackdrop(.bar)
    private lazy var railButton = GlyphButton("sidebar.left", size: 13, weight: .regular, side: 24, label: "Hide the sidebar", target: self, action: #selector(toggleRail(_:)))
    private lazy var newTask = GlyphButton("square.and.pencil", size: 13, weight: .regular, side: 24, label: "New task (⌘N)", target: self, action: #selector(newTaskPressed(_:)))
    private lazy var back = TextButton("Teams", symbol: "chevron.left", inset: 6, target: self, action: #selector(backPressed(_:)))
    private let title = Make.label("Teams", Theme.font(13, .semibold), Theme.ink)
    private lazy var filter = TextButton("All workspaces", symbol: "folder", inset: 6, target: self, action: #selector(showFilter(_:)))
    private let summary = Make.label("", Theme.font(11), Theme.secondaryInk)
    private lazy var limit = TextButton("", inset: 6, target: self, action: #selector(showLimit(_:)))
    private var state = BoardState()
    private var folders: [RemoteFolder] = []
    private var everything = "All workspaces"

    init() {
        super.init(Theme.pane)
        backdrop.install(in: self)
        for view in [railButton, newTask, back, title, filter, summary, limit] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        filter.setAccessibilityLabel("Filter Tasks")
        back.toolTip = "Back to the board"
        back.setAccessibilityLabel("Back to the board")
        railButton.toolTip = "Sidebar (⌃⌘S)"
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Tasks header")
    }
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { true }

    func update(_ next: BoardState, expanded: String?, folder: String?, archive: Bool = false) {
        state = next
        let projects = next.board?.projects.isEmpty == false
        folders = next.board?.filters ?? []
        railButton.setAccessibilityLabel(next.railVisible ? "Hide the sidebar" : "Show the sidebar")
        newTask.isHidden = next.railVisible
        back.isHidden = expanded == nil && !archive
        back.title = next.board?.activity.isEmpty == false ? "Tasks" : "Teams"
        title.stringValue = archive ? "Archive" : back.title
        title.isHidden = expanded != nil
        // The sidebar picks the project; with it hidden the header does.
        filter.isHidden = expanded != nil || archive || next.board == nil || (projects && next.railVisible)
        everything = projects ? "All projects" : "All workspaces"
        filter.title = folder.map { id in projects ? folders.first { $0.path == id }?.name ?? everything : folderLabel(id) } ?? everything
        filter.toolTip = projects ? "Show one project or all of them" : "Filter Teams and chat activity by folder"
        summary.attributedStringValue = Self.summary(next.board)
        limit.isHidden = next.board == nil
        if let board = next.board { limit.title = board.limit.map { "Up to \($0) at once" } ?? "\(board.running + board.activity.filter(\.active).count) running" }
        limit.toolTip = next.board?.limit == nil
            ? "No limit: the board starts every Team that has tasks. Choose a limit to queue the rest, first come first served."
            : "How many Teams the board starts at once. The rest wait for a free slot, first come first served. Runs you start in Code are never held."
        needsLayout = true
        resizeSubviews(withOldSize: bounds.size)
        needsDisplay = true
    }

    /// "1 needs you  1 failed  2 working · 1 queued", marks in their tones.
    static func summary(_ board: RemoteTasksBoard?) -> NSAttributedString {
        let out = NSMutableAttributedString()
        guard let board else { return out }
        let font = Theme.font(11), ink = Theme.ink, quiet = Theme.secondaryInk
        func mark(_ symbol: String, _ tone: NSColor, _ text: String) {
            let attachment = NSTextAttachment()
            attachment.image = Symbols.tinted(symbol, size: 10, color: tone)
            out.append(NSAttributedString(attachment: attachment))
            out.append(NSAttributedString(string: " " + text + "   ", attributes: [.font: font, .foregroundColor: ink]))
        }
        let needs = board.count(.needsApproval) + board.activity.filter(\.asksUser).count, failed = board.count(.failed), working = board.count(.working) + board.activity.filter(\.active).count, queued = board.count(.queued)
        if needs > 0 { mark("hand.raised.fill", Theme.approvalManual, needs == 1 ? "1 needs you" : "\(needs) need you") }
        if failed > 0 { mark("exclamationmark.triangle.fill", Theme.failure, "\(failed) failed") }
        let counts = [working > 0 && board.limit != nil ? "\(working) working" : nil, queued > 0 ? "\(queued) queued" : nil].compactMap { $0 }
        if !counts.isEmpty { out.append(NSAttributedString(string: counts.joined(separator: " · "), attributes: [.font: font, .foregroundColor: quiet])) }
        return out
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        backdrop.frame = bounds
        let middle = HeaderView.rowHeight / 2, row = middle - 11
        var x: CGFloat = state.railVisible ? 10 : 80
        railButton.frame = NSRect(x: x, y: row, width: 24, height: 22)
        x += 28
        if !newTask.isHidden { newTask.frame = NSRect(x: x, y: row, width: 24, height: 22); x += 28 }
        x += 4
        func place(_ view: NSView, _ width: CGFloat) {
            view.frame = NSRect(x: x, y: row, width: width, height: 22)
            x += width + 6
        }
        if !back.isHidden { place(back, back.intrinsicContentSize.width) }
        if !title.isHidden {
            place(title, ceil(TaskText.width(title.stringValue, Theme.font(13, .semibold))) + 6)
            title.frame = NSRect(x: title.frame.minX, y: middle - 9, width: title.frame.width, height: 18)
        }
        if !filter.isHidden { place(filter, filter.intrinsicContentSize.width) }
        var right = bounds.width - 10
        if !limit.isHidden {
            let width = limit.intrinsicContentSize.width + 12
            limit.frame = NSRect(x: right - width, y: row, width: width, height: 22)
            right -= width + 8
        }
        let summaryWidth = min(ceil(summary.attributedStringValue.size().width) + 4, max(0, right - x - 8))
        summary.frame = NSRect(x: right - summaryWidth, y: middle - 8, width: summaryWidth, height: 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).paint(Theme.Pane.hairline)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { HeaderView.doubleClickTitleBar(window); return }
        window?.performDrag(with: event)
    }

    @objc private func toggleRail(_ sender: Any?) { onToggleRail?() }
    @objc private func backPressed(_ sender: Any?) { onBack?() }
    @objc private func newTaskPressed(_ sender: Any?) { onNewTask?() }

    @objc private func showFilter(_ sender: NSView) {
        let menu = NSMenu(title: "Show Teams working in")
        let all = NSMenuItem(title: everything, action: #selector(folderChosen(_:)), keyEquivalent: "")
        all.target = self
        menu.addItem(all)
        menu.addItem(.separator())
        for folder in folders {
            let item = NSMenuItem(title: folder.name, action: #selector(folderChosen(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = folder.path; item.toolTip = folder.path
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }
    @objc private func folderChosen(_ sender: NSMenuItem) { onFolder?(sender.representedObject as? String) }

    @objc private func showLimit(_ sender: NSView) {
        guard let board = state.board else { return }
        let menu = NSMenu(title: "Teams the board starts at once")
        let heading = NSMenuItem(title: "Teams the board starts at once", action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)
        let none = NSMenuItem(title: "No limit", action: #selector(limitChosen(_:)), keyEquivalent: "")
        none.target = self; none.state = board.limit == nil ? .on : .off
        menu.addItem(none)
        for count in board.limitChoices.compactMap({ $0 }) {
            let item = NSMenuItem(title: "\(count)", action: #selector(limitChosen(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = count; item.state = board.limit == count ? .on : .off
            item.isEnabled = state.connected
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let note = NSMenuItem(title: "Provider Hub runs at most \(board.ceiling) chats at once, with or without a limit.", action: nil, keyEquivalent: "")
        note.isEnabled = false
        menu.addItem(note)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }
    @objc private func limitChosen(_ sender: NSMenuItem) { onLimit?(sender.representedObject as? Int) }

    // MARK: Test access
    var shown: (title: String, summary: String, limit: String, filter: String) {
        (back.isHidden ? title.stringValue : "< Teams", summary.attributedStringValue.string.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "\u{FFFC} ", with: ""), limit.isHidden ? "" : limit.title, filter.isHidden ? "" : filter.title)
    }
}

/// A finished task in the archive: its title, then its Team, who finished
/// it and when; its description, if it had one, on one quiet line.
final class ArchiveRow: NSView {
    let row: RemoteArchivedTask
    let height: CGFloat

    init(_ row: RemoteArchivedTask, width: CGFloat) {
        self.row = row
        height = row.detail.isEmpty ? 44 : 60
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(row.title + ", " + Self.meta(row))
        toolTip = row.detail.isEmpty ? nil : row.detail
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    static func meta(_ row: RemoteArchivedTask, now: Date = Date()) -> String {
        [row.team.isEmpty ? nil : row.team, row.ownerName.isEmpty ? nil : row.ownerName,
         row.completedAt.map { ChatRailTime.short(Date(timeIntervalSince1970: $0), now: now) }].compactMap { $0 }.joined(separator: " · ")
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.Radius.row, yRadius: Theme.Radius.row)
        Theme.card.setFill()
        shape.fill()
        shape.lineWidth = 0.5
        Theme.hairline.setStroke()
        shape.stroke()
        TaskPaint.glyph("completed", centre: NSPoint(x: 18, y: 16))
        let width = bounds.width - 34 - 12
        TaskText.draw(row.title, Theme.font(13, .medium), Theme.ink, in: NSRect(x: 34, y: 8, width: width, height: 17))
        var y: CGFloat = 26
        if !row.detail.isEmpty {
            TaskText.draw(row.detail.replacingOccurrences(of: "\n", with: " "), Theme.font(11.5), Theme.secondaryInk, in: NSRect(x: 34, y: y, width: width, height: 15))
            y += 16
        }
        TaskText.draw(Self.meta(row), Theme.font(11), Theme.secondaryInk, in: NSRect(x: 34, y: y, width: width, height: 14))
    }
}
