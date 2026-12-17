import AppKit
import ProviderHubRemoteCore

/// The inspector's panes, the Mac's five (ChatInspectorTab), in its order.
/// The Team pane holds the Team, its To-dos and its Blackboard as sections.
enum InspectorPane: String, CaseIterable {
    case changes, team, side, processes, browser

    /// What the tab says when it is chosen.
    var label: String {
        switch self {
        case .changes: return "Changes"
        case .team: return "Team"
        case .side: return "Side Chat"
        case .processes: return "Processes"
        case .browser: return "Browser"
        }
    }

    /// Its full name, for the tooltip and VoiceOver.
    var title: String {
        switch self {
        case .changes: return "File Changes"
        case .team: return "Team"
        case .side: return "Side Chat"
        case .processes: return "Background Processes"
        case .browser: return "Browser"
        }
    }

    var symbol: String {
        switch self {
        case .changes: return "filemenu.and.selection"
        case .team: return "person.2"
        case .side: return "bubble.left.and.bubble.right"
        case .processes: return "terminal"
        case .browser: return "globe"
        }
    }

    /// The panes the Mac keeps to itself: where to go instead.
    var elsewhere: String? {
        switch self {
        case .side: return "Side chats open in Provider Hub on your Mac, from this chat’s inspector."
        case .browser: return "The shared browser is in Provider Hub on your Mac, in this chat’s inspector."
        default: return nil
        }
    }

    /// The Mac answers these with fresh data only when asked, so they are
    /// asked again every few seconds while they are on screen.
    var polls: Bool { self == .changes || self == .processes }
}

/// The Team pane's sections that fold, as the Mac's do. The Team itself and
/// its files start open, To-dos and the Blackboard closed.
enum InspectorSection: String, CaseIterable {
    case team, todos, blackboard, files

    var title: String {
        switch self {
        case .team: return "Team"
        case .todos: return "To-dos"
        case .blackboard: return "Blackboard"
        case .files: return "Images & attachments"
        }
    }

    static let openAtFirst: Set<InspectorSection> = [.team, .files]
}

/// What the inspector draws from: the selected chat's control panels.
struct InspectorState: Equatable {
    var chatID = ""
    var connected = false
    /// The Mac has bound this chat here and offers its inspector.
    var ready = false
    var extended = false
    var team = RemoteValue.null
    var changes = RemoteValue.null
    var todos = RemoteValue.null
    var processes = RemoteValue.null
    var blackboard = RemoteValue.null
    /// The chat's Team task board (`teamTasks`), from a Mac with Tasks.
    var teamTasks = RemoteValue.null
    /// The chat is a Team on the Tasks board; nil without Tasks or before the board arrives.
    var onBoard: Bool?
    var canViewInTasks = false
    var models: [RemoteValue] = []
    var route = ""
    var label = ""
    /// The roster picker can change the model or the Team now.
    var editable = false

    init() {}

    init(_ model: RemoteModel) {
        guard let chat = model.selectedChat else { return }
        chatID = chat.id
        connected = model.isConnected
        ready = model.selectionBound && model.controlSurfaceAvailable
        extended = model.extendedControlsAvailable
        guard ready else { return }
        let controls = model.store.controls
        team = controls["team"] ?? .null
        changes = controls["changes"] ?? .null
        todos = controls["todos"] ?? .null
        processes = controls["processes"] ?? .null
        blackboard = controls["blackboard"] ?? .null
        teamTasks = controls["teamTasks"] ?? .null
        onBoard = model.selectedOnBoard
        canViewInTasks = model.board?.contains(chat: chat.id) == true
        models = model.models
        let choice = model.configuration["choice"].text
        route = choice.isEmpty ? chat.route ?? "" : Branding.route(ofChoice: choice)
        label = chat.displayModel
        editable = !models.isEmpty && (team["enabled"].flag ? model.teamEditable : model.configurable)
    }

    /// What one pane is drawn from, so a change elsewhere leaves it alone.
    func inputs(_ pane: InspectorPane) -> [RemoteValue] {
        switch pane {
        case .changes: return [changes]
        case .team: return [team, todos, blackboard, teamTasks, onBoard.map(RemoteValue.bool) ?? .null, .array(models), .bool(editable),
                            .bool(extended), .bool(connected), .bool(canViewInTasks)]
        case .processes: return [processes, team, .array(models)]
        case .side, .browser: return []
        }
    }

    /// A route's look, named as the Mac's catalogue names its model.
    func brand(_ route: String, label: String? = nil) -> Presentation {
        let named = models.first { $0["route"].text == route }?["label"].text
        return Branding.presentation(route: route, label: label ?? named ?? self.label, models: models)
    }

    /// The Team task board as the board's lanes draw it: this chat as a
    /// Team, with the panel's members and rows. Nil without one.
    var taskTeam: RemoteBoardTeam? {
        guard let board = RemoteTeamTasks(teamTasks), board.enabled || !board.tasks.isEmpty else { return nil }
        // Core's board Team, made from the panel's own members and rows: one row shape serves both.
        return RemoteBoardTeam(.object(["chat": .string(chatID), "title": .string(label), "enabled": .bool(board.enabled),
                                  "members": teamTasks["members"], "tasks": teamTasks["tasks"]]))
    }

    /// A member's look, from its route or, before it has run, its choice.
    func brand(member: RemoteValue) -> Presentation {
        let route = member["route"].text.isEmpty ? Branding.route(ofChoice: member["choice"].text) : member["route"].text
        return brand(route, label: member["label"].text)
    }
}

/// The selected chat's inspector: what changed, who is working, what is left
/// to do, what the Team has pinned and what is running. Panes are rebuilt
/// only when what they show changes; between those it draws nothing.
final class InspectorView: FillView {
    /// Called when a pane comes on screen or is refreshed, to ask the Mac for it.
    var onShow: ((InspectorPane) -> Void)?
    /// Runs a control that needs no answer, such as resuming a Team or
    /// starting one member, with its arguments.
    var onControl: ((String, [String: RemoteValue]) -> Void)?
    /// Opens the roster picker from the Team pane's Edit, as the Mac's does.
    var onEditTeam: ((NSView) -> Void)?
    /// Stop Team in the Team section: stops the chat's run, every member's.
    var onStopTeam: (() -> Void)?
    /// "+ Task" on the Team's Unassigned card, from that button.
    var onAddTeamTask: ((NSView) -> Void)?
    /// A Team task moved to another member ("" unassigns), from its menu.
    var onMoveTeamTask: ((RemoteTaskItem, String) -> Void)?
    /// A held task taken back to the Inbox or deleted: a board command.
    var onTasksCommand: ((RemoteCommand) -> Void)?
    /// A Team task's status set, or context pinned to it.
    var onTeamTaskStatus: ((RemoteTaskItem, String) -> Void)?
    var onPinTeamTask: ((RemoteTaskItem, TaskPin) -> Void)?
    /// A held task's words, to edit in the task sheet.
    var onEditHeldTask: ((RemoteTaskItem) -> Void)?
    /// Show on Tasks Board (true) or Remove from Board (false), for this chat.
    var onBoardChange: ((Bool) -> Void)?
    var onViewInTasks: ((String) -> Void)?
    /// Asks the Mac for an image attachment's thumbnail (JPEG bytes, or nil
    /// when it has none) by attachment ID and chat.
    var onThumbnail: ((String, String, @escaping (Data?) -> Void) -> Void)?
    /// Opens a Blackboard attachment: an image in the viewer, a link in the browser.
    var onOpenAttachment: ((RemoteValue, String) -> Void)?
    private(set) var pane = InspectorPane.changes
    /// Thumbnails already fetched, by chat and attachment, and those on their
    /// way; a rebuilt pane reuses them instead of asking again.
    private var thumbnails: [String: NSImage] = [:]
    private var fetching = Set<String>()
    private var tiles: [String: AttachmentTile] = [:]

