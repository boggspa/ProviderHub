import SwiftUI
#if os(iOS)
import PhotosUI
import UIKit
#endif

// The Tasks board's sheets: a new task, an Inbox task, a new Team and the
// archive. Every one sends a RemoteTasksCommand and shows the Mac's refusal
// text in place.

/// Where a task goes: the Inbox (no Team), or a Team and one of its members.
struct CompanionGiveToFields: View {
    var board: RemoteTasksBoard?
    @Binding var team: String
    @Binding var owner: String
    var inboxTitle = "Inbox"
    var body: some View {
        Picker("Team", selection: $team) {
            Text(inboxTitle).tag("")
            ForEach(board?.teams ?? []) { item in Text(item.title.isEmpty ? "Team" : item.title).tag(item.chat) }
        }
        .onChange(of: team) { _, _ in owner = "" }
        if let chosen = board?.team(team) {
            Picker("Member", selection: $owner) {
                Text("Anyone on the Team").tag("")
                ForEach(chosen.members) { seat in Text(seat.name).tag(seat.id) }
            }
        }
    }
}

/// A new task: title, description, photos from the camera or the library,
/// links, the folder it is about, and where it goes.
struct CompanionNewTaskSheet: View {
    @ObservedObject var model: CompanionModel
    /// Give it straight to this Team (a Team's page sets it).
    var team: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var detail = ""
    @State private var workspace = ""
    @State private var files: [RemoteDraftAttachment] = []
    @State private var links: [RemoteTaskLink] = []
    @State private var linkURL = ""
    @State private var linkName = ""
    @State private var giveTeam = ""
    @State private var giveOwner = ""
    @State private var sending = false
    @State private var notice = ""
    #if os(iOS)
    @State private var photos: [PhotosPickerItem] = []
    @State private var showingPhotos = false
    @State private var showingCamera = false
    #endif

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                    TextField("Description", text: $detail, axis: .vertical).lineLimit(3...10)
                }
                Section("Photos and files") {
                    ForEach(files) { file in
                        HStack {
                            Image(systemName: "photo")
                            Text(file.name).lineLimit(1)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: Int64(file.data.count), countStyle: .file)).font(.caption).foregroundStyle(CompanionTheme.secondary)
                            Button { files.removeAll { $0.id == file.id } } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel("Remove \(file.name)")
                        }
                    }
                    #if os(iOS)
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { showingCamera = true } label: { Label("Take photo", systemImage: "camera") }.disabled(files.count >= 8)
                    }
                    Button { showingPhotos = true } label: { Label("Photo library", systemImage: "photo.on.rectangle") }.disabled(files.count >= 8)
                    #endif
                }
                Section("Links") {
                    ForEach(links, id: \.self) { link in
                        HStack {
                            Image(systemName: "link")
                            Text(link.name ?? link.url).lineLimit(1)
                            Spacer()
                            Button { links.removeAll { $0 == link } } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel("Remove link")
                        }
                    }
                    if links.count < 8 {
                        TextField("https://", text: $linkURL).autocorrectionDisabled()
                        #if os(iOS)
                            .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never)
                        #endif
                        TextField("Name (optional)", text: $linkName)
                        Button("Add link") {
                            let url = linkURL.trimmingCharacters(in: .whitespaces)
                            guard url.lowercased().hasPrefix("http://") || url.lowercased().hasPrefix("https://") else {
                                notice = "Links must start with http:// or https://."; return
                            }
                            links.append(RemoteTaskLink(url: url, name: linkName.trimmingCharacters(in: .whitespaces)))
                            linkURL = ""; linkName = ""; notice = ""
                        }.disabled(linkURL.isEmpty)
                    }
                }
                Section("Folder") {
                    Picker("Folder", selection: $workspace) {
                        Text("None").tag("")
                        ForEach(model.taskFolders) { folder in Text(folder.name).tag(folder.path) }
                    }
                }
                Section("Give to") {
                    CompanionGiveToFields(board: model.store.tasksBoard, team: $giveTeam, owner: $giveOwner, inboxTitle: "Keep in the Inbox")
                }
                if !notice.isEmpty { Text(notice).foregroundStyle(CompanionTheme.yolo).textSelection(.enabled) }
            }
            .navigationTitle("New task").companionInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(sending) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(sending ? "Creating…" : "Create") { create() }
                        .disabled(sending || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.tasksAvailable)
                }
            }
        }
        .task { if let team, giveTeam.isEmpty { giveTeam = team } }
        #if os(iOS)
        .photosPicker(isPresented: $showingPhotos, selection: $photos, maxSelectionCount: 8, matching: .images)
        .onChange(of: photos) { _, selected in
            Task { @MainActor in
                for item in selected {
                    guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else {
                        notice = "This photo could not be read."; continue
                    }
                    add(image)
                }
                photos = []
            }
        }
        .fullScreenCover(isPresented: $showingCamera) {
            CompanionCameraPicker { image in
                showingCamera = false
                if let image { add(image) }
            }.ignoresSafeArea()
        }
        #endif
    }

    #if os(iOS)
    private func add(_ image: UIImage) {
        guard let jpeg = image.jpegData(compressionQuality: 0.85) else { notice = "This photo could not be read."; return }
        let total = files.reduce(jpeg.count) { $0 + $1.data.count }
        guard files.count < 8, jpeg.count <= 8 * 1024 * 1024, total <= 20 * 1024 * 1024 else {
            notice = "Files may be up to 8 MiB each and 20 MiB in all."; return
        }
        files.append(RemoteDraftAttachment(name: "Photo-\(UUID().uuidString.prefix(8).lowercased()).jpg", data: jpeg))
    }
    #endif

    private func create() {
        sending = true; notice = ""
        let team = giveTeam.isEmpty ? nil : giveTeam
        Task { @MainActor in
            do {
                _ = try await model.createTask(title: title, detail: detail, workspace: workspace.isEmpty ? nil : workspace, files: files,
                                               links: links, team: team, owner: giveOwner)
                CompanionHaptic.success.play()
                dismiss()
            } catch { notice = error.localizedDescription }
            sending = false
        }
    }
}

