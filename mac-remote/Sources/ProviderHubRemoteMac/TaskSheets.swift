import AppKit
import ProviderHubRemoteCore

// The Tasks board's two sheets, as the Mac's ChatTasksSheets draws them: a
// task being written or edited, and a new Team. The Mac does the work; the
// sheets only ask, and say its refusal word for word.

/// A choice on a sheet: a Team with its marks, the Inbox, or a word; washed
/// in the accent when chosen, as the roster picker's seat chips are.
final class ChoiceChip: NSButton {
    var isChosen = false { didSet { needsDisplay = true; setAccessibilityValue(isChosen ? "selected" : "") } }
    private let label: String
    private let symbol: String?
    private let seats: [RemoteBoardSeat]
    private let models: [RemoteValue]
    private let accent: NSColor?
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(_ label: String, symbol: String? = nil, seats: [RemoteBoardSeat] = [], models: [RemoteValue] = [], accent: NSColor? = nil,
         target: AnyObject?, action: Selector) {
        self.label = label; self.symbol = symbol; self.seats = seats; self.models = models; self.accent = accent
        super.init(frame: .zero)
        self.target = target; self.action = action
        isBordered = false
        title = ""
        setAccessibilityLabel(label)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    private var face: CGFloat { symbol != nil ? 16 : seats.isEmpty ? 0 : TaskPaint.stack(seats, models: models, at: .zero, size: 16, draw: false) + 6 }
    override var intrinsicContentSize: NSSize {
        NSSize(width: 9 + face + TaskText.width(label, Theme.font(12, isChosen ? .semibold : .regular)) + 9 + 2, height: 30)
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

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 7, yRadius: 7)
        if isChosen {
            (accent ?? Theme.secondaryInk).withAlphaComponent(0.16).setFill()
            shape.fill()
        } else {
            if hovered { Theme.Pane.raised.setFill(); shape.fill() }
            shape.lineWidth = 0.5
            Theme.secondaryInk.withAlphaComponent(0.3).setStroke()
            shape.stroke()
        }
        var x: CGFloat = 9
        if let symbol {
            TaskPaint.symbol(symbol, size: 11, color: Theme.secondaryInk, centre: NSPoint(x: x + 7, y: bounds.midY))
            x += 20
        } else if !seats.isEmpty {
            x += TaskPaint.stack(seats, models: models, at: NSPoint(x: x, y: bounds.midY - 8), size: 16) + 6
        }
        TaskText.draw(label, Theme.font(12, isChosen ? .semibold : .regular), isChosen ? Theme.ink : Theme.secondaryInk,
                      in: NSRect(x: x, y: bounds.midY - 8, width: bounds.width - x - 6, height: 16))
    }
}

/// A screenshot, file or link going with the task.
private final class ReferenceTile: NSView {
    init(name: String, detail: String, image: NSImage?, symbol: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        if let image {
            let view = NSImageView(image: image)
            view.imageScaling = .scaleProportionallyUpOrDown
            view.wantsLayer = true
            view.layer?.cornerRadius = Theme.Radius.row
            view.layer?.masksToBounds = true
            let label = Make.label(name, Theme.font(10), Theme.secondaryInk)
            label.lineBreakMode = .byTruncatingMiddle
            let stack = Make.stack(.vertical, spacing: 4, [view, label])
            embed(stack)
            NSLayoutConstraint.activate([view.widthAnchor.constraint(equalToConstant: 96), view.heightAnchor.constraint(equalToConstant: 64),
                                         label.widthAnchor.constraint(equalToConstant: 96)])
        } else {
            let card = CardView()
            card.radius = Theme.Radius.row
            let glyph = NSImageView(image: Symbols.tinted(symbol, size: 12, color: Theme.secondaryInk))
            let name = Make.label(name, Theme.font(11, .medium), Theme.ink)
            name.lineBreakMode = .byTruncatingMiddle
            let words = Make.stack(.vertical, spacing: 1, [name, Make.label(detail, Theme.font(10), Theme.secondaryInk)])
            card.embed(Make.stack(.horizontal, spacing: 7, [glyph, words]), insets: NSEdgeInsets(top: 5, left: 9, bottom: 5, right: 9))
            embed(card)
            widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        }
        setAccessibilityElement(true)
        setAccessibilityLabel((image != nil ? "Screenshot: " : symbol == "link" ? "Link: " : "File: ") + name)
    }
    required init?(coder: NSCoder) { nil }
}