    private let tabs = InspectorTabs()
    private let summary = Make.label("", Theme.font(11.5), Theme.secondaryInk)
    private lazy var refresh = Make.icon("arrow.clockwise", size: 11.5, label: "Refresh", target: self, action: #selector(refreshPane(_:)))
    private lazy var edit = PillButton("Edit", height: 20, target: self, action: #selector(editTeam(_:)))
    private let scroll = PaneScrollView()
    private let document = FillView()
    private let column = Column(spacing: 8, insets: NSEdgeInsets(top: 4, left: 14, bottom: 18, right: 14))
    private var state = InspectorState()
    private var drawn: (pane: InspectorPane, chat: String, ready: Bool, width: CGFloat, inputs: [RemoteValue])?
    /// What the reader has opened, by file path, commit, or process.
    private var open = Set<String>()
    /// The Team pane's open sections; they stay as left from chat to chat.
    private var sections = InspectorSection.openAtFirst
    private var poll: Timer?
    /// Running processes on show, whose clocks move once a second.
    private var clocks: [ProcessCard] = []
    private var clock: Timer?

    init() {
        super.init(Theme.pane)
        GlassBackdrop(.pane).install(in: self)
        tabs.onSelect = { [weak self] in self?.show($0) }
        tabs.translatesAutoresizingMaskIntoConstraints = false
        refresh.contentTintColor = Theme.tertiaryInk
        addSubview(tabs)
        addSubview(summary)
        addSubview(refresh)
        edit.toolTip = "Choose the model, or change the Team"
        edit.isHidden = true
        addSubview(edit)

        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(column)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let rule = RuleView()
        rule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rule)

        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            tabs.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            tabs.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            tabs.heightAnchor.constraint(equalToConstant: 30),
            rule.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 8),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            summary.centerYAnchor.constraint(equalTo: refresh.centerYAnchor),
            summary.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            summary.trailingAnchor.constraint(lessThanOrEqualTo: edit.leadingAnchor, constant: -8),
            edit.centerYAnchor.constraint(equalTo: refresh.centerYAnchor),
            edit.trailingAnchor.constraint(equalTo: refresh.leadingAnchor, constant: -8),
            refresh.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 9),
            refresh.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            refresh.widthAnchor.constraint(equalToConstant: 18),
            refresh.heightAnchor.constraint(equalToConstant: 18),
            scroll.topAnchor.constraint(equalTo: refresh.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            column.topAnchor.constraint(equalTo: document.topAnchor),
            column.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            column.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        tabs.selected = pane
    }
    required init?(coder: NSCoder) { nil }

    func show(_ next: InspectorPane) {
        pane = next
        tabs.selected = next
        onShow?(next)
        schedulePoll()
        draw()
    }

    func update(_ model: RemoteModel) {
        let next = InspectorState(model)
        // A chat the Mac has just bound here is asked for this pane, as a
        // newly chosen pane is.
        let arrived = next.ready && (next.chatID != state.chatID || !state.ready)
        if next.chatID != state.chatID {
            open.removeAll()
            scroll.contentView.scroll(to: .zero)
        }
        state = next
        if arrived { onShow?(pane) }
        draw()
    }

    override func layout() {
        super.layout()
        draw()
    }