#if os(iOS)
/// The system camera, for a task's photo.
struct CompanionCameraPicker: UIViewControllerRepresentable {
    var done: (UIImage?) -> Void
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(done: done) }
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (UIImage?) -> Void
        init(done: @escaping (UIImage?) -> Void) { self.done = done }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            done(info[.originalImage] as? UIImage)
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { done(nil) }
    }
}
#endif

/// An Inbox task: edit it, give it to a Team, or delete it.
struct CompanionInboxTaskSheet: View {
    @ObservedObject var model: CompanionModel
    var task: RemoteTaskItem
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var detail = ""
    @State private var workspace = ""
    @State private var giveTeam = ""
    @State private var giveOwner = ""
    @State private var notice = ""
    @State private var sending = false
    @State private var confirmDelete = false

    private var current: RemoteTaskItem { model.store.tasksBoard?.inbox.first { $0.id == task.id } ?? task }
    private var edited: Bool { title != task.title || detail != task.detail || workspace != (task.workspace?.path ?? "") }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                    TextField("Description", text: $detail, axis: .vertical).lineLimit(3...12)
                    Picker("Folder", selection: $workspace) {
                        Text("None").tag("")
                        ForEach(model.taskFolders) { folder in Text(folder.name).tag(folder.path) }
                    }
                }
                if !task.references.isEmpty {
                    Section("Attached") {
                        ForEach(task.references) { ref in
                            if ref.isLink, let link = ref.url.flatMap({ URL(string: $0) }) { Link(destination: link) { Label(ref.name, systemImage: "link") } }
                            else { Label(ref.name, systemImage: ref.kind == "image" ? "photo" : "doc") }
                        }
                    }
                }
                Section("Give to a Team") {
                    CompanionGiveToFields(board: model.store.tasksBoard, team: $giveTeam, owner: $giveOwner, inboxTitle: "Choose a Team")
                    Button("Give") { give() }.disabled(giveTeam.isEmpty || sending || edited)
                    if edited { Text("Save your edits first.").font(.caption).foregroundStyle(CompanionTheme.secondary) }
                }
                Section { Button("Delete task", role: .destructive) { confirmDelete = true }.disabled(sending) }
                if current.updated != task.updated {
                    Text("This task changed on your Mac. Close it and open it again to edit the latest version.")
                        .font(.caption).foregroundStyle(CompanionTheme.secondary)
                }
                if !notice.isEmpty { Text(notice).foregroundStyle(CompanionTheme.yolo).textSelection(.enabled) }
            }
            .navigationTitle("Task").companionInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(!edited || sending || title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .confirmationDialog("Delete this task?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { send(RemoteTasksCommand.delete(task: task.id)) }
            } message: { Text("Its photos and files are deleted with it.") }
        }
        .task { title = task.title; detail = task.detail; workspace = task.workspace?.path ?? "" }
    }

    private func save() {
        var folder: String? = nil
        if workspace != (task.workspace?.path ?? "") { folder = workspace }
        // Clearing the folder is not offered from a companion: "" is not a folder.
        if folder == "" { folder = nil }
        send(RemoteTasksCommand.update(task: task.id, expectedUpdated: task.expectedUpdated ?? 0,
                                       title: title == task.title ? nil : title, detail: detail == task.detail ? nil : detail, workspace: folder))
    }
    private func give() { send(RemoteTasksCommand.give(task: task.id, team: giveTeam, owner: giveOwner)) }

    private func send(_ command: RemoteCommand) {
        sending = true; notice = ""
        Task { @MainActor in
            do { _ = try await model.performTasks(command); CompanionHaptic.success.play(); dismiss() }
            catch { notice = error.localizedDescription }
            sending = false
        }
    }
}

