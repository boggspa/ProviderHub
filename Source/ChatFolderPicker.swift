import AppKit
import SwiftUI

struct ChatProject: Decodable, Identifiable {
    var id: String
    var name: String
    var folders: [String]
    var primary: String { folders.first ?? "" }
}

struct ChatFolderList<Label: View>: View {
    static var noFolder: String { "providerhub:no-folder" }
    let current: String
    let folders: [String]
    var projects: [ChatProject] = []
    var createProject: ((String, [String], @escaping (String?) -> Void) -> Void)?
    let choose: () -> Void
    let select: (String) -> Void
    @ViewBuilder var label: () -> Label
    @State private var open = false
    @State private var query = ""
    @State private var creatingProject = false
    @FocusState private var searchFocus: Bool

    var body: some View {
        Button { query = ""; open = true } label: { label() }
            .buttonStyle(.plain)
            .popover(isPresented: $open, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Button { open = false; DispatchQueue.main.async { choose() } } label: {
                        SwiftUI.Label("Choose Folder…", systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    TextField("Search folders", text: $query).textFieldStyle(.roundedBorder).focused($searchFocus)
                        .accessibilityLabel("Search folders")
                    Divider()
                    row(Self.noFolder, name: "No Folder", detail: "Start from scratch", icon: "bubble.left")
                    if createProject != nil {
                        Button {
                            open = false
                            DispatchQueue.main.async { creatingProject = true }
                        } label: {
                            SwiftUI.Label("New Project", systemImage: "plus")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    let matches = folders.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
                    let projectMatches = projects.filter { project in
                        query.isEmpty || project.name.localizedCaseInsensitiveContains(query)
                            || project.folders.contains { $0.localizedCaseInsensitiveContains(query) }
                    }
                    if !matches.isEmpty || !projectMatches.isEmpty {
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(projectMatches) { project in
                                    row(project.id, name: project.name,
                                        detail: project.folders.count == 1 ? "Project · 1 folder" : "Project · \(project.folders.count) folders",
                                        icon: "folder.on.folder")
                                }
                                ForEach(matches, id: \.self) { path in
                                    row(path, name: (path as NSString).lastPathComponent, detail: (path as NSString).abbreviatingWithTildeInPath, icon: "folder")
                                }
                            }
                        }.frame(height: min(280, CGFloat(matches.count + projectMatches.count) * 41))
                    } else if !query.isEmpty {
                        Text("No matching folders").foregroundStyle(.secondary).padding(.vertical, 6)
                    }
                }
                .padding(12).frame(width: 320)
                .onAppear { searchFocus = true }
                .onExitCommand { open = false }
            }
            .sheet(isPresented: $creatingProject) {
                if let createProject { ChatProjectSheet(save: createProject) }
            }
    }

    private func row(_ path: String, name: String, detail: String, icon: String) -> some View {
        Button {
            open = false
            if path != current { select(path) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 17).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if path == current { Image(systemName: "checkmark").accessibilityLabel("Selected") }
            }.padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(.plain).help(detail)
    }
}

struct ChatProjectSheet: View {
    let project: ChatProject?
    let chatCount: Int
    let save: (String, [String], @escaping (String?) -> Void) -> Void
    let delete: ((@escaping (String?) -> Void) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var name = ""
    @State private var folders: [String] = []
    @State private var saving = false
    @State private var confirmingDelete = false
    @State private var notice: String?

    init(project: ChatProject? = nil, chatCount: Int = 0,
         save: @escaping (String, [String], @escaping (String?) -> Void) -> Void,
         delete: ((@escaping (String?) -> Void) -> Void)? = nil) {
        self.project = project
        self.chatCount = chatCount
        self.save = save
        self.delete = delete
        _name = State(initialValue: project?.name ?? "")
        _folders = State(initialValue: project?.folders ?? [])
    }

    private var isWorkspace: Bool { project?.id.hasPrefix("/") == true }
    private var primaryLocked: Bool { isWorkspace || chatCount > 0 }
    private var projectName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var border: Color { .primary.opacity(0.12) }
    private var unchanged: Bool { project?.folders == folders && (isWorkspace || project?.name == projectName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(project == nil ? "Create project" : "Edit project").font(.system(size: 22, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 22, height: 22) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).disabled(saving).accessibilityLabel("Close")
            }
            HStack(spacing: 10) {
                Image(systemName: "folder").frame(width: 24).accessibilityHidden(true)
                Divider().frame(height: 24)
                if isWorkspace {
                    Text(name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("Project name", text: $name).textFieldStyle(.plain).focused($nameFocused)
                        .accessibilityLabel("Project name")
                }
            }
            .padding(.horizontal, 12).frame(height: 43)
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(border).allowsHitTesting(false) }
            HStack {
                Text("Source folders").fontWeight(.medium)
                Spacer()
                if !folders.isEmpty { SwiftUI.Label("This computer", systemImage: "laptopcomputer").foregroundStyle(.secondary) }
            }
            sources
            if primaryLocked {
                Text(isWorkspace ? "The primary folder identifies this workspace." : "The primary folder is fixed while chats are linked.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let notice { Text(notice).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack(spacing: 12) {
                if let delete, let project {
                    Button(role: .destructive) { confirmingDelete = true } label: {
                        SwiftUI.Label("Delete project…", systemImage: "trash").foregroundStyle(.red)
                    }.buttonStyle(.plain).disabled(saving)
                    .confirmationDialog("Delete “\(project.name)”?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                        Button(chatCount == 0 ? "Delete project" : "Delete project and chats", role: .destructive) {
                            saving = true
                            notice = nil
                            delete(finish)
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        let linked = chatCount == 1 ? "1 linked chat" : "\(chatCount) linked chats"
                        Text("This permanently deletes the project and \(linked) from this Mac. Source folders and files won’t be deleted. This can’t be undone.")
                    }
                }
                Spacer()
                if saving { ProgressView().controlSize(.small).accessibilityLabel("Saving changes") }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(project == nil ? "Create project" : "Save changes", action: submit).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(saving || unchanged || folders.isEmpty || (!isWorkspace && (projectName.isEmpty || projectName.count > 100)))
            }.padding(.top, 14)
        }
        .padding(24).frame(width: 540)
        .interactiveDismissDisabled(saving)
        .onAppear { nameFocused = project == nil }
    }

    private var sources: some View {
        VStack(spacing: 0) {
            if folders.isEmpty {
                VStack(spacing: 12) {
                    Text("Add a folder on this computer").foregroundStyle(.secondary)
                    Button(action: addFolders) { SwiftUI.Label("Add", systemImage: "folder.badge.plus") }
                }.frame(maxWidth: .infinity, minHeight: 105)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(folders, id: \.self) { folder in
                            sourceRow(folder)
                            Divider()
                        }
                    }
                }.frame(height: min(246, CGFloat(folders.count) * 41))
                Button(action: addFolders) {
                    SwiftUI.Label("Add folder", systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 40)
                        .padding(.horizontal, 14).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(folders.count >= 64)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(border).allowsHitTesting(false) }
        .disabled(saving)
    }

    private func sourceRow(_ folder: String) -> some View {
        let path = folder as NSString
        let title = path.lastPathComponent.isEmpty ? folder : path.lastPathComponent
        return HStack(spacing: 10) {
            Image(systemName: "folder").foregroundStyle(.secondary)
            Text(title).lineLimit(1)
            Spacer(minLength: 8)
            if folder == folders.first {
                Text("Primary").font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.primary.opacity(0.07), in: Capsule())
                    .help("Relative paths and shell commands start in this folder.")
            }
            if !primaryLocked || folder != folders.first {
                Button { folders.removeAll { $0 == folder } } label: {
                    Image(systemName: "xmark").font(.system(size: 10)).frame(width: 22, height: 22)
                }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Remove \(title)")
            }
        }
        .padding(.horizontal, 14).frame(height: 40).contentShape(Rectangle()).help(folder)
        .contextMenu {
            if !primaryLocked && folder != folders.first {
                Button("Make primary") {
                    folders.removeAll { $0 == folder }
                    folders.insert(folder, at: 0)
                }
            }
        }
    }

