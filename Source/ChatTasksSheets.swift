import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The Tasks part's two sheets: a task, new or being edited, and a new Team.
// Both sit over the board on the composer's lifted surface. A Team's roster
// is chosen in the composer's own roster picker (ChatSharedRosterPicker);
// only its name, its folders and its approval mode are asked for here.

private typealias Semantic = HubTheme.Semantic

/// A task: its title, the longer description, screenshots and references,
/// and where it goes: the Inbox, or a Team and, when the user wants to
/// choose for them, one of its members.
struct ChatTaskEditor: View {
    @State private var task: ChatTaskItem
    var isNew: Bool
    var teams: [ChatTasksTeam]
    var routes: [ChatRoute]
    /// The project the task is in, for the footer.
    var place: String?
    /// A task already given to a Team stays with it: only its words, its
    /// references and its member change here.
    var teamLocked: Bool
    /// The Host has the Save and has not answered; its refusal, if it refused.
    var pending: Bool
    var notice: String
    var cancel: () -> Void
    var save: (ChatTaskItem) -> Void
    var delete: (() -> Void)?
    /// A link being typed after "Add › Link…".
    @State private var linkText: String?
    @State private var dropping = false
    @State private var localNotice = ""

    init(task: ChatTaskItem, isNew: Bool, teams: [ChatTasksTeam], routes: [ChatRoute], place: String? = nil, teamLocked: Bool = false,
         pending: Bool = false, notice: String = "", cancel: @escaping () -> Void, save: @escaping (ChatTaskItem) -> Void,
         delete: (() -> Void)? = nil) {
        _task = State(initialValue: task)
        self.isNew = isNew; self.teams = teams; self.routes = routes; self.place = place; self.teamLocked = teamLocked
        self.pending = pending; self.notice = notice; self.cancel = cancel; self.save = save; self.delete = delete
    }