    override func viewDidHide() { super.viewDidHide(); schedulePoll(); scheduleClock() }
    override func viewDidUnhide() { super.viewDidUnhide(); schedulePoll(); draw(); scheduleClock() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); schedulePoll(); scheduleClock() }

    @objc private func refreshPane(_ sender: Any?) { onShow?(pane) }
    @objc private func editTeam(_ sender: NSButton) { onEditTeam?(sender) }

    private func schedulePoll() {
        let wanted = pane.polls && window != nil && !isHiddenOrHasHiddenAncestor
        guard wanted != (poll != nil) else { return }
        poll?.invalidate(); poll = nil
        guard wanted else { return }
        let timer = Timer(timeInterval: 2.5, repeats: true) { [weak self] _ in
            guard let self, self.window?.occlusionState.contains(.visible) == true else { return }
            self.onShow?(self.pane)
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
    }

    /// One timer for every running process's clock, and only while one shows.
    private func scheduleClock() {
        let wanted = !clocks.isEmpty && window != nil && !isHiddenOrHasHiddenAncestor
        guard wanted != (clock != nil) else { return }
        clock?.invalidate(); clock = nil
        guard wanted else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.window?.occlusionState.contains(.visible) == true else { return }
            let now = Date()
            self.clocks.forEach { $0.tick(now) }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    // MARK: Drawing the pane

    /// The width a row's text has, inside the column's margins. A legacy
    /// scroller's width is set aside whether it shows or not, so its coming
    /// and going never changes the width and rebuilds the pane.
    private var width: CGFloat {
        let gutter = NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        return max(160, scroll.frame.width - gutter - column.edgeInsets.left - column.edgeInsets.right)
    }

    private func draw() {
        guard !isHidden, scroll.frame.width > 0 else { return }
        let key = (pane: pane, chat: state.chatID, ready: state.ready, width: width, inputs: state.inputs(pane))
        if let drawn, drawn.pane == key.pane, drawn.chat == key.chat, drawn.ready == key.ready, drawn.width == key.width,
           drawn.inputs == key.inputs { return }
        drawn = key
        column.removeAll()
        clocks.removeAll()
        defer { scheduleClock() }
        refresh.isHidden = pane.elsewhere != nil || !state.ready
        edit.isHidden = pane != .team || !state.ready
        edit.isEnabled = state.editable
        summary.stringValue = pane.title
        if let elsewhere = pane.elsewhere {
            add(text(elsewhere, Theme.font(12), Theme.secondaryInk))
            return
        }
        guard state.ready else {
            note(state.connected ? "Opening this chat…" : "Your Mac is offline",
                 state.connected ? "Its details appear once your Mac has sent them." : "The inspector fills in again once it reconnects.")
            return
        }
        switch pane {
        case .changes: changes()
        case .team: teamPane()
        case .processes: processes()
        case .side, .browser: break
        }
    }

    private func add(_ view: NSView, gap: CGFloat? = nil) {
        column.add(view)
        if let gap, let previous = column.arrangedSubviews.dropLast().last { column.setCustomSpacing(gap, after: previous) }
    }

    private func text(_ string: String, _ font: NSFont, _ color: NSColor, selectable: Bool = false) -> NSTextField {
        wrapped(string, font, color, width: width, selectable: selectable)
    }

    private func note(_ title: String, _ detail: String) {
        add(text(title, Theme.font(12.5, .medium), Theme.ink))
        add(text(detail, Theme.font(11.5), Theme.secondaryInk), gap: 3)
    }

    private func caption(_ string: String) -> NSTextField { text(string, Theme.font(11, .semibold), Theme.secondaryInk) }

    // MARK: Changes

    private func changes() {
        let files = state.changes["files"].rows, commits = state.changes["commits"].rows
        guard state.changes != .null else {
            summary.stringValue = "Changes"
            note("Reading the checkout…", "Your Mac is listing what this chat has changed.")
            return
        }
        let added = files.reduce(0) { $0 + $1["added"].int }, removed = files.reduce(0) { $0 + $1["deleted"].int }
        var parts = [files.count == 1 ? "1 changed file" : "\(files.count) changed files"]
        if !commits.isEmpty { parts.append(commits.count == 1 ? "1 commit this turn" : "\(commits.count) commits this turn") }
        summary.stringValue = parts.joined(separator: " · ") + (added + removed > 0 ? "  +\(added) \u{2212}\(removed)" : "")
        if files.isEmpty, commits.isEmpty { note("No file changes", "Refresh to inspect the selected chat’s checkout on your Mac.") }
        for file in files { fileRow(file, key: "file|" + file["path"].text) }
        if !commits.isEmpty { add(caption("Committed this turn"), gap: 14) }
        for commit in commits {
            let key = "commit|" + commit["hash"].text
            let hash = String(commit["hash"].text.prefix(7)), subject = commit["subject"].text, author = commit["author"].text
            let row = DisclosureRow(height: 40, label: "Commit \(hash), \(subject), by \(author)", open: open.contains(key)) { rect in
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                NSAttributedString(string: subject, attributes: [.font: Theme.font(12, .medium), .foregroundColor: Theme.ink, .paragraphStyle: style])
                    .draw(with: NSRect(x: rect.minX, y: rect.minY + 4, width: rect.width, height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                let line = NSMutableAttributedString(string: hash, attributes: [.font: Theme.mono(10.5), .foregroundColor: Theme.secondaryInk, .paragraphStyle: style])
                line.append(NSAttributedString(string: author.isEmpty ? "" : " · " + author, attributes: [.font: Theme.font(11), .foregroundColor: Theme.secondaryInk]))
                line.draw(with: NSRect(x: rect.minX, y: rect.minY + 21, width: rect.width, height: 15), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
            row.onToggle = { [weak self] in self?.toggle(key) }
            add(row)
            if open.contains(key) { for file in commit["files"].rows { fileRow(file, key: key + "|" + file["path"].text) } }
        }
        if state.changes["truncated"].flag {
            add(text("Showing a bounded preview. Full diffs stay on your Mac.", Theme.font(11), Theme.tertiaryInk), gap: 12)
        }
    }

    private func fileRow(_ file: RemoteValue, key: String) {
        let path = file["path"].text, status = file["status"].text, binary = file["binary"].flag
        let added = file["added"].int, removed = file["deleted"].int
        let letter = status.isEmpty && !file["oldPath"].text.isEmpty ? "R" : status == "?" ? "A" : String(status.prefix(1))
        let tone: NSColor = letter == "A" ? Theme.added : letter == "D" || letter == "U" ? Theme.removed : Theme.secondaryInk
        let change: String
        switch letter {
        case "A": change = "Added"
        case "D": change = "Deleted"
        case "R": change = "Renamed"
        case "M": change = "Modified"
        default: change = ""
        }
        let label = [path, change, binary ? "binary" : "\(added) added, \(removed) removed"].filter { !$0.isEmpty }.joined(separator: ", ")
        let row = DisclosureRow(height: 26, label: label, open: open.contains(key)) { rect in
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            if !letter.isEmpty {
                let chip = NSRect(x: rect.minX, y: rect.midY - 8, width: 16, height: 16)
                tone.withAlphaComponent(0.16).setFill()
                NSBezierPath(roundedRect: chip, xRadius: 4, yRadius: 4).fill()
                let mark = NSAttributedString(string: letter, attributes: [.font: Theme.font(9.5, .bold), .foregroundColor: tone])
                let size = mark.size()
                mark.draw(at: NSPoint(x: chip.midX - size.width / 2, y: chip.midY - size.height / 2))
            }
            let counts = NSMutableAttributedString()
            if binary {
                counts.append(NSAttributedString(string: "Binary", attributes: [.font: Theme.font(11), .foregroundColor: Theme.secondaryInk]))
            } else {
                // As the Mac counts lines: digits that line up, and a side
                // with nothing to count goes quiet.
                let digits = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                counts.append(NSAttributedString(string: "+\(added)", attributes: [.font: digits, .foregroundColor: added > 0 ? Theme.added : Theme.tertiaryInk]))
                counts.append(NSAttributedString(string: " \u{2212}\(removed)", attributes: [.font: digits, .foregroundColor: removed > 0 ? Theme.removed : Theme.tertiaryInk]))
            }
            let countWidth = ceil(counts.size().width)
            counts.draw(at: NSPoint(x: rect.maxX - countWidth, y: rect.midY - counts.size().height / 2))
            let name = NSMutableAttributedString(string: (path as NSString).lastPathComponent,
                                                 attributes: [.font: Theme.font(12, .medium), .foregroundColor: Theme.ink, .paragraphStyle: style])
            let folder = (path as NSString).deletingLastPathComponent
            if !folder.isEmpty {
                name.append(NSAttributedString(string: "  " + folder, attributes: [.font: Theme.font(11), .foregroundColor: Theme.tertiaryInk, .paragraphStyle: style]))
            }
            let left = rect.minX + (letter.isEmpty ? 0 : 23)
            name.draw(with: NSRect(x: left, y: rect.midY - 8.5, width: max(0, rect.maxX - countWidth - 10 - left), height: 17),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        row.toolTip = path
        row.onToggle = { [weak self] in self?.toggle(key) }
        add(row, gap: 2)
        guard open.contains(key) else { return }
        let diff = file["diff"].text
        if binary || diff.isEmpty {
            add(text(binary ? "A binary file; its contents stay on your Mac." : "No textual diff was recorded for this file.",
                     Theme.font(11), Theme.secondaryInk), gap: 2)
        } else {
            add(DiffView(diff, width: width), gap: 2)
        }
    }

    private func toggle(_ key: String) {
        if open.contains(key) { open.remove(key) } else { open.insert(key) }
        drawn = nil
        draw()
    }

    // MARK: Team

    /// The Mac's Team pane: the Team, then its To-dos, its Blackboard and the
    /// Blackboard's files, each a section that folds, with a rule between.
    private func teamPane() {
        let members = state.team["members"].rows
        let working = members.filter { $0["status"].text == "working" }.count
        summary.stringValue = members.isEmpty ? "Team" : "\(members.count) members" + (working > 0 ? " · \(working) working" : "")
        if state.canViewInTasks {
            column.add(TextButton("View in Tasks", symbol: "checklist", target: self, action: #selector(viewInTasks)), fill: false)
        }
        teamSection(members)
        rule()
        todosSection()
        rule()
        blackboardSection()
        if state.extended {
            rule()
            filesSection()
        }
    }

    /// Opens a section of the Team pane and shows the pane, as a menu or a
    /// snapshot asks.
    func reveal(_ section: InspectorSection) {
        sections.insert(section)
        drawn = nil
        show(.team)
    }

    private func rule() {
        add(RuleView(), gap: 14)
        if let last = column.arrangedSubviews.last { column.setCustomSpacing(14, after: last) }
    }

    /// A section's title row: the chevron, the name, its count, and whatever
    /// the section keeps at its trailing end.
    private func header(_ section: InspectorSection, count: String? = nil, help: String? = nil, trailing: NSView? = nil) -> Bool {
        let open = sections.contains(section)
        let row = SectionHeader(section.title, count: count, open: open, trailing: trailing)
        row.toolTip = help
        row.onToggle = { [weak self] in
            guard let self else { return }
            if self.sections.contains(section) { self.sections.remove(section) } else { self.sections.insert(section) }
            self.drawn = nil
            self.draw()
        }
        add(row)
        return open
    }

    /// Who is on the Team and how far each has got, as the iOS companion and
    /// the Mac show it: each member with its own start or stop, and Resume.
    /// Who is on the Team is chosen in the roster picker, from Edit above or
    /// the model chip in the composer, as on the Mac.
    private func teamSection(_ members: [RemoteValue]) {
        var stop: NSView?
        if state.team["enabled"].flag, members.contains(where: { $0["status"].text == "working" }), state.connected {
            let button = NSButton(title: "", target: self, action: #selector(stopTeam(_:)))
            button.isBordered = false
            button.attributedTitle = NSAttributedString(string: "Stop Team", attributes: [.font: Theme.font(11.5, .medium), .foregroundColor: Theme.failure])
            button.setAccessibilityLabel("Stop Team")
            button.toolTip = "Stop every member’s current run"
            stop = button
        }
        guard header(.team, trailing: stop) else { return }
        boardLine()
        guard !members.isEmpty else {
            add(text("Add members with Edit, or from the model chip in the composer.", Theme.font(11.5), Theme.secondaryInk), gap: 10)
            return
        }
        let mode = state.team["execution"]["mode"].text
        let panel = state.team["execution"]["structure"].text == "panel"
        let detail = panel ? "Panel · The Boss and Captains dispatch tasks to members."
            : mode == "contribution" ? "One contribution each." : "One task, worked independently."
        add(text(detail, Theme.font(11.5), Theme.secondaryInk), gap: 10)
        if !state.team["enabled"].flag {
            // The roster picker offers a roster of two or more back.
            add(text(members.count > 1 ? "Team is off. Edit, or the model chip in the composer, restores it." : "Team is off.",
                     Theme.font(11.5), Theme.secondaryInk), gap: 6)
        }
        let control = state.connected && state.ready && state.team["enabled"].flag
        let needsInput = members.contains { $0["status"].text == "needs_input" }
        // The Team's task board, as the Mac's inspector: Unassigned first,
        // then each member's tasks under its card.
        let tasks = state.taskTeam
        if let tasks { add(taskLane(.unassigned, tasks), gap: 10) }
        defer {
            if tasks != nil, RemoteTeamTasks(state.teamTasks)?.truncated == true {
                add(text(TasksBoardView.truncatedNote, Theme.font(11), Theme.tertiaryInk), gap: 10)
            }
        }
        let live = state.connected && state.ready
        for member in members {
            let card = MemberCard(member, brand: state.brand(member: member), width: width, canControl: control, needsInput: needsInput, panel: panel) { [weak self] start in
                self?.onControl?(start ? "team_member_start" : "team_member_stop", ["member": member["id"]])
            }
            // A task chip dropped on the member's card is assigned to it, as
            // on the Mac, so a member with no tasks yet takes one too.
            if let tasks {
                let owner = member["id"].text
                card.drops.accepts = { drag in live && !owner.isEmpty && drag.team == tasks.chat && drag.owner != owner }
                card.drops.onDrop = { [weak self] drag in
                    if let task = tasks.tasks.first(where: { $0.id == drag.task }) { self?.onMoveTeamTask?(task, owner) }
                }
                card.setAccessibilityHelp("Drop a task chip here to assign it to \(member["name"].text).")
            }
            add(card, gap: 8)
            if let tasks, let seat = tasks.members.first(where: { $0.id == member["id"].text }),
               TaskLane.height(.member(seat), team: tasks, width: width, bare: true) > 0 {
                add(taskLane(.member(seat), tasks), gap: 6)
            }
        }
        if ["stopped", "interrupted", "error", "limit_reached"].contains(state.team["status"].text), state.connected {
            let resume = PillButton("Resume Team", target: self, action: #selector(resumeTeam(_:)))
            column.add(resume, fill: false)
            if let last = column.arrangedSubviews.dropLast().last { column.setCustomSpacing(12, after: last) }
        }
    }

    /// Whether the chat is on the Tasks board, and the way on or off it.
    private func boardLine() {
        guard let onBoard = state.onBoard, state.connected else { return }
        let words = Make.label(onBoard ? "On the Tasks board." : "Not on the Tasks board.", Theme.font(11.5), Theme.secondaryInk)
        let button = TextButton(onBoard ? "Remove from Board" : "Show on Tasks Board", symbol: onBoard ? nil : "plus", inset: 6,
                                target: self, action: #selector(boardPressed(_:)))
        button.toolTip = onBoard ? "The chat and its tasks stay as they are." : "The board runs this chat's Team when it has tasks, within its limit."
        button.identifier = NSUserInterfaceItemIdentifier(onBoard ? "remove" : "add")
        add(Make.stack(.horizontal, spacing: 6, [words, Make.spacer(), button]), gap: 8)
    }
    @objc private func boardPressed(_ sender: NSButton) { onBoardChange?(sender.identifier?.rawValue == "add") }
    @objc private func viewInTasks() { onViewInTasks?(state.chatID) }

    /// One of the Team task board's lanes, sized to the pane's width.
    private func taskLane(_ kind: TaskLane.Kind, _ team: RemoteBoardTeam) -> TaskLane {
        let bare = kind != .unassigned
        let lane = TaskLane(kind, team: team, models: state.models, bare: bare)
        lane.translatesAutoresizingMaskIntoConstraints = false
        lane.heightAnchor.constraint(equalToConstant: TaskLane.height(kind, team: team, width: width, bare: bare)).isActive = true
        let live = state.connected && state.ready
        lane.onAddTask = { [weak self, weak lane] in if live, let lane { self?.onAddTeamTask?(lane.addButton) } }
        lane.onAssign = { [weak self] task, owner in
            guard live, owner != task.owner else { return }
            self?.onMoveTeamTask?(task, owner)
        }
        lane.onTakeBack = { [weak self] in if live { self?.onTasksCommand?(RemoteTasksCommand.takeBack(task: $0.id, team: team.chat)) } }
        lane.onDelete = { [weak self] in if live { self?.onTasksCommand?(RemoteTasksCommand.delete(task: $0.id, team: team.chat)) } }
        lane.onSendNow = { [weak self] in if live { self?.onTasksCommand?(RemoteTasksCommand.sendNow(team: team.chat)) } }
        lane.onEdit = { [weak self] in if live { self?.onEditHeldTask?($0) } }
        // Status and pins are this chat's own controls, as on the Mac's inspector.
        lane.annotates = true
        lane.pins = TaskPin.choices(blackboard: state.blackboard, todos: state.todos)
        lane.onStatus = { [weak self] task, status in if live, status != task.status { self?.onTeamTaskStatus?(task, status) } }
        lane.onPin = { [weak self] task, pin in if live { self?.onPinTeamTask?(task, pin) } }
        // A task dragged from another lane of this Team moves here.
        let owner = lane.owner
        lane.drops.accepts = { drag in live && drag.team == team.chat && drag.owner != owner }
        lane.drops.onDrop = { [weak self] drag in
            if let task = team.tasks.first(where: { $0.id == drag.task }) { self?.onMoveTeamTask?(task, owner) }
        }
        return lane
    }

    @objc private func resumeTeam(_ sender: Any?) { onControl?("team_resume", [:]) }
    @objc private func stopTeam(_ sender: Any?) { onStopTeam?() }

    /// Each lane's list, as the Mac's To-dos section draws it.
    private func todosSection() {
        let lists = TodoLists(state.todos)
        let team = lists?.team ?? state.team["enabled"].flag
        var count: String?
        if let lists, !lists.isEmpty {
            count = "\(lists.all.reduce(0) { $0 + $1.done })/\(lists.all.reduce(0) { $0 + $1.total })"
        }
        let help = team ? "Each member keeps its own list, and any member can claim items on the shared list. A member's replacement model resumes from its list."
            : "The model's plan for this chat. A model you switch to resumes from it."
        guard header(.todos, count: count, help: help) else { return }
        guard let lists, !lists.isEmpty else {
            add(text(team ? "No to-dos yet. Each member keeps its own list, and any member can claim items on the shared list."
                     : "No to-dos yet. Models keep one here for multi-step work; a model you switch to resumes from it.",
                     Theme.font(11.5), Theme.secondaryInk), gap: 8)
            return
        }
        let members = state.team["members"].rows
        for lane in lists.all where !lane.items.isEmpty {
            let shared = lane.id == lists.shared?.id
            let member = members.first { $0["id"].text == lane.id }
            let brand = member.map(state.brand(member:)) ?? state.brand(lane.route.isEmpty ? state.route : lane.route)
            let name = !lane.name.isEmpty ? lane.name : shared ? "Shared" : brand.label
            add(LaneCard(lane, name: name, brand: shared ? nil : brand, width: width), gap: 8)
        }
    }

    /// What the Team has pinned, newest first, as the Mac's Blackboard section.
    private func blackboardSection() {
        guard state.extended else {
            guard header(.blackboard) else { return }
            note("The Blackboard needs a newer Provider Hub", "Update Provider Hub on your Mac to see what the Team has pinned.")
            return
        }
        let posts = state.blackboard["posts"].rows.sorted { $0["updated"].text > $1["updated"].text }
        let limit = state.blackboard["limits"]["posts"].optionalInt ?? 48
        let loaded = state.blackboard != .null
        guard header(.blackboard, count: loaded ? "\(posts.count)/\(limit)" : nil, help: "Posts on this chat's board") else { return }
        add(text("Pinned facts, decisions and files every member and you can refer to. Posts are reference notes, not verified facts.",
                 Theme.font(10.5), Theme.secondaryInk), gap: 8)
        guard loaded else {
            add(text("Loading…", Theme.font(12), Theme.secondaryInk), gap: 8)
            return
        }
        if posts.isEmpty { add(text("No posts yet.", Theme.font(11.5), Theme.secondaryInk), gap: 8) }
        for post in posts {
            let mine = post["author"].text == "user"
            add(PostCard(post, brand: mine ? nil : state.brand(post["route"].text, label: post["authorName"].text), width: width), gap: 8)
        }
        add(text("To pin a post, use the Blackboard in Provider Hub on your Mac.", Theme.font(11), Theme.tertiaryInk), gap: 10)
    }

    /// The Blackboard's images and attachments, a section of their own that
    /// stays open when the posts fold, as on the Mac.
    private func filesSection() {
        let files = state.blackboard["attachments"].rows
        let loaded = state.blackboard != .null
        guard header(.files, count: loaded ? "\(files.count)" : nil) else { return }
        guard loaded else {
            add(text("Loading…", Theme.font(12), Theme.secondaryInk), gap: 8)
            return
        }
        guard !files.isEmpty else {
            add(text("Images and files pinned on your Mac, and message attachments, appear here.", Theme.font(11.5), Theme.secondaryInk), gap: 8)
            return
        }
        // Tiles as the Mac's inspector draws them: the image itself once its
        // thumbnail arrives, a kind glyph until then (and for other files).
        let chat = state.chatID
        let shown = Array(files.prefix(AttachmentGrid.limit))
        tiles.removeAll()
        let grid = AttachmentGrid(width: width)
        for file in shown {
            let key = chat + "|" + file["id"].text
            let tile = AttachmentTile(file)
            tile.image = thumbnails[key]
            tile.onOpen = { [weak self] in self?.onOpenAttachment?(file, chat) }
            tiles[key] = tile
            grid.add(tile)
            thumbnail(file, chat: chat, key: key)
        }
        add(grid, gap: 8)
        if files.count > shown.count {
            add(text("\(files.count - shown.count) more on the Blackboard in Provider Hub on your Mac.", Theme.font(11), Theme.tertiaryInk), gap: 6)
        }
    }

    /// Asks once for an image's thumbnail; it lands on whichever tile shows
    /// that attachment when it arrives, without rebuilding the pane.
    private func thumbnail(_ file: RemoteValue, chat: String, key: String) {
        guard file["kind"].text == "image", file["url"].text.isEmpty, thumbnails[key] == nil, !fetching.contains(key),
              let onThumbnail, state.connected else { return }
        fetching.insert(key)
        onThumbnail(file["id"].text, chat) { [weak self] data in
            DispatchQueue.main.async {
                guard let self else { return }
                self.fetching.remove(key)
                guard let data, let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else {
                    self.tiles[key]?.failed = true
                    return
                }
                if self.thumbnails.count >= 96, let victim = self.thumbnails.keys.first { self.thumbnails.removeValue(forKey: victim) }
                self.thumbnails[key] = image
                self.tiles[key]?.image = image
            }
        }
    }

    // MARK: Processes

    private func processes() {
        let rows = state.processes.rows
        let running = rows.filter { ["running", "stopping"].contains($0["status"].text) }
        summary.stringValue = rows.isEmpty ? "Processes" : [running.isEmpty ? nil : "\(running.count) running",
                                                            rows.count > running.count ? "\(rows.count - running.count) finished" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        guard !rows.isEmpty else {
            note("No background processes", "Processes this chat and its Team start on your Mac appear here.")
            return
        }
        let members = state.team["members"].rows
        let finished = rows.filter { !["running", "stopping"].contains($0["status"].text) }
        for (index, process) in (running + finished).enumerated() {
            if index == running.count, !running.isEmpty { add(caption("Finished"), gap: 14) }
            let member = members.first { $0["id"] == process["memberID"] && process["memberID"] != .null }
            let brand = state.brand(process["route"].text.isEmpty ? state.route : process["route"].text)
            let owner = member?["name"].text ?? brand.label
            let key = "process|" + process["id"].text
            let card = ProcessCard(process, owner: owner, brand: brand, open: open.contains(key))
            card.onToggle = { [weak self] in self?.toggle(key) }
            if card.isRunning { clocks.append(card) }
            add(card, gap: index == 0 ? nil : 8)
        }
        add(text("Background processes keep running between turns. Stop them in Provider Hub on your Mac.", Theme.font(11), Theme.tertiaryInk), gap: 12)
    }
}

// MARK: - Pieces

/// The row of pane tabs. Every tab is a button; the selected one also says
/// its name, and the others share what width is left.
final class InspectorTabs: NSView {
    var onSelect: ((InspectorPane) -> Void)?
    var selected = InspectorPane.changes {
        didSet { buttons.forEach { $0.isSelected = $0.pane == selected }; needsLayout = true }
    }
    private var buttons: [TabButton] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        for pane in InspectorPane.allCases {
            let button = TabButton(pane, target: self, action: #selector(choose(_:)))
            buttons.append(button)
            addSubview(button)
        }
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Inspector")
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        guard let chosen = buttons.first(where: \.isSelected) else { return }
        let wide = min(bounds.width * 0.45, chosen.fullWidth)
        let narrow = (bounds.width - wide) / CGFloat(max(1, buttons.count - 1))
        var x: CGFloat = 0
        for button in buttons {
            let width = button.isSelected ? wide : narrow
            button.frame = NSRect(x: x.rounded(), y: 0, width: (x + width).rounded() - x.rounded(), height: bounds.height)
            x += width
        }
    }

    @objc private func choose(_ sender: TabButton) { onSelect?(sender.pane) }
}

private final class TabButton: NSButton {
    let pane: InspectorPane
    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            setAccessibilityValue(isSelected ? "selected" : "")
            needsDisplay = true
        }
    }
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?
    private let icon: NSImage
    private let label: NSAttributedString

    init(_ pane: InspectorPane, target: AnyObject?, action: Selector) {
        self.pane = pane
        icon = Symbols.image(pane.symbol, size: 12.5, weight: .medium)
        label = NSAttributedString(string: pane.label, attributes: [.font: Theme.font(12, .semibold)])
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        toolTip = pane.title
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(pane.title)
    }
    required init?(coder: NSCoder) { nil }

    /// Room for the symbol and the name side by side.
    var fullWidth: CGFloat { 12 + icon.size.width + 6 + ceil(label.size().width) + 12 }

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
        let plate = bounds.insetBy(dx: 2, dy: 1)
        if isSelected || hovered || isHighlighted {
            (isSelected ? Theme.Pane.selection : Theme.Pane.raised).setFill()
            NSBezierPath(roundedRect: plate, xRadius: Theme.Radius.chip, yRadius: Theme.Radius.chip).fill()
        }
        let color = isSelected ? Theme.ink : Theme.secondaryInk
        let tinted = NSImage(size: icon.size, flipped: false) { rect in
            self.icon.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        let showsName = isSelected && bounds.width >= fullWidth - 1
        let total = icon.size.width + (showsName ? 6 + ceil(label.size().width) : 0)
        var x = (bounds.midX - total / 2).rounded()
        tinted.draw(in: NSRect(x: x, y: bounds.midY - icon.size.height / 2, width: icon.size.width, height: icon.size.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        guard showsName else { return }
        x += icon.size.width + 6
        let name = NSMutableAttributedString(attributedString: label)
        name.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: name.length))
        name.draw(at: NSPoint(x: x, y: bounds.midY - name.size().height / 2))
    }
}

/// A Team pane section's title row, as the Mac's ChatInspectorSectionLabel:
/// a quiet chevron, the name in 13 pt semibold, then its count. The whole
/// row folds the section; a button at its trailing end keeps its own clicks.
final class SectionHeader: NSButton {
    var onToggle: (() -> Void)?
    private let name: String
    private let count: String?
    private let isOpen: Bool

    init(_ name: String, count: String?, open: Bool, trailing: NSView?) {
        self.name = name
        self.count = count
        self.isOpen = open
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(pressed(_:))
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(name + (count.map { ", " + $0 } ?? ""))
        setAccessibilityExpanded(open)
        if let trailing {
            trailing.translatesAutoresizingMaskIntoConstraints = false
            addSubview(trailing)
            NSLayoutConstraint.activate([
                trailing.trailingAnchor.constraint(equalTo: trailingAnchor),
                trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 22) }

    override func draw(_ dirtyRect: NSRect) {
        Disclosure.draw(open: isOpen, centre: NSPoint(x: 5, y: bounds.midY), flipped: true, unit: 1.1, color: Theme.secondaryInk)
        let title = NSAttributedString(string: name, attributes: [.font: Theme.font(13, .semibold), .foregroundColor: Theme.ink])
        let size = title.size()
        title.draw(at: NSPoint(x: 16, y: bounds.midY - size.height / 2))
        guard let count else { return }
        let digits = NSAttributedString(string: count, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                                                                     .foregroundColor: Theme.secondaryInk])
        digits.draw(at: NSPoint(x: 16 + ceil(size.width) + 6, y: bounds.midY - digits.size().height / 2))
    }

    @objc private func pressed(_ sender: Any?) { onToggle?() }

    /// For tests: what the row says.
    var shown: String { (isOpen ? "v " : "> ") + name + (count.map { " " + $0 } ?? "") }
}

/// A row that opens what is under it: drawn, so a long list costs no layout,
/// and a button, so the keyboard and VoiceOver reach it.
final class DisclosureRow: NSButton {
    var onToggle: (() -> Void)?
    private let height: CGFloat
    private let isOpen: Bool
    private let paint: (NSRect) -> Void
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(height: CGFloat, label: String, open: Bool, paint: @escaping (NSRect) -> Void) {
        self.height = height
        self.isOpen = open
        self.paint = paint
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(pressed(_:))
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(label)
        setAccessibilityExpanded(open)
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: height) }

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
        if hovered || isHighlighted {
            Theme.Pane.raised.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: -6, dy: 0), xRadius: Theme.Radius.chip, yRadius: Theme.Radius.chip).fill()
        }
        paint(NSRect(x: 0, y: 0, width: bounds.width - 16, height: bounds.height))
        Disclosure.draw(open: isOpen, centre: NSPoint(x: bounds.maxX - 5, y: min(bounds.midY, 13)), flipped: true)
    }

    @objc private func pressed(_ sender: Any?) { onToggle?() }
}

/// The chevron every disclosure draws: right when closed, down when open.
enum Disclosure {
    static func draw(open: Bool, centre: NSPoint, flipped: Bool, unit: CGFloat = 1, color: NSColor = Theme.tertiaryInk) {
        let path = NSBezierPath()
        let down: CGFloat = flipped ? 1 : -1
        if open {
            path.move(to: NSPoint(x: centre.x - 3.5 * unit, y: centre.y - 1.75 * unit * down))
            path.line(to: NSPoint(x: centre.x, y: centre.y + 1.75 * unit * down))
            path.line(to: NSPoint(x: centre.x + 3.5 * unit, y: centre.y - 1.75 * unit * down))
        } else {
            path.move(to: NSPoint(x: centre.x - 1.75 * unit, y: centre.y - 3.5 * unit))
            path.line(to: NSPoint(x: centre.x + 1.75 * unit, y: centre.y))
            path.line(to: NSPoint(x: centre.x - 1.75 * unit, y: centre.y + 3.5 * unit))
        }
        path.lineWidth = 1.3 * unit
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }
}

/// A unified diff in a well, one line per row with the added and removed
/// lines washed in their colours. Long lines are cut, not wrapped, as in the
/// Mac's inspector; the whole diff is a few hundred lines at most.
private final class DiffView: NSView {
    private let lines: [(String, NSColor, NSColor?)]
    private let more: Int
    private static let font = Theme.mono(10.5), lineHeight: CGFloat = 15, pad: CGFloat = 8, shown = 80

    init(_ diff: String, width: CGFloat) {
        let all = diff.components(separatedBy: "\n").map { line -> (String, NSColor, NSColor?) in
            if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") { return (line, Theme.secondaryInk, nil) }
            if line.hasPrefix("@@") { return (line, Theme.secondaryInk, nil) }
            if line.hasPrefix("+") { return (line, Theme.ink, Theme.added.withAlphaComponent(0.14)) }
            if line.hasPrefix("-") { return (line, Theme.ink, Theme.removed.withAlphaComponent(0.14)) }
            return (line, Theme.ink, nil)
        }
        lines = Array(all.prefix(Self.shown))
        more = max(0, all.count - Self.shown)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Diff")
        setAccessibilityValue(diff)
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(lines.count + (more > 0 ? 1 : 0)) * Self.lineHeight + Self.pad * 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        let well = NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.row, yRadius: Theme.Radius.row)
        Theme.Pane.card.setFill()
        well.fill()
        NSGraphicsContext.saveGraphicsState()
        well.addClip()
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byClipping
        var y = Self.pad
        for (line, ink, wash) in lines {
            if let wash {
                NSRect(x: 0, y: y, width: bounds.width, height: Self.lineHeight).paint(wash)
            }
            NSAttributedString(string: line.isEmpty ? " " : String(line.prefix(300)),
                               attributes: [.font: Self.font, .foregroundColor: ink, .paragraphStyle: style])
                .draw(with: NSRect(x: Self.pad, y: y + 1, width: bounds.width - Self.pad * 2, height: Self.lineHeight),
                      options: [.usesLineFragmentOrigin])
            y += Self.lineHeight
        }
        if more > 0 {
            NSAttributedString(string: "… \(more) more lines", attributes: [.font: Self.font, .foregroundColor: Theme.tertiaryInk])
                .draw(at: NSPoint(x: Self.pad, y: y + 1))
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// A member's or a process's state as a small pill: a spinner while working,
/// a hand when it waits on the user, a triangle when it failed. As on the
/// Mac, a tinted pill's words are in ink on its tone; a quiet one, or one
/// with no tone, keeps its words secondary.
private final class StatusChip: NSView {
    enum Mark { case none, spinner, check, hand, dot, warning }
    private var label = NSAttributedString()
    private let mark: Mark
    private let tone: NSColor?
    private let tinted: Bool
    /// What it says; a running process's clock changes it each second.
    var text: String {
        didSet {
            guard text != oldValue else { return }
            setLabel()
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    init(_ text: String, mark: Mark = .none, tone: NSColor? = nil, quiet: Bool = false) {
        self.text = text
        self.mark = mark
        self.tone = tone
        tinted = tone != nil && !quiet
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setLabel()
    }
    required init?(coder: NSCoder) { nil }

    private func setLabel() {
        label = NSAttributedString(string: text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
                                                              .foregroundColor: tinted ? Theme.ink : Theme.secondaryInk])
        setAccessibilityLabel(text)
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(label.size().width) + 16 + (mark == .none ? 0 : 13), height: 18)
    }
    private var markRect: NSRect { NSRect(x: 7, y: bounds.midY - 4.5, width: 9, height: 9) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, mark == .spinner { Spinner.shared.add(self) { [weak self] in self?.markRect ?? .zero } }
        else { Spinner.shared.remove(self) }
    }

    override func draw(_ dirtyRect: NSRect) {
        (tone ?? Theme.ink).withAlphaComponent(tone == nil ? 0.07 : tinted ? 0.18 : 0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        let color = tone ?? Theme.secondaryInk
        switch mark {
        case .none: break
        case .spinner: Spinner.draw(in: markRect, color: color)
        case .dot:
            color.setFill()
            NSBezierPath(ovalIn: markRect.insetBy(dx: 1.5, dy: 1.5)).fill()
        case .check, .hand, .warning:
            let name = mark == .check ? "checkmark" : mark == .hand ? "hand.raised.fill" : "exclamationmark.triangle.fill"
            let image = Symbols.tinted(name, size: 8.5, weight: .bold, color: color)
            image.draw(in: NSRect(x: markRect.midX - image.size.width / 2, y: markRect.midY - image.size.height / 2,
                                  width: image.size.width, height: image.size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        label.draw(at: NSPoint(x: mark == .none ? 8 : 20, y: bounds.midY - label.size().height / 2))
    }
}

/// A thin bar for how full a context window is, amber from 80% and red from
/// 95%, with the counts beside it.
private final class Meter: NSView {
    private let fraction: CGFloat?
    private let accent: NSColor
    private let label: NSAttributedString

    init(used: Int, limit: Int?, accent: NSColor) {
        fraction = limit.flatMap { $0 > 0 ? min(1, max(0, CGFloat(used) / CGFloat($0))) : nil }
        self.accent = accent
        label = NSAttributedString(string: Self.tokens(used) + (limit.map { " / " + Self.tokens($0) } ?? " tokens"),
                                   attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), .foregroundColor: Theme.secondaryInk])
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        setAccessibilityLabel("Context " + Theme.grouped(used) + (limit.map { " of " + Theme.grouped($0) } ?? "") + " tokens")
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 14) }

    /// 172,900 as "172.9K", 950,000 as "950K", 1,000,000 as "1M".
    static func tokens(_ count: Int) -> String {
        func short(_ value: Double) -> String {
            let text = String(format: "%.1f", value)
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        }
        if count >= 999_950 { return short(Double(count) / 1_000_000) + "M" }
        if count >= 1_000 { return short(Double(count) / 1_000) + "K" }
        return String(count)
    }

    override func draw(_ dirtyRect: NSRect) {
        let width = ceil(label.size().width)
        label.draw(at: NSPoint(x: bounds.maxX - width, y: bounds.midY - label.size().height / 2))
        guard let fraction else { return }
        let track = NSRect(x: 0, y: bounds.midY - 1.5, width: max(0, bounds.width - width - 10), height: 3)
        Theme.secondaryInk.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
        (fraction >= 0.95 ? Theme.failure : fraction >= 0.8 ? Theme.contextWarn : accent).setFill()
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: max(3, track.width * fraction), height: 3),
                     xRadius: 1.5, yRadius: 1.5).fill()
    }
}

/// A label that wraps at `width`. NSTextField measures its height for that
/// width, so it is set from the column rather than left to the label.
private func wrapped(_ string: String, _ font: NSFont, _ color: NSColor, width: CGFloat, lines: Int = 0, selectable: Bool = false) -> NSTextField {
    let label = Make.label(string, font, color, lines: lines, selectable: selectable)
    label.preferredMaxLayoutWidth = width
    if lines > 0 { label.toolTip = string }
    return label
}

/// A card's top line: a mark, a name and whatever sits at the right.
private func headerRow(_ mark: NSImage?, _ name: String, font: NSFont = Theme.font(13, .semibold), color: NSColor = Theme.ink,
                       trailing: [NSView]) -> NSStackView {
    let title = Make.label(name, font, color)
    var views: [NSView] = []
    if let mark {
        let image = NSImageView(image: mark)
        image.setContentHuggingPriority(.required, for: .horizontal)
        views.append(image)
    }
    views.append(title)
    views.append(Make.spacer())
    return Make.stack(.horizontal, spacing: 6, views + trailing)
}

/// One Team member: who, on what model, how it stands, what it is for, what
/// it does next, and how full its context is.
final class MemberCard: CardView {
    private let control: (Bool) -> Void
    /// A Team task dropped on the card, once the pane says which it takes;
    /// until then the card is no drop target at all.
    private var dropState: TaskDropState?
    var drops: TaskDropState {
        if let dropState { return dropState }
        let made = TaskDropState(self)
        dropState = made
        return made
    }

    /// `control` starts (true) or stops this member; it is offered while the
    /// Team is on and this chat's controls reach the Mac.
    init(_ member: RemoteValue, brand: Presentation, width: CGFloat, canControl: Bool, needsInput: Bool, panel: Bool = false, control: @escaping (Bool) -> Void) {
        self.control = control
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let status = member["status"].text, stopping = member["memberStoppedByUser"].flag
        let pending = member["pendingChange"] != .null
        let chip: StatusChip
        if pending { chip = StatusChip(member["pendingChange"]["remove"].flag ? "Removing…" : "Applying…", mark: .spinner) } else {
            switch status {
            case "working": chip = stopping ? StatusChip("Stopping…", mark: .spinner) : StatusChip("Working", mark: .spinner, tone: brand.accent)
            case "done": chip = StatusChip("Done", mark: .check, tone: Theme.added, quiet: true)
            case "needs_input": chip = StatusChip("Needs input", mark: .hand, tone: Theme.contextWarn)
            case "limit_reached": chip = StatusChip("Limit reached", mark: .dot, tone: Theme.contextWarn)
            case "error": chip = StatusChip("Failed", mark: .warning, tone: Theme.failure)
            default: chip = StatusChip(status.isEmpty ? "Ready" : status.replacingOccurrences(of: "_", with: " ").capitalized)
            }
        }
        if status == "working", !pending, !stopping { rim = brand.accent.withAlphaComponent(0.55) }
        let inner = width - 24
        let column = Column(spacing: 3, insets: NSEdgeInsets(top: 10, left: 12, bottom: 11, right: 12))
        // Stop for a member at work; start another contribution for one that
        // has finished or halted, unless the Team waits on the user.
        var trailing: [NSView] = [chip]
        let name = member["name"].text
        if status == "working" {
            let stop = GlyphButton("stop.circle", size: 13, weight: .regular, side: 20, label: "Stop " + name, target: self, action: #selector(stopMember(_:)))
            stop.toolTip = "Stop this member’s current run"
            stop.isEnabled = canControl && !stopping
            trailing.append(stop)
        } else if ["done", "ready", "stopped", "interrupted", "error", "limit_reached"].contains(status) {
            let start = GlyphButton("play.circle", size: 13, weight: .regular, side: 20, label: "Start " + name, target: self, action: #selector(startMember(_:)))
            start.toolTip = "Start another contribution with the current Team context"
            start.isEnabled = canControl && !needsInput && !pending
            trailing.append(start)
        }
        column.add(headerRow(ProviderMark.image(brand, size: 14), name, trailing: trailing))
        let effort = member["effort"].text
        let model = [panel ? ChatPanelRank(member["rank"].text).title : "", member["label"].text.isEmpty ? brand.label : member["label"].text, effort.isEmpty ? "" : ChatSharedEffort.title(effort)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        column.add(Make.label(model, Theme.font(11), Theme.secondaryInk))
        if let change = member["pendingChange"]["label"].text.nilIfEmpty {
            column.add(Make.label("→ " + change, Theme.font(11), Theme.secondaryInk))
        }
        var gap = true
        func line(_ string: String, _ font: NSFont, _ color: NSColor, lines: Int) {
            let label = wrapped(string, font, color, width: inner, lines: lines, selectable: true)
            if gap, let last = column.arrangedSubviews.last { column.setCustomSpacing(8, after: last); gap = false }
            column.add(label)
        }
        if let responsibility = member["responsibility"].text.nilIfEmpty { line(responsibility, Theme.font(12), Theme.ink, lines: 3) }
        if status == "error", let failure = member["failureReason"].text.nilIfEmpty {
            line(failure, Theme.font(11.5), Theme.failure, lines: 2)
        } else if status != "done", let next = member["nextStep"].text.nilIfEmpty {
            line(next, Theme.font(11.5), Theme.secondaryInk, lines: 2)
        }
        if status != "done", let wait = member["waitReason"].text.nilIfEmpty { line(wait, Theme.font(11), Theme.secondaryInk, lines: 2) }
        if let used = member["usage"].optionalInt {
            if let last = column.arrangedSubviews.last { column.setCustomSpacing(9, after: last) }
            column.add(Meter(used: used, limit: member["context"].optionalInt, accent: brand.accent))
        }
        embed(column)
    }
    required init?(coder: NSCoder) { nil }

    @objc private func startMember(_ sender: Any?) { control(true) }
    @objc private func stopMember(_ sender: Any?) { control(false) }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dropState?.entered(sender) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dropState?.entered(sender) ?? [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropState?.exited() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { dropState?.perform(sender) ?? false }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        dropState?.drawRing(in: bounds, radius: radius)
    }
}

/// One to-do list: whose it is, how far along, and each item.
final class LaneCard: CardView {
    init(_ lane: TodoLists.Lane, name: String, brand: Presentation?, width: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        rim = nil
        let count = Make.label("\(lane.done)/\(lane.total)", NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), Theme.secondaryInk)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        count.setContentHuggingPriority(.required, for: .horizontal)
        let mark = brand.map { ProviderMark.image($0, size: 14) } ?? Symbols.tinted("person.2", size: 11, color: Theme.secondaryInk)
        let column = Column(spacing: 5, insets: NSEdgeInsets(top: 10, left: 12, bottom: 11, right: 12))
        column.add(headerRow(mark, name, font: Theme.font(12.5, .semibold), trailing: [count]))
        let bar = ProgressBar(fraction: lane.total > 0 ? CGFloat(lane.done) / CGFloat(lane.total) : 0, tone: brand?.accent ?? Theme.secondaryInk)
        column.add(bar)
        column.setCustomSpacing(9, after: bar)
        let text = NSMutableAttributedString()
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 4
        style.headIndent = 17
        style.tabStops = [NSTextTab(textAlignment: .left, location: 17, options: [:])]
        for (index, item) in lane.items.enumerated() {
            let done = item.status == .completed, doing = item.status == .inProgress
            if index > 0 { text.append(NSAttributedString(string: "\n")) }
            text.append(NSAttributedString(string: (done ? "✓" : doing ? "◐" : "○") + "\t",
                                           attributes: [.font: Theme.font(11.5), .foregroundColor: done ? Theme.added : doing ? Theme.ink : Theme.tertiaryInk]))
            var attributes: [NSAttributedString.Key: Any] = [.font: Theme.font(12, doing ? .medium : .regular),
                                                             .foregroundColor: done ? Theme.secondaryInk : Theme.ink]
            if done { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue; attributes[.strikethroughColor] = Theme.tertiaryInk }
            text.append(NSAttributedString(string: item.content, attributes: attributes))
            if !item.owner.isEmpty {
                text.append(NSAttributedString(string: "  " + item.owner, attributes: [.font: Theme.font(10.5), .foregroundColor: Theme.tertiaryInk]))
            }
        }
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        let items = NSTextField(labelWithAttributedString: text)
        items.isSelectable = true
        items.maximumNumberOfLines = 0
        items.lineBreakMode = .byWordWrapping
        items.preferredMaxLayoutWidth = width - 24
        items.translatesAutoresizingMaskIntoConstraints = false
        column.add(items)
        embed(column)
        setAccessibilityLabel("\(name), \(lane.done) of \(lane.total) done")
    }
    required init?(coder: NSCoder) { nil }
}

private final class ProgressBar: NSView {
    private let fraction: CGFloat
    private let tone: NSColor
    init(fraction: CGFloat, tone: NSColor) {
        self.fraction = min(1, max(0, fraction))
        self.tone = tone
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 3) }
    override func draw(_ dirtyRect: NSRect) {
        Theme.secondaryInk.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 1.5, yRadius: 1.5).fill()
        guard fraction > 0 else { return }
        tone.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: max(3, bounds.width * fraction), height: bounds.height), xRadius: 1.5, yRadius: 1.5).fill()
    }
}

/// One Blackboard post: who pinned it, its key and kind, what it says and
/// what it quotes.
private final class PostCard: CardView {
    private static let dates = ISO8601DateFormatter()

    init(_ post: RemoteValue, brand: Presentation?, width: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let inner = width - 22
        let category = post["category"].text
        let tint: NSColor
        switch category {
        case "decision": tint = Theme.approvalManual
        case "fact": tint = Theme.added
        case "risk": tint = Theme.contextWarn
        case "do-not-repeat": tint = Theme.failure
        default: tint = Theme.secondaryInk
        }
        let kind = Make.label(category == "do-not-repeat" ? "Do not repeat" : category.capitalized, Theme.font(10, .semibold), tint)
        kind.setContentCompressionResistancePriority(.required, for: .horizontal)
        kind.setContentHuggingPriority(.required, for: .horizontal)
        let key = Make.label(post["key"].text, Theme.mono(10.5), Theme.secondaryInk)
        key.lineBreakMode = .byTruncatingMiddle
        let mark = brand.map { ProviderMark.image($0, size: 11) } ?? Symbols.tinted("person.fill", size: 9, color: Theme.ink)
        let author = headerRow(mark, post["authorName"].text, font: Theme.font(11, .semibold), color: brand?.accent ?? Theme.ink, trailing: [kind])
        author.insertArrangedSubview(key, at: 2)
        author.setCustomSpacing(8, after: author.arrangedSubviews[1])
        let column = Column(spacing: 5, insets: NSEdgeInsets(top: 9, left: 11, bottom: 10, right: 11))
        column.add(author)
        column.add(wrapped(post["body"].text, Theme.font(12), Theme.ink, width: inner, selectable: true))
        let excerpt = post["quote"]["excerpt"].text
        if !excerpt.isEmpty {
            let source = [post["quote"]["author"].text, post["quote"]["kind"].text].filter { !$0.isEmpty }.joined(separator: " · ")
            let quote = QuoteView(source: source, excerpt: excerpt, width: inner)
            column.add(quote)
        }
        if let updated = Self.dates.date(from: post["updated"].text) {
            column.add(Make.label(Theme.relativeTime(updated.timeIntervalSince1970), Theme.font(10), Theme.tertiaryInk))
        }
        embed(column)
    }
    required init?(coder: NSCoder) { nil }
}

/// A quoted excerpt with a bar beside it.
private final class QuoteView: NSView {
    init(source: String, excerpt: String, width: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let column = Column(spacing: 2, insets: NSEdgeInsets(top: 1, left: 10, bottom: 1, right: 0))
        if !source.isEmpty { column.add(Make.label(source, Theme.font(10.5), Theme.secondaryInk)) }
        column.add(wrapped(excerpt, Theme.mono(10.5), Theme.secondaryInk, width: width - 10, lines: 3, selectable: true))
        embed(column)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        Theme.Pane.selection.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 2.5, height: bounds.height), xRadius: 1.25, yRadius: 1.25).fill()
    }
}

/// A background process: whose, how it stands and for how long, the command,
/// and when opened the end of what it printed.
private final class ProcessCard: CardView {
    var onToggle: (() -> Void)?
    private let process: RemoteValue
    private let chip: StatusChip
    /// A running process's chip carries a clock, which `tick` moves on.
    let isRunning: Bool

    init(_ process: RemoteValue, owner: String, brand: Presentation, open: Bool) {
        self.process = process
        let status = process["status"].text
        isRunning = status == "running"
        let code = process["code"].optionalInt ?? 0
        let elapsed = Self.elapsed(process, now: Date())
        func timed(_ label: String) -> String { elapsed.map { label + " · " + $0 } ?? label }
        // The Mac's words for each state; a negative exit code is the signal
        // that ended it outside Provider Hub.
        switch status {
        case "running": chip = StatusChip(timed("Running"), mark: .dot, tone: Theme.added, quiet: true)
        case "stopping": chip = StatusChip("Stopping…", mark: .spinner)
        case "stopped": chip = StatusChip(timed("Stopped"))
        case "exited" where code < 0: chip = StatusChip(timed("Failed (signal \(-code))"), mark: .warning, tone: Theme.failure)
        case "exited" where code != 0: chip = StatusChip(timed("Failed (exit \(code))"), mark: .warning, tone: Theme.failure)
        case "exited": chip = StatusChip(timed("Completed"))
        default: chip = StatusChip(status.isEmpty ? "Unknown" : status.capitalized)
        }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let command = process["command"].text
        let row = DisclosureRow(height: 44, label: "\(owner): \(command), \(status)", open: open) { rect in
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            NSAttributedString(string: command, attributes: [.font: Theme.mono(11.5), .foregroundColor: Theme.ink, .paragraphStyle: style])
                .draw(with: NSRect(x: rect.minX, y: rect.minY + 24, width: rect.width, height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        row.onToggle = { [weak self] in self?.onToggle?() }
        row.toolTip = command
        let header = PassThrough()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.embed(headerRow(ProviderMark.image(brand, size: 14), owner, font: Theme.font(12, .semibold), trailing: [chip]))
        let column = Column(spacing: 6, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 10))
        column.add(row)
        if open {
            if let pid = process["pid"].optionalInt, pid > 0 { column.add(Make.label("PID \(pid)", Theme.font(10.5), Theme.secondaryInk)) }
            if process["truncated"].flag { column.add(Make.label("Earlier output not shown.", Theme.font(10.5), Theme.secondaryInk)) }
            // As on the Mac: a well in the window's own colour, one step
            // inside the card, that opens on the latest output.
            let output = process["output"].text
            let well = CodeWell(limit: 220, font: Theme.mono(11), fill: Theme.Pane.card, rim: Theme.Pane.hairline, opensAtEnd: true)
            well.behind = .clear
            well.text = output.isEmpty ? (isRunning || status == "stopping" ? "(no output yet)" : "(no output)") : output
            if output.isEmpty { well.ink = Theme.secondaryInk }
            column.add(well)
        }
        embed(column)
        // The header sits on the row's first line, above it, so the whole
        // card opens and closes the output.
        addSubview(header)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -18),
            header.topAnchor.constraint(equalTo: row.topAnchor, constant: 2),
        ])
    }
    required init?(coder: NSCoder) { nil }

    func tick(_ now: Date) {
        guard isRunning, let elapsed = Self.elapsed(process, now: now) else { return }
        chip.text = "Running · " + elapsed
    }

    /// How long a process ran or has been running, counted as the Mac
    /// counts it. Nothing when the Mac sent no start time.
    private static func elapsed(_ process: RemoteValue, now: Date) -> String? {
        guard let started = process["started"].number, started > 0 else { return nil }
        let end = process["ended"].number ?? (["running", "stopping"].contains(process["status"].text) ? now.timeIntervalSince1970 : started)
        let seconds = Int(max(0, min(end - started, Double(Int.max / 2))))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \((seconds / 60) % 60)m"
    }
}

/// Shows its subviews and lets every click through to what is beneath.
private final class PassThrough: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Attachments

/// The Blackboard's files as tiles in rows, as many to a row as the pane's
/// width takes: the Mac's inspector tiles, which scroll there and wrap here.
final class AttachmentGrid: NSView {
    static let limit = 32
    private static let gap: CGFloat = 8, rowGap: CGFloat = 10, narrowest: CGFloat = 80
    private let width: CGFloat
    private var tiles: [AttachmentTile] = []

    init(width: CGFloat) {
        self.width = width
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.group)
        setAccessibilityLabel("Images and attachments")
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    func add(_ tile: AttachmentTile) {
        tiles.append(tile)
        addSubview(tile)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// As many tiles to a row as fit at the Mac's size or a little under,
    /// then widened to fill the row.
    private var perRow: Int { max(1, Int((width + Self.gap) / (Self.narrowest + Self.gap))) }
    private var tileWidth: CGFloat { min(AttachmentTile.widest, floor((width - CGFloat(perRow - 1) * Self.gap) / CGFloat(perRow))) }

    override var intrinsicContentSize: NSSize {
        let rows = (tiles.count + perRow - 1) / perRow
        return NSSize(width: NSView.noIntrinsicMetric,
                      height: rows == 0 ? 0 : CGFloat(rows) * AttachmentTile.height(for: tileWidth) + CGFloat(rows - 1) * Self.rowGap)
    }

    override func layout() {
        super.layout()
        let size = NSSize(width: tileWidth, height: AttachmentTile.height(for: tileWidth))
        for (index, tile) in tiles.enumerated() {
            let column = index % perRow, row = index / perRow
            tile.frame = NSRect(x: CGFloat(column) * (size.width + Self.gap), y: CGFloat(row) * (size.height + Self.rowGap),
                                width: size.width, height: size.height)
        }
    }
}

/// One Blackboard file: its picture (or a glyph for its kind), its name, and
/// who added it with its size. A click opens it.
final class AttachmentTile: NSView {
    /// The Mac's inspector tile is 92 by 54; a tile here keeps that shape.
    static let widest: CGFloat = 140
    static func previewHeight(for width: CGFloat) -> CGFloat { (width * 54 / 92).rounded() }
    static func height(for width: CGFloat) -> CGFloat { previewHeight(for: width) + 34 }
    private var preview: NSRect { NSRect(x: 0, y: 0, width: bounds.width, height: Self.previewHeight(for: bounds.width)) }
    var onOpen: (() -> Void)?
    var image: NSImage? { didSet { needsDisplay = true; spin() } }
    /// The Mac had no thumbnail: the glyph stays.
    var failed = false { didSet { needsDisplay = true; spin() } }
    private var spinnerRect: NSRect { NSRect(x: preview.maxX - 16, y: preview.maxY - 16, width: 10, height: 10) }
    /// An image still on its way from the Mac turns a small spinner.
    private var loading: Bool { file["kind"].text == "image" && file["url"].text.isEmpty && image == nil && !failed }
    private func spin() {
        if window != nil, loading { Spinner.shared.add(self) { [weak self] in self?.spinnerRect ?? .zero } } else { Spinner.shared.remove(self) }
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); spin() }
    private let file: RemoteValue
    private let name: NSTextField
    private let detail: NSTextField

    init(_ file: RemoteValue) {
        self.file = file
        let title = file["name"].text.isEmpty ? (URL(string: file["url"].text)?.host ?? "Link") : file["name"].text
        name = Make.label(title, Theme.font(10.5), Theme.ink)
        name.lineBreakMode = .byTruncatingMiddle
        var parts: [String] = []
        if !file["authorName"].text.isEmpty, file["authorName"].text != "You" { parts.append(file["authorName"].text) }
        if file["kind"].text == "url" { parts.append(URL(string: file["url"].text)?.host ?? "Link") }
        else {
            parts.append(Theme.bytes(file["size"].int))
            if file["source"].text == "message" { parts.append("message") }
        }
        detail = Make.label(parts.joined(separator: " · "), Theme.font(9.5), Theme.secondaryInk)
        detail.lineBreakMode = .byTruncatingTail
        super.init(frame: .zero)
        for label in [name, detail] {
            label.translatesAutoresizingMaskIntoConstraints = true
            addSubview(label)
        }
        toolTip = file["url"].text.isEmpty ? title : file["url"].text
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Blackboard \(file["kind"].text): \(title)")
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        name.frame = NSRect(x: 0, y: preview.maxY + 3, width: bounds.width, height: 14)
        detail.frame = NSRect(x: 0, y: preview.maxY + 18, width: bounds.width, height: 13)
    }

    private var glyph: String {
        switch file["kind"].text {
        case "url": return "link"
        case "video": return "film"
        case "audio": return "waveform"
        case "image": return "photo"
        case "pdf": return "doc.richtext"
        default: return "doc"
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let frame = preview
        let path = NSBezierPath(roundedRect: frame.insetBy(dx: 0.25, dy: 0.25), xRadius: Theme.Radius.row, yRadius: Theme.Radius.row)
        Theme.Pane.card.setFill()
        path.fill()
        if let image {
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            // Fill the tile, cropping the longer side, as the Mac's aspect-fill does.
            let scale = max(frame.width / image.size.width, frame.height / image.size.height)
            let drawn = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: NSRect(x: frame.midX - drawn.width / 2, y: frame.midY - drawn.height / 2, width: drawn.width, height: drawn.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            NSGraphicsContext.restoreGraphicsState()
        } else {
            let mark = Symbols.tinted(glyph, size: 16, color: Theme.secondaryInk)
            mark.draw(in: NSRect(x: frame.midX - mark.size.width / 2, y: frame.midY - mark.size.height / 2,
                                 width: mark.size.width, height: mark.size.height),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            if loading { Spinner.draw(in: spinnerRect, color: Theme.tertiaryInk) }
        }
        Theme.Pane.rim.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }

    override func resetCursorRects() { addCursorRect(preview, cursor: .pointingHand) }
    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) { onOpen?() }
    }
    override func accessibilityPerformPress() -> Bool { onOpen?(); return true }
}