    private func addFolders() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = true
        picker.prompt = "Add"
        guard picker.runModal() == .OK else { return }
        for url in picker.urls where folders.count < 64 {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            if !folders.contains(path) { folders.append(path) }
        }
    }

    private func submit() {
        saving = true
        notice = nil
        save(projectName, folders, finish)
    }

    private func finish(_ error: String?) {
        saving = false
        if let error { notice = error } else { dismiss() }
    }
}

/// All coordinates here are in unflipped screen space. Give New Thread the
/// space beneath its anchor first, including a shorter scrollable branch list.
enum ChatPickerPlacement {
    static func below(anchor: NSRect, screen: NSRect, height: CGFloat, fresh: Bool) -> Bool {
        let down = anchor.minY - screen.minY - 12
        let up = screen.maxY - anchor.maxY - 12
        return down >= height || (fresh && down >= 185) || down >= up
    }
}

/// AppKit's preferred edge is expressed in the anchor view's coordinates.
struct ChatBranchPopover<Panel: View>: NSViewRepresentable {
    @Binding var open: Bool
    var fresh: Bool
    var idealHeight: CGFloat
    @ViewBuilder var panel: (CGFloat) -> Panel

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.dismissed = { if open { open = false } }
        coordinator.generation += 1
        let generation = coordinator.generation
        DispatchQueue.main.async {
            guard coordinator.generation == generation else { return }
            guard open else { coordinator.popover.performClose(nil); return }
            guard let window = view.window, let screen = window.screen else { return }
            let anchor = window.convertToScreen(view.convert(view.bounds, to: nil))
            let below = ChatPickerPlacement.below(anchor: anchor, screen: screen.visibleFrame, height: idealHeight, fresh: fresh)
            let available = below ? anchor.minY - screen.visibleFrame.minY : screen.visibleFrame.maxY - anchor.maxY
            let content = AnyView(panel(max(150, available - 28)))
            if let host = coordinator.host { host.rootView = content }
            else {
                let host = NSHostingController(rootView: content)
                host.sizingOptions = [.preferredContentSize]
                coordinator.host = host
                coordinator.popover.contentViewController = host
            }
            guard !coordinator.popover.isShown else { return }
            coordinator.popover.show(relativeTo: view.bounds, of: view, preferredEdge: below == view.isFlipped ? .maxY : .minY)
        }
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.generation += 1
        coordinator.dismissed = nil
        coordinator.popover.performClose(nil)
    }
    final class Coordinator: NSObject, NSPopoverDelegate {
        let popover = NSPopover()
        var host: NSHostingController<AnyView>?
        var dismissed: (() -> Void)?
        var generation = 0
        override init() { super.init(); popover.behavior = .transient; popover.delegate = self }
        func popoverDidClose(_ notification: Notification) { host = nil; dismissed?() }
    }
}