/// A new Team: its name, folders, approval mode, then its members in the
/// shared roster picker, whose button creates it.
struct CompanionNewTeamSheet: View {
    @ObservedObject var model: CompanionModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    /// Chosen folders, the primary first.
    @State private var folders: [String] = []
    @State private var approvalMode = "manual"
    @State private var confirmYolo = false
    @State private var creating = false
    @State private var notice = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") { TextField("Team name", text: $name) }
                Section {
                    ForEach(model.taskFolders) { folder in
                        Button { toggle(folder.path) } label: {
                            HStack {
                                Image(systemName: folders.contains(folder.path) ? "checkmark.circle.fill" : "circle")
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(folder.name)
                                    Text(folder.path).font(.caption2).foregroundStyle(CompanionTheme.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                if folders.first == folder.path { Text("Primary").font(.caption).foregroundStyle(CompanionTheme.secondary) }
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if model.taskFolders.isEmpty { Text("Add a workspace on your Mac first.").font(.caption).foregroundStyle(CompanionTheme.secondary) }
                } header: { Text("Folders") } footer: { Text("The first folder you choose is the Team's primary; up to eight.") }
                Section("Approvals") {
                    Picker("Approval mode", selection: Binding(get: { approvalMode }, set: { mode in
                        if mode == "yolo" { confirmYolo = true } else { approvalMode = mode }
                    })) {
                        ForEach(["manual", "accept_edits", "yolo"], id: \.self) { mode in Text(CompanionTheme.approvalLabel(mode)).tag(mode) }
                    }
                }
                Section {
                    NavigationLink("Members") { members }.disabled(!ready)
                } footer: {
                    Text(ready ? "Choose its members, then Create Team." : "Name the Team and choose a folder first.")
                }
                if !notice.isEmpty { Text(notice).foregroundStyle(CompanionTheme.yolo).textSelection(.enabled) }
            }
            .navigationTitle("New Team").companionInlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(creating) } }
            .confirmationDialog("Run tools without approval prompts?", isPresented: $confirmYolo, titleVisibility: .visible) {
                Button("Use YOLO", role: .destructive) { approvalMode = "yolo" }
            } message: {
                Text("YOLO lets this Team's tools edit files and run commands on your Mac without asking first.")
            }
        }
        .task { await model.refreshRemoteOptions() }
    }

    private var ready: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 120 && !folders.isEmpty && model.tasksAvailable
    }

    private func toggle(_ path: String) {
        if let index = folders.firstIndex(of: path) { folders.remove(at: index) }
        else if folders.count < 8 { folders.append(path) }
    }

    /// One seat to start from: the chat's model where it can run a Team, else the first that can.
    private var roster: ChatRosterState {
        let choices = model.models.map(CompanionPickerChoice.init)
        let current = choices.first { $0.id == model.configuration["choice"].text && $0.supportsTools }
        let start = current ?? choices.first { $0.supportsTools } ?? choices.first
        let seats = start.map { [ChatRosterSeat(name: ChatRoster.name(for: $0.label, taken: []), choice: $0.id)] } ?? []
        return ChatRosterState(seats: seats, board: true)
    }

    private var members: some View {
        ChatSharedRosterPicker(choices: model.models.map(CompanionPickerChoice.init), roster: roster, disabled: !ready,
                               pending: creating, notice: notice, critical: CompanionTheme.yolo, commitTitle: "Create Team",
                               refresh: { Task { @MainActor in await model.refreshRemoteOptions() } }, commit: create) { row, connection, size in
            CompanionProviderMark(presentation: connection ? row.connectionPresentation : row.presentation, size: size)
        }
        .navigationTitle("Members").companionInlineTitle()
    }

    private func create(_ commit: ChatRosterCommit) {
        let seats: [ChatRosterSeat], run: ChatRosterRun
        switch commit {
        case let .team(_, chosen, settings): seats = chosen; run = settings
        case let .model(choice, effort, speed):
            let label = model.models.first { $0["id"].text == choice }?["label"].text ?? "Member"
            seats = [ChatRosterSeat(name: ChatRoster.name(for: label, taken: []), choice: choice, effort: effort, speed: speed)]
            run = ChatRosterRun()
        }
        creating = true; notice = ""
        Task { @MainActor in
            do {
                _ = try await model.performTasks(RemoteTasksCommand.createTeam(
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines), folders: folders, approvalMode: approvalMode,
                    members: CompanionRoster.members(seats), execution: CompanionRoster.execution(run)))
                CompanionHaptic.success.play()
                dismiss()
            } catch { notice = error.localizedDescription }
            creating = false
        }
    }
}