    private var target: ChatTasksTeam? { task.team.flatMap { id in teams.first { $0.id == id } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            writing
            rule
            references
            rule
            destination
            rule
            footer
        }
        .frame(width: 600)
        .chatTasksSheet()
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: HubTheme.Radius.panel, style: .continuous)
                    .strokeBorder(Semantic.ink.opacity(0.5), lineWidth: 1.5).allowsHitTesting(false)
            }
        }
        // Screenshots and files dropped anywhere on the sheet, or a link.
        .onDrop(of: [.fileURL, .url, .image], isTargeted: $dropping) { providers in receive(providers) }
        .onPasteCommand(of: [.fileURL, .url, .png, .tiff, .plainText]) { _ in paste() }
    }

    // MARK: References in

    private func add(_ references: [ChatTaskReference]) {
        let known = Set(task.references.map(\.location))
        task.references += references.filter { !known.contains($0.location) }
        localNotice = ""
    }

    private func chooseFiles() {
        let picker = NSOpenPanel(); picker.canChooseFiles = true; picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true; picker.prompt = "Add"
        picker.message = "Screenshots and files go to the Team with the task: up to 8, 8 MB each."
        if picker.runModal() == .OK { add(ChatTasksModel.references(files: picker.urls)) }
    }

    /// Files, a screenshot or a link from the clipboard.
    private func paste() {
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            add(ChatTasksModel.references(files: urls))
        } else if let image = NSImage(pasteboard: board), let reference = ChatTasksModel.reference(image: image) {
            add([reference])
        } else if let text = board.string(forType: .string), let reference = ChatTasksModel.reference(link: text) {
            add([reference])
        } else {
            localNotice = "The clipboard has no screenshot, file or link."
        }
    }

    private func receive(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in add(ChatTasksModel.references(files: [url])) }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                handled = true
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in if let reference = ChatTasksModel.reference(link: url.absoluteString) { add([reference]) } }
                }
            } else if provider.canLoadObject(ofClass: NSImage.self) {
                handled = true
                _ = provider.loadObject(ofClass: NSImage.self) { image, _ in
                    guard let image = image as? NSImage else { return }
                    Task { @MainActor in if let reference = ChatTasksModel.reference(image: image) { add([reference]) } }
                }
            }
        }
        return handled
    }

    private func addLink() {
        guard let text = linkText else { return }
        if let reference = ChatTasksModel.reference(link: text) {
            add([reference]); linkText = nil
        } else {
            localNotice = "Links must start with http:// or https://."
        }
    }

    private var rule: some View { Rectangle().fill(Semantic.hairline).frame(height: 1) }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
    }

    /// The writing surface: the title in the composer's weight, the
    /// description under it, nothing boxed.
    private var writing: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading(isNew ? "New task" : "Edit task")
            TextField("What needs doing?", text: $task.title, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 16, weight: .semibold)).foregroundStyle(Semantic.ink)
                .lineLimit(1...3).accessibilityLabel("Title")
            TextField("What you expect, how to check it, and anything the Team should know.", text: $task.detail, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 12.5)).foregroundStyle(Semantic.ink)
                .lineSpacing(3).lineLimit(4...12).accessibilityLabel("Description")
        }
        .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 14)
    }

    /// Screenshots as thumbnails, files and links as the composer's chips.
    /// They go to the Team with the task, as a message's attachments do.
    private var references: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                heading("Screenshots and references")
                Spacer()
                Menu {
                    Button("Screenshots or Files…", action: chooseFiles)
                    Button("Paste", action: paste)
                    Button("Link…") { linkText = "" }
                } label: { Label("Add", systemImage: "plus") }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                    .help("Add screenshots, files or a link").accessibilityLabel("Add screenshots, files or a link")
            }
            if let linkText {
                HStack(spacing: 8) {
                    Image(systemName: "link").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                    TextField("https://…", text: Binding(get: { linkText }, set: { self.linkText = $0 }))
                        .textFieldStyle(.plain).font(.system(size: 12)).onSubmit(addLink).accessibilityLabel("Link")
                    Button("Add", action: addLink).buttonStyle(ChatButtonStyle())
                    Button { self.linkText = nil } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }
                        .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk).accessibilityLabel("Cancel the link")
                }
            }
            if task.references.isEmpty {
                Text("Drop screenshots or files here, or paste a link.").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
            } else {
                ChatTasksFlow(spacing: 10) {
                    ForEach(task.references) { reference in
                        tile(reference)
                            .contextMenu { Button("Remove") { task.references.removeAll { $0.id == reference.id } } }
                            .accessibilityAction(named: Text("Remove")) { task.references.removeAll { $0.id == reference.id } }
                    }
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    @ViewBuilder private func tile(_ reference: ChatTaskReference) -> some View {
        let shape = RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
        switch reference.kind {
        case .image:
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if let image = NSImage(contentsOfFile: reference.location) {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Semantic.raisedSurface
                    }
                }
                .frame(width: 96, height: 64).clipShape(shape)
                .overlay(shape.strokeBorder(Semantic.cardRim, lineWidth: 0.5))
                Text(reference.name).font(.system(size: 10)).foregroundStyle(Semantic.secondaryInk)
                    .lineLimit(1).truncationMode(.middle).frame(width: 96, alignment: .leading)
            }
            .help(reference.name).accessibilityElement(children: .ignore).accessibilityLabel("Screenshot: " + reference.name)
        case .file, .link:
            HStack(spacing: 7) {
                Image(systemName: reference.kind == .link ? "link" : ChatAttachmentStrip.glyph(for: reference.name))
                    .font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
                VStack(alignment: .leading, spacing: 1) {
                    Text(reference.name).font(.system(size: 11, weight: .medium)).foregroundStyle(Semantic.ink)
                        .lineLimit(1).truncationMode(.middle)
                    Text(reference.kind == .link ? (URL(string: reference.location)?.host ?? "Link") : "File")
                        .font(.system(size: 10)).foregroundStyle(Semantic.secondaryInk)
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 5).frame(maxWidth: 220, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.row)
            .help(reference.location)
            .accessibilityElement(children: .ignore).accessibilityLabel((reference.kind == .link ? "Link: " : "File: ") + reference.name)
        }
    }

    /// Where the task goes. A Team chip carries the marks the composer's
    /// roster chip shows; a member is chosen only when the user wants to.
    private var destination: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                heading("Give to").frame(width: 58, alignment: .leading).padding(.top, 8)
                ChatTasksFlow(spacing: 6) {
                    if !teamLocked {
                        chip(selected: task.team == nil, accent: nil, label: "To do") { task.team = nil; task.owner = "" } face: {
                            Image(systemName: "tray").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                            Text("To do")
                        }
                    }
                    ForEach(suggested) { team in
                        chip(selected: task.team == team.id, accent: routes.first { $0.id == team.seats.first?.choice }?.accent,
                             label: team.name) { task.team = team.id; task.owner = "" } face: {
                            ChatTasksStack(team: team, routes: routes, size: 16)
                            Text(team.name)
                        }
                    }
                    if !others.isEmpty, !teamLocked { otherTeams }
                }
            }
            if let target {
                HStack(spacing: 12) {
                    heading("Member").frame(width: 58, alignment: .leading)
                    memberMenu(target)
                    Text(task.owner.isEmpty ? "The first member free takes it." : "Only this member works on it.")
                        .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    /// The Teams that work in the task's folder, or the three most recently
    /// active when it names none; the chosen Team always shows.
    private var suggested: [ChatTasksTeam] {
        if teamLocked { return target.map { [$0] } ?? [] }
        let matching = task.workspace.map { folder in teams.filter { $0.workspaces.contains(folder) } } ?? []
        let base = matching.isEmpty ? Array(teams.sorted { $0.updated > $1.updated }.prefix(3)) : matching
        guard let target, !base.contains(where: { $0.id == target.id }) else { return base }
        return base + [target]
    }

    private var others: [ChatTasksTeam] { teams.filter { team in !suggested.contains { $0.id == team.id } } }

    /// Every other Team, one click further away.
    private var otherTeams: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return Menu {
            ForEach(others) { team in Button(team.name) { task.team = team.id; task.owner = "" } }
        } label: {
            HStack(spacing: 5) {
                Text("Other Team")
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold))
            }
            .font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
            .padding(.horizontal, 9).frame(height: 30)
            .overlay(shape.strokeBorder(Color.secondary.opacity(0.22), lineWidth: 0.5))
            .contentShape(shape)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Another Team")
    }

    /// The roster picker's seat chip: washed in the accent when chosen.
    private func chip<Face: View>(selected: Bool, accent: Color?, label: String, action: @escaping () -> Void,
                                  @ViewBuilder face: () -> Face) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 6) { face() }
                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Semantic.ink : Semantic.secondaryInk).lineLimit(1)
                .padding(.horizontal, 9).frame(height: 30)
                .background(shape.fill(selected ? (accent ?? Semantic.secondaryInk).opacity(0.16) : .clear))
                .overlay(shape.strokeBorder(Color.secondary.opacity(selected ? 0 : 0.22), lineWidth: 0.5))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func memberMenu(_ team: ChatTasksTeam) -> some View {
        let seat = team.seats.first { $0.id == task.owner }
        return Menu {
            Button("Unassigned") { task.owner = "" }
            Divider()
            ForEach(team.seats) { member in Button(member.name) { task.owner = member.id } }
        } label: {
            HStack(spacing: 5) {
                if let seat { ChatProviderIcon(presentation: routes.first { $0.id == seat.choice }?.presentation, size: 13) }
                Text(seat?.name ?? "Unassigned").font(.system(size: 12)).foregroundStyle(Semantic.ink)
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
            }
            .padding(.horizontal, 7).frame(height: 26).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().modifier(ChatHoverFill())
        .accessibilityLabel("Member: " + (seat?.name ?? "Unassigned"))
    }

    private var footer: some View {
        let refusal = localNotice.isEmpty ? notice : localNotice
        return HStack(spacing: 8) {
            if let delete {
                Button("Delete", action: delete).buttonStyle(.plain).font(.system(size: 11.5))
                    .foregroundStyle(Semantic.approvalYolo).disabled(pending)
                    .help(task.team == nil ? "Delete this task and its files" : "Delete this task before the Team is sent it")
            }
            if !refusal.isEmpty {
                Text(refusal).font(.system(size: 10.5)).foregroundStyle(Semantic.accentOnSurface)
                    .lineLimit(2).textSelection(.enabled).help(refusal)
            } else if let target {
                Text("In " + target.workspaces.map(ChatTasksTeam.folderName).joined(separator: ", ")
                     + " · " + ChatTasksApprovalLabel.title(target.approvalMode))
                    .font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.tail)
            } else if let folder = task.workspace {
                Text("In " + (place ?? ChatTasksTeam.folderName(folder))).font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
                    .lineLimit(1).truncationMode(.tail).help(folder)
            }
            Spacer(minLength: 8)
            if pending { ChatSharedSpinner(accent: Semantic.secondaryInk, size: 10) }
            Button("Cancel", action: cancel).buttonStyle(ChatButtonStyle()).keyboardShortcut(.cancelAction)
            Button(saveTitle) { localNotice = ""; save(task) }
                .buttonStyle(ChatButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                .disabled(pending || task.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    /// A new task is added or sent; an edit is saved, and an Inbox task
    /// given a Team is sent to it.
    private var saveTitle: String {
        if isNew { return target == nil ? "Add Task" : "Send to Team" }
        return target != nil && !teamLocked ? "Send to Team" : "Save"
    }
}

/// A new Team: its name, the folders it works in and how much it may do
/// unasked, beside its roster in the composer's own picker, whose button
/// makes the Team. A narrow window stacks the two.
struct ChatTasksNewTeam: View {
    var routes: [ChatRoute]
    var roster: ChatRosterState
    /// team_create is on its way; `notice` is the Host's refusal, shown in
    /// the picker's footer as a Team edit's is in Code.
    var pending: Bool
    var notice: String
    /// Primary folders of the Teams already on the board.
    var boardFolders: [String]
    var refresh: () -> Void
    var cancel: () -> Void
    var create: (_ name: String, _ folders: [String], _ approval: String, _ seats: [ChatRosterSeat], _ run: ChatRosterRun) -> Void
    /// A refusal found before sending, shown where the Host's would be.
    var problem: (String) -> Void
    var worktreeTask: ChatTaskItem?
    var launch: (String, String, String, [ChatRosterSeat], ChatRosterRun) -> Void
    @State private var name: String
    @State private var folders: [String]
    @State private var approval: String
    @State private var baseBranch = ""
    /// A YOLO Team waiting for its folders' one-time confirmation.
    @State private var confirming: (seats: [ChatRosterSeat], run: ChatRosterRun)?

    init(draft: ChatTasksTeamDraft, routes: [ChatRoute], roster: ChatRosterState, pending: Bool = false, notice: String = "",
         boardFolders: [String] = [], refresh: @escaping () -> Void = {}, cancel: @escaping () -> Void,
         create: @escaping (String, [String], String, [ChatRosterSeat], ChatRosterRun) -> Void = { _, _, _, _, _ in },
         problem: @escaping (String) -> Void = { _ in }, worktreeTask: ChatTaskItem? = nil,
         launch: @escaping (String, String, String, [ChatRosterSeat], ChatRosterRun) -> Void = { _, _, _, _, _ in }) {
        self.routes = routes; self.roster = roster; self.pending = pending; self.notice = notice
        self.boardFolders = boardFolders; self.refresh = refresh; self.cancel = cancel; self.create = create; self.problem = problem
        self.worktreeTask = worktreeTask; self.launch = launch
        _name = State(initialValue: draft.name); _folders = State(initialValue: draft.folders)
        _approval = State(initialValue: draft.approval)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 0) {
                details(stacked: false).frame(width: 300)
                Rectangle().fill(Semantic.hairline).frame(width: 1)
                picker.frame(width: 416)
            }
            .frame(height: 596)
            VStack(spacing: 0) {
                details(stacked: true)
                Rectangle().fill(Semantic.hairline).frame(height: 1)
                picker.frame(height: 450)
            }
            .frame(width: 480)
        }
        .chatTasksSheet()
        .confirmationDialog("Run tools without approval prompts?", isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } }
        ), titleVisibility: .visible) {
            Button("Use YOLO") {
                if let confirming {
                    if worktreeTask == nil {
                        for folder in folders { ChatYoloAcknowledgement.record(folder) }
                    }
                    submit(confirming.seats, confirming.run)
                }
                confirming = nil
            }
            Button("Cancel", role: .cancel) { confirming = nil }
        } message: {
            if worktreeTask != nil {
                Text("YOLO edits files and runs commands in the new worktree without asking first.")
            } else {
                Text("YOLO edits files and runs commands in " + unacknowledged.map(ChatTasksTeam.folderName).joined(separator: ", ")
                     + " without asking first. This is asked once per folder.")
            }
        }
    }

    private var rule: some View { Rectangle().fill(Semantic.hairline).frame(height: 1) }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
    }

    /// The composer's own roster picker, as a board Team (one seat is still a
    /// Team), whose one button makes the Team.
    private var picker: some View {
        ChatSharedRosterPicker(choices: routes, roster: roster, pending: pending, notice: notice, critical: Semantic.contextCritical,
                               commitTitle: worktreeTask == nil ? "Create Team" : "Run in New Worktree",
                               refresh: refresh, commit: commit) { row, connection, size in
            row.pickerMark(connection: connection, size: size)
        }
    }

    /// Folders YOLO has not been confirmed for yet.
    private var unacknowledged: [String] { folders.filter { !ChatYoloAcknowledgement.contains($0) } }

    private func commit(_ commit: ChatRosterCommit) {
        let seats: [ChatRosterSeat], run: ChatRosterRun
        switch commit {
        case let .team(_, chosen, chosenRun): seats = chosen; run = chosenRun
        case let .model(choice, effort, speed):
            seats = [ChatRosterSeat(name: routes.first { $0.id == choice }?.label ?? "Member 1", choice: choice, effort: effort, speed: speed)]
            run = roster.run
        }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if worktreeTask == nil, clean.isEmpty || clean.count > 120 {
            problem("Name the Team (at most 120 characters)."); return
        }
        guard !folders.isEmpty else {
            problem(worktreeTask == nil ? "Choose a folder for the Team to work in." : "Choose a Git repository."); return
        }
        if approval == "yolo", worktreeTask != nil || !unacknowledged.isEmpty { confirming = (seats, run); return }
        submit(seats, run)
    }

    private func submit(_ seats: [ChatRosterSeat], _ run: ChatRosterRun) {
        if worktreeTask != nil, let workspace = folders.first {
            launch(workspace, baseBranch.trimmingCharacters(in: .whitespacesAndNewlines), approval, seats, run)
        } else {
            create(name.trimmingCharacters(in: .whitespacesAndNewlines), folders, approval, seats, run)
        }
    }

    private func chooseFolders() {
        let picker = NSOpenPanel(); picker.canChooseDirectories = true; picker.canChooseFiles = false
        picker.allowsMultipleSelection = worktreeTask == nil
        picker.prompt = worktreeTask == nil ? "Add" : "Choose"
        picker.message = worktreeTask != nil ? "Choose a Git repository." :
            (folders.isEmpty ? "The Team's tools start in the first folder." : "More folders this Team can read and patch.")
        guard picker.runModal() == .OK else { return }
        if worktreeTask != nil {
            folders = picker.urls.map(\.path)
        } else {
            for url in picker.urls where !folders.contains(url.path) && folders.count < 8 { folders.append(url.path) }
        }
    }

    /// Stacked over the picker, the details keep to two short rows of
    /// folders and the switch, with Cancel at the top.
    private func details(stacked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    heading(worktreeTask == nil ? "New Team" : "New Worktree")
                    Spacer()
                    if stacked { Button("Cancel", action: cancel).buttonStyle(ChatButtonStyle()).keyboardShortcut(.cancelAction) }
                }
                if let worktreeTask {
                    Text(worktreeTask.title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Semantic.ink).lineLimit(2)
                } else {
                    TextField("Team name", text: $name).textFieldStyle(.plain)
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(Semantic.ink).accessibilityLabel("Team name")
                    if !stacked {
                        Text("The Team works in a Code thread of this name.").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
                    }
                }
            }
            .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 14)
            rule
            VStack(alignment: .leading, spacing: 6) {
                if worktreeTask != nil {
                    heading("Repository")
                    if let folder = folders.first {
                        Text((folder as NSString).abbreviatingWithTildeInPath).font(.system(size: 12))
                            .foregroundStyle(Semantic.ink).lineLimit(1).truncationMode(.middle).help(folder)
                    }
                    Button(folders.isEmpty ? "Choose Repository…" : "Change Repository…", action: chooseFolders)
                        .buttonStyle(ChatButtonStyle()).disabled(pending)
                    heading("Local base branch").padding(.top, 5)
                    TextField("Current HEAD", text: $baseBranch).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Local base branch").disabled(pending)
                } else {
                    heading("Workspaces")
                    teamFolders(stacked: stacked)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            rule
            VStack(alignment: .leading, spacing: 8) {
                heading("Approval")
                ChatTasksApprovalSwitch(mode: $approval).disabled(pending)
                Text(Self.explanation(approval)).font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            if !stacked {
                Spacer(minLength: 0)
                HStack {
                    Spacer()
                    Button("Cancel", action: cancel).buttonStyle(ChatButtonStyle()).keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
            }
        }
    }

    @ViewBuilder private func teamFolders(stacked: Bool) -> some View {
        if stacked {
            ChatTasksFlow(spacing: 6) {
                ForEach(Array(folders.enumerated()), id: \.offset) { index, folder in
                    ChatTasksFolderChip(path: folder, primary: index == 0).contextMenu { folderMenu(folder, primary: index == 0) }
                }
                addFolder
            }
        } else {
            ForEach(Array(folders.enumerated()), id: \.offset) { index, folder in folderRow(folder, primary: index == 0) }
            addFolder.padding(.top, 2)
        }
        Text("Tools start in the first folder and can read and patch the others.")
            .font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).fixedSize(horizontal: false, vertical: true)
        if let first = folders.first, boardFolders.contains(first) {
            Text("A Team on the board already works in \(ChatTasksTeam.folderName(first)). Their edits and commands take turns in one working tree.")
                .font(.system(size: 10.5)).foregroundStyle(Semantic.contextWarn).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func folderMenu(_ folder: String, primary: Bool) -> some View {
        if !primary {
            Button("Make Primary") { folders.removeAll { $0 == folder }; folders.insert(folder, at: 0) }
        }
        Button("Remove") { folders.removeAll { $0 == folder } }
    }

    private var addFolder: some View {
        Button(action: chooseFolders) {
            Label("Add folder…", systemImage: "plus").font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk)
                .padding(.horizontal, 6).frame(height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill()).help("Add a folder this Team works in")
    }

    private func folderRow(_ folder: String, primary: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "folder").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(ChatTasksTeam.folderName(folder)).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Semantic.ink)
                Text((folder as NSString).abbreviatingWithTildeInPath).font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            if primary {
                Text("Primary").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
            } else {
                Button { folders.removeAll { $0 == folder } } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk)
                .help("Remove this folder").accessibilityLabel("Remove " + ChatTasksTeam.folderName(folder))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.raisedSurface))
        .contextMenu { folderMenu(folder, primary: primary) }
    }

    static func explanation(_ mode: String) -> String {
        switch mode {
        case "yolo": return "Edits files and runs commands in every folder above without asking. Asked once per folder."
        case "accept_edits": return "Patches in the first folder's repository go ahead; commands and the other folders ask first."
        default: return "Asks before every edit and command. Answer on the board or in Code."
        }
    }
}