/// A task being written or edited: its title and description, what goes
/// with it, and where it goes: the Inbox, or a Team and one of its members.
final class TaskSheet: NSObject, NSTextFieldDelegate {
    let window: NSWindow
    private let model: RemoteModel
    private(set) var draft: TaskDraft
    private let titleField = GrowingTextField(string: "", lines: 1...3)
    private let detailField = GrowingTextField(string: "", lines: 4...12)
    private let tiles = Make.stack(.horizontal, spacing: 10)
    private let referencesNote = Make.label("", Theme.font(11), Theme.secondaryInk, lines: 0)
    private lazy var addReference = TextButton("Add", symbol: "plus", inset: 6, target: self, action: #selector(showAdd(_:)))
    private let chips = Make.stack(.horizontal, spacing: 6)
    private let memberRow = Make.stack(.horizontal, spacing: 12)
    private let member = NSPopUpButton(frame: .zero, pullsDown: false)
    private let memberNote = Make.label("", Theme.font(11), Theme.secondaryInk)
    private let place = Make.label("", Theme.font(10.5), Theme.secondaryInk)
    private let problem = Make.label("", Theme.font(11.5), Theme.failure, lines: 3, selectable: true)
    private lazy var cancel = PillButton("Cancel", target: self, action: #selector(cancelSheet(_:)))
    private lazy var save = PillButton("Add to Inbox", filled: true, target: self, action: #selector(saveTask(_:)))
    private var saving = false
    private var teams: [RemoteBoardTeam] = []

    static let width: CGFloat = 600

    /// An Inbox task as the sheet edits it: its words and folder, what it
    /// carries (shown, not edited), checked against when it last changed.
    static func draft(editing task: RemoteTaskItem) -> TaskDraft {
        var draft = TaskDraft()
        draft.task = task.id
        draft.expectedUpdated = task.expectedUpdated
        draft.title = task.title
        draft.detail = task.detail
        draft.sentDetail = task.detail
        draft.detailClipped = task.detail.count >= 1_000
        draft.workspace = task.workspace?.path
        draft.kept = task.references
        return draft
    }

    /// A task given to a Team and not yet posted: its words, edited where it is.
    static func draft(editingHeld task: RemoteTaskItem, team: String) -> TaskDraft {
        var draft = TaskDraft()
        draft.task = task.id
        draft.heldTeam = team
        draft.team = team
        draft.owner = task.owner
        draft.expectedUpdated = task.expectedUpdated
        draft.title = task.title
        draft.detail = task.detail
        draft.sentDetail = task.detail
        draft.detailClipped = task.detail.count >= 600
        draft.kept = task.references
        return draft
    }

    /// `draft` is a new task (optionally for one Team) or an Inbox task to edit.
    init(model: RemoteModel, draft: TaskDraft) {
        self.model = model
        self.draft = draft
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 480), styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        window.backgroundColor = Theme.surface
        titleField.stringValue = draft.title
        titleField.font = Theme.font(16, .semibold)
        titleField.textColor = Theme.ink
        titleField.placeholderString = "What needs doing?"
        titleField.setAccessibilityLabel("Title")
        titleField.delegate = self
        detailField.stringValue = draft.detail
        detailField.font = Theme.font(12.5)
        detailField.textColor = Theme.ink
        detailField.placeholderString = "What you expect, how to check it, and anything the Team should know."
        detailField.setAccessibilityLabel("Description")
        detailField.delegate = self
        member.target = self
        member.action = #selector(memberChanged(_:))
        member.setAccessibilityLabel("Member")
        addReference.toolTip = "Add screenshots, files or a link"
        addReference.setAccessibilityLabel("Add screenshots, files or a link")
        place.lineBreakMode = .byTruncatingTail
        // Wrapped lines measured at the sheet's width, so its height fits them.
        for label in [referencesNote, problem] { label.preferredMaxLayoutWidth = Self.width - 36 }
        problem.isHidden = true
        cancel.keyEquivalent = "\u{1b}"
        save.keyEquivalent = "\r"
        save.keyEquivalentModifierMask = .command

        func heading(_ text: String) -> NSTextField { Make.label(text, Theme.font(11, .semibold), Theme.secondaryInk) }
        let writing = Column(spacing: 10, insets: NSEdgeInsets(top: 16, left: 18, bottom: 14, right: 18))
        writing.add(heading(draft.task == nil ? "New task" : "Edit task"))
        writing.add(titleField)
        writing.add(detailField)
        if draft.detailClipped {
            // The panel sent part of it: saving that would cut the rest away.
            detailField.isEditable = false
            detailField.textColor = Theme.secondaryInk
            let clipped = Make.label("Only the start of a long description reaches this Mac. Edit it in Provider Hub on your Mac; the title can change here.",
                                     Theme.font(10.5), Theme.secondaryInk, lines: 0)
            clipped.preferredMaxLayoutWidth = Self.width - 36
            writing.add(clipped)
        }
        let references = Column(spacing: 10, insets: NSEdgeInsets(top: 12, left: 18, bottom: 12, right: 18))
        references.add(Make.stack(.horizontal, spacing: 8, [heading("Screenshots and references"), Make.spacer(), addReference]))
        references.add(referencesNote)
        references.add(tiles, fill: false)
        let destination = Column(spacing: 10, insets: NSEdgeInsets(top: 12, left: 18, bottom: 12, right: 18))
        let give = heading("Give to")
        give.widthAnchor.constraint(equalToConstant: 58).isActive = true
        destination.add(Make.stack(.horizontal, spacing: 12, [give, chips, Make.spacer()]))
        let who = heading("Member")
        who.widthAnchor.constraint(equalToConstant: 58).isActive = true
        [who, member, memberNote, Make.spacer()].forEach(memberRow.addArrangedSubview)
        destination.add(memberRow)
        let footer = Column(spacing: 8, insets: NSEdgeInsets(top: 12, left: 18, bottom: 14, right: 18))
        footer.add(problem)
        footer.add(Make.stack(.horizontal, spacing: 8, [place, Make.spacer(), cancel, save]))

        let column = Column(spacing: 0)
        // A held task stays with its Team: only its words change.
        let sections = draft.heldTeam == nil ? [writing, references, destination, footer] : [writing, references, footer]
        for (index, section) in sections.enumerated() {
            if index > 0 { column.add(RuleView()) }
            column.add(section)
        }
        let content = FillView(Theme.pane)
        content.embed(column)
        GlassBackdrop(.float, radius: 0).install(in: content)
        content.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        window.contentView = content
        window.initialFirstResponder = titleField
        rebuildReferences()
        update()
    }

    /// The board as it is now, on every refresh while the sheet shows.
    func update() {
        let next = model.board?.teams ?? []
        if next != teams || chips.arrangedSubviews.isEmpty {
            teams = next
            // A Team that left the board goes back to the Inbox choice.
            if let team = draft.team, !teams.contains(where: { $0.chat == team }) { draft.team = nil; draft.owner = "" }
            rebuildChips()
        }
        validate()
    }

    /// The Teams that work in the task's folder, or the three most recently
    /// active when it names none; the chosen Team always shows.
    var suggested: [RemoteBoardTeam] {
        let matching = draft.workspace.map { folder in teams.filter { $0.folders.contains { $0.path == folder } } } ?? []
        let base = matching.isEmpty ? Array(teams.sorted { ($0.updated ?? 0) > ($1.updated ?? 0) }.prefix(3)) : matching
        guard let chosen = draft.team, let team = teams.first(where: { $0.chat == chosen }), !base.contains(where: { $0.chat == chosen }) else { return base }
        return base + [team]
    }

    private func rebuildChips() {
        chips.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let inbox = ChoiceChip("Inbox", symbol: "tray", target: self, action: #selector(chooseInbox(_:)))
        inbox.isChosen = draft.team == nil
        chips.addArrangedSubview(inbox)
        let shown = suggested
        for team in shown {
            let accent = team.members.first.map { TaskPaint.brand($0, models: model.models).accent }
            let chip = ChoiceChip(team.title, seats: team.members, models: model.models, accent: accent, target: self, action: #selector(chooseTeam(_:)))
            chip.identifier = NSUserInterfaceItemIdentifier(team.chat)
            chip.isChosen = draft.team == team.chat
            chips.addArrangedSubview(chip)
        }
        let others = teams.filter { team in !shown.contains { $0.chat == team.chat } }
        if !others.isEmpty {
            let other = ChoiceChip("Other Team ⌄", target: self, action: #selector(showOthers(_:)))
            other.setAccessibilityLabel("Another Team")
            chips.addArrangedSubview(other)
        }
        rebuildMember()
    }

    private func rebuildMember() {
        let team = draft.team.flatMap { chat in teams.first { $0.chat == chat } }
        memberRow.isHidden = team == nil
        member.removeAllItems()
        member.addItem(withTitle: "Unassigned")
        member.lastItem?.representedObject = ""
        member.menu?.addItem(.separator())
        for seat in team?.members ?? [] {
            member.addItem(withTitle: seat.name)
            member.lastItem?.representedObject = seat.id
        }
        if let index = member.itemArray.firstIndex(where: { $0.representedObject as? String == draft.owner }) { member.selectItem(at: index) }
        memberNote.stringValue = draft.owner.isEmpty ? "The first member free takes it." : "Only this member works on it."
        save.title = draft.heldTeam != nil || draft.task != nil && team == nil ? "Save" : team == nil ? "Add to Inbox" : "Send to Team"
        place.stringValue = team.map { "In " + $0.folders.map(\.name).joined(separator: ", ") + " · " + TaskPaint.approvalTitle($0.approvalMode) } ?? ""
    }

    private func rebuildReferences() {
        tiles.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for reference in draft.kept {
            tiles.addArrangedSubview(ReferenceTile(name: reference.name, detail: reference.isLink ? URL(string: reference.url ?? "")?.host ?? "Link" : reference.kind == "image" ? "Screenshot" : "File",
                                                   image: nil, symbol: reference.kind == "link" ? "link" : reference.kind == "image" ? "photo" : "doc"))
        }
        for file in draft.files {
            tiles.addArrangedSubview(ReferenceTile(name: file.name, detail: "File", image: file.isImage ? NSImage(data: file.data) : nil, symbol: "doc"))
        }
        for link in draft.links {
            let host = URL(string: link.url)?.host ?? "Link"
            tiles.addArrangedSubview(ReferenceTile(name: link.name ?? host, detail: host, image: nil, symbol: "link"))
        }
        // References are written on the Mac once a task exists; a companion does not edit them.
        let editing = draft.task != nil
        addReference.isHidden = editing
        let empty = tiles.arrangedSubviews.isEmpty
        referencesNote.stringValue = editing ? (empty ? "None. Screenshots and links are edited in Provider Hub on your Mac." : "Edited in Provider Hub on your Mac.")
            : (empty ? "Add screenshots, files or a link." : "")
        referencesNote.isHidden = referencesNote.stringValue.isEmpty
        tiles.isHidden = empty
        resize()
    }

    private func validate() {
        save.isEnabled = !saving && model.isConnected && draft.ready
        cancel.isEnabled = !saving
    }

    /// Fits the sheet to what it holds. The fields count their lines at
    /// their laid-out width, so they are laid out at the sheet's first.
    private func resize() {
        guard let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        titleField.invalidateIntrinsicContentSize()
        detailField.invalidateIntrinsicContentSize()
        window.setContentSize(NSSize(width: Self.width, height: content.fittingSize.height))
    }

    private func show(_ message: String) {
        problem.stringValue = message
        problem.isHidden = message.isEmpty
        resize()
    }

    func controlTextDidChange(_ notification: Notification) {
        draft.title = titleField.stringValue
        draft.detail = detailField.stringValue
        validate()
        resize()
    }

    @objc private func chooseInbox(_ sender: Any?) { draft.team = nil; draft.owner = ""; rebuildChips(); validate() }
    @objc private func chooseTeam(_ sender: NSButton) {
        draft.team = sender.identifier?.rawValue
        draft.owner = ""
        rebuildChips()
        validate()
    }
    @objc private func showOthers(_ sender: NSView) {
        let menu = NSMenu(title: "Another Team")
        for team in teams where !suggested.contains(where: { $0.chat == team.chat }) {
            let item = NSMenuItem(title: team.title, action: #selector(otherChosen(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = team.chat
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }
    @objc private func otherChosen(_ sender: NSMenuItem) {
        draft.team = sender.representedObject as? String
        draft.owner = ""
        rebuildChips()
        validate()
    }
    @objc private func memberChanged(_ sender: Any?) {
        draft.owner = member.selectedItem?.representedObject as? String ?? ""
        rebuildMember()
    }

    @objc private func showAdd(_ sender: NSView) {
        let menu = NSMenu(title: "Add")
        let files = NSMenuItem(title: "Screenshots or Files…", action: #selector(addFiles(_:)), keyEquivalent: "")
        files.target = self
        menu.addItem(files)
        let link = NSMenuItem(title: "Link…", action: #selector(addLink(_:)), keyEquivalent: "")
        link.target = self
        menu.addItem(link)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func addFiles(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK else { return }
            for url in panel.urls {
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
                self.draft.files.append(TaskFile(name: url.lastPathComponent, data: data))
            }
            self.rebuildReferences()
        }
    }

    @objc private func addLink(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Add a Link"
        alert.informativeText = "The Team gets the address with the task. Your Mac never opens it."
        let address = NSTextField(frame: NSRect(x: 0, y: 30, width: 300, height: 22))
        address.placeholderString = "https://…"
        let name = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
        name.placeholderString = "Title (optional)"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 52))
        box.addSubview(address)
        box.addSubview(name)
        alert.accessoryView = box
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = address
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let url = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard url.lowercased().hasPrefix("http://") || url.lowercased().hasPrefix("https://"), url.count <= 2_000 else {
                self.show("Links must start with http:// or https://.")
                return
            }
            let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            self.draft.links.append(RemoteTaskLink(url: url, name: title.isEmpty ? nil : title))
            self.show("")
            self.rebuildReferences()
        }
    }

    @objc private func cancelSheet(_ sender: Any?) {
        guard !saving else { return }
        window.sheetParent?.endSheet(window)
    }

    @objc private func saveTask(_ sender: Any?) {
        guard save.isEnabled else { return }
        saving = true
        show("")
        validate()
        model.saveTask(draft) { [weak self] refusal in
            guard let self else { return }
            self.saving = false
            self.validate()
            if let refusal { self.show(refusal) } else { self.window.sheetParent?.endSheet(self.window) }
        }
    }

    // MARK: Test access
    var shownChoices: [String] { chips.arrangedSubviews.compactMap { ($0 as? ChoiceChip)?.accessibilityLabel() } }
    var primaryTitle: String { save.title }
    func setTitle(_ text: String) { titleField.stringValue = text; controlTextDidChange(Notification(name: NSControl.textDidChangeNotification)) }
    func choose(team chat: String?) {
        if let chat { draft.team = chat; draft.owner = "" } else { draft.team = nil; draft.owner = "" }
        rebuildChips(); validate()
    }
    func choose(owner: String) { draft.owner = owner; rebuildMember() }
    func submit() { saveTask(nil) }
}

/// A new Team: its name, the folders it works in, how much it may do
/// unasked, and its roster, chosen in the same roster picker the composer
/// opens. The Mac makes a Code chat of that name for it.
final class TeamSheet: NSObject, NSTextFieldDelegate {
    let window: NSWindow
    let picker: RosterPicker
    private let model: RemoteModel
    private let name = NSTextField()
    private var folders: [String] = []
    private let folderList = Column(spacing: 6)
    private lazy var addFolder = TextButton("Add folder…", symbol: "plus", inset: 6, target: self, action: #selector(showFolders(_:)))
    private let approval = NSSegmentedControl(labels: TaskPaint.approvalTitles.map(\.1), trackingMode: .selectOne, target: nil, action: nil)
    private let approvalNote = Make.label("", Theme.font(11), Theme.secondaryInk, lines: 0)
    private let problem = Make.label("", Theme.font(11.5), Theme.failure, lines: 4, selectable: true)
    private lazy var cancel = PillButton("Cancel", target: self, action: #selector(cancelSheet(_:)))
    private var creating = false
    private var roster: ChatRosterState

    static let side: CGFloat = 300

    init(model: RemoteModel, presets: UserDefaults = .standard) {
        self.model = model
        let seat = ChatRoster.newSeat(after: nil, taken: [], choices: model.pickerChoices)
        roster = ChatRosterState(seats: seat.map { [$0] } ?? [], teamOn: false)
        picker = RosterPicker(roster: roster, presets: presets)
        picker.commitTitle = "Create Team"
        let size = NSSize(width: Self.side + 1 + RosterPicker.size.width, height: RosterPicker.size.height)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        window.backgroundColor = Theme.surface
        let start = model.configuration["workspace"].text.isEmpty ? model.workspaces.first?["path"].text ?? "" : model.configuration["workspace"].text
        if !start.isEmpty { folders = [start] }

        name.isBordered = false
        name.drawsBackground = false
        name.focusRingType = .none
        name.font = Theme.font(16, .semibold)
        name.textColor = Theme.ink
        name.placeholderString = "Team name"
        name.setAccessibilityLabel("Team name")
        name.delegate = self
        approval.target = self
        approval.action = #selector(approvalChanged(_:))
        approval.selectedSegment = 0
        approval.segmentDistribution = .fillEqually
        approval.setAccessibilityLabel("Approval mode")
        // Each mode's dot in its tone, as the board's approval labels draw it.
        for (index, mode) in TaskPaint.approvalTitles.map(\.0).enumerated() {
            let tone = Theme.approvalColor(mode)
            approval.setImage(NSImage(size: NSSize(width: 6, height: 6), flipped: false) { rect in
                tone.setFill()
                NSBezierPath(ovalIn: rect).fill()
                return true
            }, forSegment: index)
            approval.setImageScaling(.scaleNone, forSegment: index)
        }
        problem.isHidden = true
        cancel.keyEquivalent = "\u{1b}"

        func heading(_ text: String) -> NSTextField { Make.label(text, Theme.font(11, .semibold), Theme.secondaryInk) }
        let top = Column(spacing: 6, insets: NSEdgeInsets(top: 16, left: 18, bottom: 14, right: 18))
        top.add(heading("New Team"))
        top.add(name)
        top.add(Make.label("The Team works in a Code thread of this name.", Theme.font(10.5), Theme.secondaryInk, lines: 0))
        let places = Column(spacing: 8, insets: NSEdgeInsets(top: 14, left: 18, bottom: 14, right: 18))
        places.add(heading("Workspaces"))
        places.add(folderList)
        places.add(addFolder, fill: false)
        places.add(Make.label("Tools start in the first folder and can read and patch the others.", Theme.font(10.5), Theme.secondaryInk, lines: 0))
        let tier = Column(spacing: 8, insets: NSEdgeInsets(top: 14, left: 18, bottom: 14, right: 18))
        tier.add(heading("Approval"))
        tier.add(approval)
        tier.add(approvalNote)
        let foot = Column(spacing: 8, insets: NSEdgeInsets(top: 8, left: 18, bottom: 16, right: 18))
        foot.add(problem)
        foot.add(Make.stack(.horizontal, spacing: 8, [Make.spacer(), cancel]))
        let side = Column(spacing: 0)
        side.add(top); side.add(RuleView()); side.add(places); side.add(RuleView()); side.add(tier)
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        side.add(spacer)
        side.add(foot)

        let content = FillView(Theme.pane)
        // Sized before the columns go in, so their autoresizing starts from here.
        content.frame = NSRect(origin: .zero, size: size)
        GlassBackdrop(.float, radius: 0).install(in: content)
        // Its size is the roster picker's height and both columns' width:
        // nothing inside is laid out by constraints that would say so.
        content.widthAnchor.constraint(equalToConstant: size.width).isActive = true
        content.heightAnchor.constraint(equalToConstant: size.height).isActive = true
        side.translatesAutoresizingMaskIntoConstraints = true
        side.frame = NSRect(x: 0, y: 0, width: Self.side, height: size.height)
        side.autoresizingMask = [.height]
        content.addSubview(side)
        let rule = FillView(Theme.Pane.hairline)
        rule.frame = NSRect(x: Self.side, y: 0, width: 1, height: size.height)
        rule.autoresizingMask = [.height]
        content.addSubview(rule)
        picker.onCommit = { [weak self] in self?.create($0) }
        picker.onRefresh = { [weak self] in self?.model.refreshOptions() }
        picker.onClose = { [weak self] in self?.cancelSheet(nil) }
        picker.view.frame = NSRect(x: Self.side + 1, y: 0, width: RosterPicker.size.width, height: size.height)
        picker.view.autoresizingMask = [.height]
        content.addSubview(picker.view)
        window.contentView = content
        window.setContentSize(size)
        window.initialFirstResponder = name
        approvalChanged(nil)
        rebuildFolders()
        update()
    }

    /// The catalogue as it is now, on every refresh while the sheet shows.
    func update(notice: String = "") {
        picker.update(choices: model.pickerChoices, models: model.models, roster: roster, disabled: !model.isConnected || creating,
                      pending: creating, notice: notice)
    }

    private var mode: String { TaskPaint.approvalTitles[max(0, approval.selectedSegment)].0 }

    @objc private func approvalChanged(_ sender: Any?) {
        switch mode {
        case "yolo": approvalNote.stringValue = "Edits files and runs commands in every folder above without asking. Asked once per folder."
        case "accept_edits": approvalNote.stringValue = "Patches in the first folder's repository go ahead; commands and the other folders ask first."
        default: approvalNote.stringValue = "Asks before every edit and command. Answer on the board or in Code."
        }
    }

    /// Every folder the Mac lists or the board shows, for Add folder.
    private var knownFolders: [(path: String, name: String)] {
        var seen = Set<String>(), out: [(path: String, name: String)] = []
        let listed = model.workspaces.map { ($0["path"].text, $0["name"].text) } + (model.board?.folders ?? []).map { ($0.path, $0.name) }
        for folder in listed where !folder.0.isEmpty && seen.insert(folder.0).inserted { out.append((folder.0, folder.1.isEmpty ? folderLabel(folder.0) : folder.1)) }
        return out
    }

    private func rebuildFolders() {
        folderList.removeAll()
        for (index, path) in folders.enumerated() {
            let card = CardView()
            card.radius = Theme.Radius.row
            let icon = NSImageView(image: Symbols.tinted("folder", size: 12, color: Theme.secondaryInk))
            let words = Make.stack(.vertical, spacing: 1, [Make.label(folderLabel(path), Theme.font(12.5, .semibold), Theme.ink),
                                                           Make.label(path, Theme.font(10.5), Theme.secondaryInk)])
            (words.arrangedSubviews.last as? NSTextField)?.lineBreakMode = .byTruncatingMiddle
            var row: [NSView] = [icon, words, Make.spacer()]
            if index == 0 {
                row.append(Make.label("Primary", Theme.font(10.5), Theme.secondaryInk))
            } else {
                let remove = GlyphButton("xmark", size: 9.5, weight: .semibold, side: 20, label: "Remove this folder", target: self, action: #selector(removeFolder(_:)))
                remove.identifier = NSUserInterfaceItemIdentifier(path)
                row.append(remove)
            }
            card.embed(Make.stack(.horizontal, spacing: 10, row), insets: NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10))
            card.toolTip = index == 0 ? path + " · tools start here" : path
            folderList.add(card)
        }
        addFolder.isEnabled = folders.count < 8 && knownFolders.contains { !folders.contains($0.path) }
    }

    @objc private func showFolders(_ sender: NSView) {
        let menu = NSMenu(title: "Add a folder this Team works in")
        for folder in knownFolders where !folders.contains(folder.path) {
            let item = NSMenuItem(title: folder.name, action: #selector(folderChosen(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = folder.path; item.toolTip = folder.path
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }
    @objc private func folderChosen(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String, !folders.contains(path), folders.count < 8 else { return }
        folders.append(path)
        rebuildFolders()
    }
    @objc private func removeFolder(_ sender: NSButton) {
        folders.removeAll { $0 == sender.identifier?.rawValue }
        rebuildFolders()
    }

    @objc private func cancelSheet(_ sender: Any?) {
        guard !creating else { return }
        window.sheetParent?.endSheet(window)
    }

    private func show(_ message: String) {
        problem.stringValue = message
        problem.isHidden = message.isEmpty
    }

    /// The picker's commit, sent as `team_create` with this side's name,
    /// folders and approval mode.
    func create(_ commit: ChatRosterCommit) {
        let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 120 else { show("Name the Team (at most 120 characters)."); window.makeFirstResponder(name); return }
        guard !folders.isEmpty else { show("Choose folders that exist."); return }
        let members: [RemoteValue], execution: RemoteValue?
        switch commit {
        case let .model(choice, effort, speed):
            // One seat: a Team of one, as a board Team keeps its last seat.
            let label = model.pickerChoices.first { $0.id == choice }?.label ?? "Agent"
            members = CompanionRoster.members([ChatRosterSeat(name: label, choice: choice, effort: effort, speed: speed)])
            execution = nil
        case let .team(_, seats, run):
            members = CompanionRoster.members(seats)
            execution = CompanionRoster.execution(run)
        }
        creating = true
        show("")
        update()
        model.tasks(RemoteTasksCommand.createTeam(name: title, folders: folders, approvalMode: mode, members: members, execution: execution)) { [weak self] refusal in
            guard let self else { return }
            self.creating = false
            self.update(notice: refusal ?? "")
            if let refusal { self.show(refusal) } else { self.window.sheetParent?.endSheet(self.window) }
        }
    }

    // MARK: Test access
    func setName(_ text: String) { name.stringValue = text }
    var chosenFolders: [String] { folders }
    func choose(approval mode: String) {
        approval.selectedSegment = TaskPaint.approvalTitles.firstIndex { $0.0 == mode } ?? 0
        approvalChanged(nil)
    }
}

/// "+ Task" on the inspector's Unassigned card: one line for a task's title,
/// added to the chat's Team task board as the Mac's inspector adds one.
final class TeamTaskPopover: NSObject, NSPopoverDelegate, NSTextFieldDelegate {
    private let model: RemoteModel
    private let popover = NSPopover()
    private let field = NSTextField()
    private let problem = Make.label("", Theme.font(11), Theme.failure, lines: 3, selectable: true)
    private lazy var add = PillButton("Add", filled: true, target: self, action: #selector(addTask(_:)))
    private var chat: String?
    private var sending = false

    init(model: RemoteModel) {
        self.model = model
        super.init()
        field.placeholderString = "What needs doing?"
        field.font = Theme.font(13)
        field.setAccessibilityLabel("Task title")
        field.delegate = self
        problem.isHidden = true
        add.keyEquivalent = "\r"
        let column = Column(spacing: 8, insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12))
        column.add(Make.label("New task for this Team", Theme.font(11, .semibold), Theme.secondaryInk))
        column.add(field)
        column.add(problem)
        column.add(Make.stack(.horizontal, spacing: 8, [Make.label("The first member free takes it.", Theme.font(10.5), Theme.secondaryInk), Make.spacer(), add]))
        let content = FillView(Theme.pane)
        content.embed(column)
        content.widthAnchor.constraint(equalToConstant: 300).isActive = true
        let controller = NSViewController()
        controller.view = content
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.delegate = self
    }

    var isShown: Bool { popover.isShown }

    func show(from view: NSView) {
        chat = model.selectedChatID
        field.stringValue = ""
        problem.isHidden = true
        validate()
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
        popover.contentViewController?.view.window?.makeFirstResponder(field)
    }

    func close() { popover.close() }

    /// The chat changed under it: a task is only ever added to the chat it was opened on.
    func update() {
        if popover.isShown, model.selectedChatID != chat, !sending { popover.close() }
        validate()
    }

    private func validate() {
        let title = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        add.isEnabled = !sending && model.isConnected && model.selectedChatID == chat && !title.isEmpty && title.count <= 200
    }

    func controlTextDidChange(_ notification: Notification) { validate() }

    @objc private func addTask(_ sender: Any?) {
        guard add.isEnabled else { return }
        sending = true
        validate()
        model.addTeamTask(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) { [weak self] refusal in
            guard let self else { return }
            self.sending = false
            if let refusal {
                self.problem.stringValue = refusal
                self.problem.isHidden = false
                self.validate()
            } else {
                self.popover.close()
            }
        }
    }

    // MARK: Test access
    func setTitle(_ text: String) { field.stringValue = text; validate() }
    func submit() { addTask(nil) }
}