/// Finished tasks, newest first.
struct CompanionTasksArchive: View {
    @ObservedObject var model: CompanionModel
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [RemoteArchivedTask] = []
    @State private var loading = true
    @State private var notice = ""

    var body: some View {
        NavigationStack {
            List {
                if loading { ProgressView().frame(maxWidth: .infinity) }
                else if rows.isEmpty { Text(notice.isEmpty ? "Nothing finished yet." : notice).foregroundStyle(CompanionTheme.secondary) }
                ForEach(Array(RemoteArchivedTask.sections(rows).enumerated()), id: \.offset) { _, group in
                    if let name = group.name { Section(name) { finished(group.rows) } } else { finished(group.rows) }
                }
            }
            .navigationTitle("Archive").companionInlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .task {
            do { rows = RemoteArchivedTask.rows(try await model.performTasks(RemoteTasksCommand.archive())) }
            catch { notice = error.localizedDescription }
            loading = false
        }
    }

    private func finished(_ rows: [RemoteArchivedTask]) -> some View {
        ForEach(rows) { row in
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).font(.subheadline)
                HStack(spacing: 0) {
                    Text(row.team.isEmpty ? "Team" : row.team)
                    if !row.ownerName.isEmpty { Text(" · " + row.ownerName) }
                    if let done = row.completedAt { Text(" · " + ChatRailTime.short(Date(timeIntervalSince1970: done))) }
                }.font(.caption).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
                if !row.detail.isEmpty { Text(row.detail).font(.caption).foregroundStyle(CompanionTheme.secondary).lineLimit(3) }
            }.padding(.vertical, 2)
        }
    }
}