/// Manual, Accept Edits or YOLO as the window's own switch, each mode's
/// colour on its dot.
struct ChatTasksApprovalSwitch: View {
    @Binding var mode: String

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ChatTasksApprovalLabel.modes, id: \.0) { item in segment(item.0, item.1) }
        }
        .padding(3).frame(height: 30)
        .background(Capsule().fill(Semantic.raisedSurface))
        .overlay(Capsule().strokeBorder(Semantic.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain).accessibilityLabel("Approval mode")
    }

    private func segment(_ id: String, _ title: String) -> some View {
        let on = mode == id
        return Button { mode = id } label: {
            HStack(spacing: 5) {
                Circle().fill(ChatApprovalAccent.color(id)).frame(width: 6, height: 6)
                Text(title).font(.system(size: 11, weight: on ? .semibold : .medium))
                    .foregroundStyle(on ? Semantic.ink : Semantic.secondaryInk)
            }
            .lineLimit(1).fixedSize()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if on { Capsule().fill(Semantic.selection).overlay(Capsule().strokeBorder(Semantic.composerRim, lineWidth: 1)) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityLabel(title).accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Chips that wrap onto further lines, left to right.
struct ChatTasksFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width + 0.5 { x = 0; y += row + spacing; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        // The rows are laid out again in placeSubviews against the width
        // this returns, so it keeps the proposal's width where there is one:
        // a row that just fit must still fit when placed.
        return CGSize(width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? widest, height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX + 0.5 { x = bounds.minX; y += row + spacing; row = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}

extension View {
    /// A sheet over the board: the composer's opaque lifted surface inside
    /// its rim, with a deeper shadow than the composer's because it floats
    /// over the whole part.
    func chatTasksSheet() -> some View {
        let shape = RoundedRectangle(cornerRadius: HubTheme.Radius.panel, style: .continuous)
        return clipShape(shape)
            .background(shape.fill(Semantic.composerFill).shadow(color: .black.opacity(0.28), radius: 30, y: 12))
            .overlay(shape.strokeBorder(Semantic.composerRim, lineWidth: 1))
    }
}
