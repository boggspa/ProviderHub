import AppKit
import SwiftUI

/// Paths are identities; labels are presentation only. Resolve aliases using
/// the same filesystem rule as the worker, without creating any directory.
struct ChatWorkspaceGroup: Identifiable {
    static let threadPageSize = 8
    var id: String
    var chats: [ChatSummary]
    var secondaries: [String] = []
    var project: ChatProject?
    var name: String {
        if let project { return project.name }
        if id == "providerhub:no-folder" { return "No Folder" }
        if id == NSHomeDirectory() { return "Home" }
        let basename = (id as NSString).lastPathComponent
        return basename.isEmpty ? "/" : basename
    }
    var primary: String { project?.primary ?? id }
    var folders: [String] { project?.folders ?? [id] + secondaries }
    var isMultiFolder: Bool { (project?.folders.count ?? (1 + secondaries.count)) > 1 }

    func visibleChats(showingAll: Bool) -> [ChatSummary] {
        showingAll || chats.count <= Self.threadPageSize ? chats : Array(chats.prefix(Self.threadPageSize))
    }

    func hasMoreChats(showingAll: Bool) -> Bool {
        !showingAll && chats.count > Self.threadPageSize
    }

    static func identity(_ path: String) -> String {
        if path == "providerhub:no-folder" || path.hasPrefix("providerhub:project:") { return path }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            .standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func rail(chats: [ChatSummary], folders: [String], projects: [String: [String]] = [:],
                     namedProjects: [ChatProject] = []) -> ChatRailGroups {
        var order: [String] = []
        var grouped: [String: [ChatSummary]] = [:]
        var resolvedPaths: [String: String] = [:]
        func resolved(_ path: String) -> String {
            if let cached = resolvedPaths[path] { return cached }
            let key = identity(path)
            resolvedPaths[path] = key
            return key
        }
        let named = Dictionary(uniqueKeysWithValues: namedProjects.map { ($0.id, $0) })
        for path in folders {
            let key = resolved(path)
            if grouped[key] == nil { order.append(key); grouped[key] = [] }
        }
        for project in namedProjects { order.append(project.id); grouped[project.id] = [] }
        for chat in chats {
            let key = chat.projectID.flatMap { named[$0]?.id } ?? resolved(chat.workspace)
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(chat)
        }
        let attached = Dictionary(uniqueKeysWithValues: projects.map { (resolved($0.key), $0.value.map(resolved)) })
        let all = order.map { path -> ChatWorkspaceGroup in
            // By the user's last message: a reply or helper landing never
            // moves a row under the pointer.
            ChatWorkspaceGroup(id: path, chats: (grouped[path] ?? []).sorted(by: ChatSummary.newestFirst),
                               secondaries: attached[path] ?? [], project: named[path])
        }
        let recentFirst = chats.sorted(by: ChatSummary.newestFirst)
        // Timed messages by their next time, then chats whose messages wait
        // on work (a turn, a member or a task), then those that only failed.
        func rank(_ chat: ChatSummary) -> (Int, Double) {
            if let next = chat.scheduledNext { return (0, next) }
            return ((chat.scheduledAfter ?? 0) > 0 ? 1 : 2, 0)
        }
        let scheduled = recentFirst.filter { ($0.scheduledCount ?? 0) > 0 }.sorted { rank($0) < rank($1) }
        return ChatRailGroups(projects: all.filter(\.isMultiFolder), workspaces: all.filter { !$0.isMultiFolder },
                              recents: Array(recentFirst.prefix(10)), scheduled: scheduled)
    }

    static func groups(chats: [ChatSummary], folders: [String], projects: [String: [String]] = [:]) -> [ChatWorkspaceGroup] {
        rail(chats: chats, folders: folders, projects: projects).groups
    }
}

extension ChatStanding {
    var asks: Bool { if case .asks = self { return true }; return false }
    /// In a few words, for a row's second line.
    var note: String? {
        switch self {
        case .asks(let note), .working(let note), .failed(let note): return note
        case .idle: return nil
        }
    }
    var tone: Color? {
        switch self {
        case .asks: return Semantic.approvalManual
        case .failed: return Semantic.approvalYolo
        case .working, .idle: return nil
        }
    }
}

/// The chats with something going on, for the head of Lanes' sidebar: those
/// held up on the user or failed unseen, then those at work.
struct ChatLiveChats {
    var needs: [ChatSummary] = []
    var working: [ChatSummary] = []
    var ids: Set<String> { Set((needs + working).map(\.id)) }

    init() {}
    init(_ chats: [ChatSummary], standing: (String) -> ChatStanding) {
        for chat in chats.sorted(by: ChatSummary.newestFirst) {
            switch standing(chat.id) {
            case .asks, .failed: needs.append(chat)
            case .working: working.append(chat)
            case .idle: break
            }
        }
    }
}

struct ChatRailGroups {
    var projects: [ChatWorkspaceGroup]
    var workspaces: [ChatWorkspaceGroup]
    var groups: [ChatWorkspaceGroup] { projects + workspaces }
    var recents: [ChatSummary]
    var scheduled: [ChatSummary]
}

/// Which rail sections are folded, and which open projects/workspaces have
/// expanded past their default 8-thread slice. Folding a project/workspace
/// clears its 'Show more…' state so re-expanding defaults back to 8 threads.
struct ChatRailExpansion {
    var collapsed: Set<String> = []
    var shownAll: Set<String> = []

    func isOpen(_ id: String) -> Bool { !collapsed.contains(id) }
    func showsAll(_ id: String) -> Bool { shownAll.contains(id) }

    mutating func toggle(_ id: String) {
        if collapsed.insert(id).inserted {
            shownAll.remove(id)
        } else {
            collapsed.remove(id)
            shownAll.remove(id)
        }
    }

    mutating func showMore(_ id: String) {
        shownAll.insert(id)
    }

    mutating func openWorkspace(_ id: String) {
        collapsed.remove(id)
    }
}

/// What the Chat window's panes offer the sidebar, as Claude Desktop's does:
/// which chats are on screen and a way to open one beside the focused pane.
/// Outside the Chat window it offers nothing and the sidebar shows no pane items.
struct ChatPaneOpener {
    var openChats: Set<String> = []
    var split = false
    /// Opens a chat beside the focused pane: below it when the flag is set.
    var open: ((_ chat: String?, _ below: Bool) -> Void)?
    func beside(_ chat: String? = nil) { open?(chat, false) }
    func below(_ chat: String? = nil) { open?(chat, true) }
}
private struct ChatPaneOpenerKey: EnvironmentKey { static let defaultValue = ChatPaneOpener() }
private struct ChatSearchRequestKey: EnvironmentKey { static let defaultValue: UUID? = nil }
extension EnvironmentValues {
    var chatPaneOpener: ChatPaneOpener {
        get { self[ChatPaneOpenerKey.self] }
        set { self[ChatPaneOpenerKey.self] = newValue }
    }
    var chatSearchRequest: UUID? {
        get { self[ChatSearchRequestKey.self] }
        set { self[ChatSearchRequestKey.self] = newValue }
    }
}

private typealias Semantic = HubTheme.Semantic

struct ChatWorkspaceRail: View {
    @ObservedObject var model: ChatModel
    /// Lanes' sidebar: the chats that need the user and those at work come
    /// first, each saying what it is doing.
    var lanes = false
    @Environment(\.chatPaneOpener) private var paneOpener
    @Environment(\.chatSearchRequest) private var searchRequest
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var searching = false
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @State private var expansion = ChatRailExpansion()
    @State private var pendingDelete: ChatSummary?
    @State private var editingProject: ChatWorkspaceGroup?
    /// The workspace header under the pointer; its + stays quiet until then.
    @State private var hoveredGroup: String?
    /// The row being renamed, by its place in the rail: only one at a time,
    /// and only the row that was asked, though its chat may sit in two places.
    @State private var renaming: String?

    private static let needsKey = "chat-rail-needs"
    private static let workingKey = "chat-rail-working"
    private static let recentsKey = "chat-rail-recents"
    private static let scheduledKey = "chat-rail-scheduled"

    var body: some View {
        let rail = ChatWorkspaceGroup.rail(chats: model.chats, folders: model.recentFolders, projects: model.workspaceProjects,
                                          namedProjects: model.namedProjects)
        let groups = rail.groups
        let names = Dictionary(grouping: groups, by: \.name)
        VStack(alignment: .leading, spacing: 0) {
            HubSidebarActions {
                HubSidebarAction(icon: "square.and.pencil", title: "New chat", hint: "⌘N") { model.newChat() }
                    .contextMenu {
                        if paneOpener.open != nil {
                            Button("New Chat to the Right", systemImage: "rectangle.split.2x1") { paneOpener.beside() }
                            Button("New Chat Below", systemImage: "rectangle.split.1x2") { paneOpener.below() }
                        }
                    }
                    .disabled(!model.connected)
                HubSidebarAction(icon: "house", title: "Home", hint: "⇧⌘H",
                                 selected: model.atHome && !model.startingChat && model.pendingSelection == nil) { model.goHome() }
                // The search row turns into its own field, so the glass stays put.
                if searching { searchField } else {
                    Button { searching = true } label: { HubSidebarActionLabel(icon: "magnifyingglass", title: "Search", hint: "⇧⌘F") }
                        .buttonStyle(.plain).modifier(ChatHoverFill())
                        .help("Search all threads (⇧⌘F)").accessibilityLabel("Search all threads")
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if searching && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if model.searchPending {
                            HStack(spacing: 6) {
                                ChatSharedSpinner(accent: Semantic.secondaryInk, size: 10)
                                Text("Searching…").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                            }.padding(.horizontal, 12).padding(.vertical, 8)
                        } else if model.searchResults.isEmpty {
                            Text("No matches").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                        }
                        ForEach(model.searchResults) { result in
                            Button { model.openSearchResult(result) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(result.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Semantic.ink).lineLimit(1)
                                    Text(result.excerpt).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                                        .lineLimit(3).multilineTextAlignment(.leading)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12).padding(.vertical, 7).contentShape(Rectangle())
                            }.buttonStyle(.plain).modifier(ChatRailBacking())
                        }
                        if model.searchLimited {
                            Text("First 200 matches shown").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                        }
                    } else {
                    // Give each placement its own lazy-stack identity; commands
                    // continue to use the original ChatSummary.id.
                    let live = lanes ? ChatLiveChats(model.chats, standing: model.standing) : ChatLiveChats()
                    liveSection("Needs you", key: Self.needsKey, chats: live.needs)
                    liveSection("Working", key: Self.workingKey, chats: live.working)
                    let recents = rail.recents.filter { !live.ids.contains($0.id) }
                    if live.ids.isEmpty || !recents.isEmpty {
                        collapsibleSection("Recents", key: Self.recentsKey)
                        if expansion.isOpen(Self.recentsKey) {
                            ForEach(recents) { chat in chatRow(chat, place: "recent:\(chat.id)", showWorkspace: true) }
                            if recents.isEmpty && model.connected { noChats }
                        }
                    }
                    if !rail.scheduled.isEmpty {
                        collapsibleSection("Scheduled", key: Self.scheduledKey)
                        if expansion.isOpen(Self.scheduledKey) {
                            ForEach(rail.scheduled) { chat in chatRow(chat, place: "scheduled:\(chat.id)", showWorkspace: true) }
                        }
                    }
                    sectionHeader("Projects")
                    ForEach(groups) { group in
                        workspaceHeader(group, duplicate: (names[group.name]?.count ?? 0) > 1)
                        if expansion.isOpen(group.id) {
                            let showingAll = expansion.showsAll(group.id)
                            if let project = group.project {
                                ForEach(project.folders, id: \.self) { folder in
                                    sourceFolderRow(folder, isPrimary: folder == project.primary)
                                }
                            } else {
                                ForEach(group.secondaries, id: \.self) { folder in
                                    sourceFolderRow(folder)
                                        .contextMenu { Button("Disconnect") { model.detachFolder(from: group.id, folder) } }
                                }
                            }
                            ForEach(group.visibleChats(showingAll: showingAll)) { chat in
                                chatRow(chat, place: "workspace:\(group.id):\(chat.id)")
                            }
                            if group.hasMoreChats(showingAll: showingAll) {
                                showMoreRow(group, place: "workspace-more:\(group.id)")
                            }
                            if group.chats.isEmpty { noChats }
                        }
                    }
                    if groups.isEmpty {
                        Text(model.connected ? "Choose a folder to begin." : (model.connectionError.isEmpty ? "Connecting…" : "Chat could not connect. Use Retry connection above."))
                            .font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk).padding(.horizontal, 12).padding(.vertical, 8)
                    }
                    }
                }.padding(.horizontal, 6).padding(.bottom, 8)
            }
        }
        .onAppear { if searchRequest != nil { searching = true } }
        .onChange(of: searchRequest) { _, request in if request != nil { searching = true; searchFocused = true } }
        .task(id: searchText) {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            model.searchTranscripts(searchText)
        }
        .onChange(of: [model.selectedID, model.selected?.workspaceSelection]) { _, _ in
            if let chat = model.selected { expansion.openWorkspace(chat.projectID ?? ChatWorkspaceGroup.identity(chat.workspace)) }
        }
        .sheet(item: $editingProject) { group in
            let project = group.project ?? ChatProject(id: group.id, name: group.name, folders: group.folders)
            ChatProjectSheet(project: project, chatCount: group.chats.count) { name, folders, finish in
                model.updateProject(group, name: name, folders: folders, finish: finish)
            } delete: { finish in
                model.deleteProject(group, finish: finish)
            }
        }
        .confirmationDialog("Delete “\(pendingDelete?.title ?? "")”?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { chat in
            Button("Delete", role: .destructive) { model.delete(chat.id) }
        } message: { _ in Text("The saved transcript is removed from this Mac.") }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 12.5)).foregroundStyle(Semantic.secondaryInk).frame(width: 16, height: 16)
            // The field does not exist until the row is asked for, so it takes focus as it arrives.
            TextField("Search all threads", text: $searchText).textFieldStyle(.plain).font(.system(size: 13))
                .focused($searchFocused).onAppear { searchFocused = true }
            Button { closeSearch() } label: {
                Image(systemName: "xmark").font(.system(size: 9.5, weight: .semibold)).frame(width: 16, height: 16).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk).help("Close search").accessibilityLabel("Close search")
        }
        .padding(.leading, 12).padding(.trailing, 6).frame(height: 30)
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.raisedSurface))
        .onExitCommand { closeSearch() }
    }

    private func closeSearch() { searching = false; searchText = ""; searchFocused = false }

    private func sectionHeader(_ title: String) -> some View { HubSidebarSectionHeader(title: title) }

    private var noChats: some View {
        Text("No chats yet").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).padding(.leading, 36).padding(.vertical, 4)
    }

    private func collapsibleSection(_ title: String, key: String) -> some View {
        let open = expansion.isOpen(key)
        return Button {
            expansion.toggle(key)
        } label: {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(open ? 90 : 0)).opacity(0.7).frame(width: 16, height: 16)
            }.foregroundStyle(Semantic.secondaryInk).contentShape(Rectangle())
        }.buttonStyle(.plain)
        .padding(.leading, 12).padding(.trailing, 6).padding(.top, 12).padding(.bottom, 2)
        .accessibilityLabel(title).accessibilityValue(open ? "Expanded" : "Collapsed")
    }

    private func workspaceHeader(_ group: ChatWorkspaceGroup, duplicate: Bool) -> some View {
        let label = group.name
        let open = expansion.isOpen(group.id)
        return HStack(spacing: 2) {
            Button {
                expansion.toggle(group.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 16, height: 16)
                    Image(systemName: group.isMultiFolder ? "folder.on.folder" : "folder").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Semantic.secondaryInk).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label).font(.system(size: 15.6, weight: .semibold)).lineLimit(1)
                        if duplicate { Text(group.primary).font(.system(size: 10)).foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.middle) }
                    }
                    Spacer(minLength: 0)
                    if !open { ChatRailQuestionMark(count: openQuestions(group.chats)) }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(group.primary)
                .accessibilityLabel(label).accessibilityValue(open ? "Expanded" : "Collapsed")
            Button { model.newChat(in: group.id) } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .medium)).frame(width: 22, height: 22).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!model.connected)
                .foregroundStyle(hoveredGroup == group.id ? Semantic.ink : Semantic.secondaryInk.opacity(0.55))
                .help("New chat here").accessibilityLabel("New chat in \(label)")
        }.foregroundStyle(Semantic.ink).padding(.leading, 12).padding(.trailing, 3).padding(.top, 8).padding(.bottom, 2)
        .onHover { over in hoveredGroup = over ? group.id : hoveredGroup == group.id ? nil : hoveredGroup }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hoveredGroup)
        .contextMenu {
            if group.id != "providerhub:no-folder" {
                Button("Edit Project…", systemImage: "folder.badge.gearshape") { editingProject = group }
                    .disabled(!model.connected)
            }
        }
    }

    private func sourceFolderRow(_ folder: String, isPrimary: Bool = false) -> some View {
        let name = (folder as NSString).lastPathComponent
        let label = folder == NSHomeDirectory() ? "Home" : name.isEmpty ? "/" : name
        return HStack(spacing: 8) {
            Image(systemName: "folder").font(.system(size: 10)).foregroundStyle(Semantic.secondaryInk).frame(width: 16, height: 16)
            Text(label).font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
            Spacer(minLength: 0)
            if isPrimary { Text("Primary").font(.system(size: 10)).foregroundStyle(Semantic.secondaryInk) }
        }
        .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 3)
        .contentShape(Rectangle())
        .help(folder)
        .accessibilityLabel(isPrimary ? "Primary folder \(label)" : "Attached folder \(label)")
    }

    @ViewBuilder private func liveSection(_ title: String, key: String, chats: [ChatSummary]) -> some View {
        if !chats.isEmpty {
            collapsibleSection(title, key: key)
            if expansion.isOpen(key) {
                ForEach(chats) { chat in chatRow(chat, place: key + ":" + chat.id, says: true) }
            }
        }
    }

    private func chatRow(_ chat: ChatSummary, place: String, showWorkspace: Bool = false, says: Bool = false) -> some View {
        ChatRailRow(model: model, chat: chat, showWorkspace: showWorkspace, standing: lanes ? model.standing(of: chat.id) : nil, says: says,
                    unread: model.unreadChats.contains(chat.id),
                    renaming: Binding(get: { renaming == place }, set: { renaming = $0 ? place : nil })) { pendingDelete = chat }
            .id(place)
    }

    /// In threads the rail does not show, for what stands in their place.
    private func openQuestions(_ hidden: some Sequence<ChatSummary>) -> Int { hidden.reduce(0) { $0 + model.openQuestions(in: $1.id) } }

    private func showMoreRow(_ group: ChatWorkspaceGroup, place: String) -> some View {
        let label = group.name
        return Button {
            expansion.showMore(group.id)
        } label: {
            HStack(spacing: 4) {
                Text("Show more…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Semantic.secondaryInk)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ChatRailQuestionMark(count: openQuestions(group.chats.dropFirst(ChatWorkspaceGroup.threadPageSize)))
            }
            .padding(.leading, 36).padding(.trailing, 6).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(ChatRailBacking())
        .accessibilityLabel("Show more chats in \(label)")
        .id(place)
    }
}

/// Marks a thread that waits for the user's answer, or a place that hides one.
private struct ChatRailQuestionMark: View {
    var count: Int

    var body: some View {
        if count > 0 {
            let label = count == 1 ? "Has a question for you" : "Has \(count) questions for you"
            Image(systemName: "questionmark.circle.fill").font(.system(size: 14, weight: .semibold))
                .symbolRenderingMode(.palette).foregroundStyle(.white, Semantic.approvalManual)
                .frame(width: 16, height: 16).help(label).accessibilityLabel(label)
        }
    }
}

/// One chat in the rail, with its schedule control and activity at the trailing edge.
private struct ChatRailRow: View {
    @ObservedObject var model: ChatModel
    var chat: ChatSummary
    var showWorkspace = false
    /// What it is doing, for its mark in Lanes: a hand for whatever it asks,
    /// not an approval alone, and a triangle for a failure not yet seen.
    var standing: ChatStanding? = nil
    /// Says so too, in place of where and on what it runs.
    var says = false
    /// Finished, failed or stopped to ask since the user last looked at it.
    /// The model decides that (`ChatModel.unreadChats`); the rail only draws it.
    var unread = false
    @Binding var renaming: Bool
    var delete: () -> Void
    @Environment(\.chatPaneOpener) private var paneOpener
    @State private var renameText = ""
    @State private var showingSchedule = false
    @FocusState private var renameFocused: Bool

    private static let insets = EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 6)

    var body: some View {
        let selected = chat.id == (model.pendingSelection ?? (model.atHome ? nil : model.selectedID))
        let route = model.models.first { $0.route == chat.route && $0.account == chat.account }
        HStack(alignment: .top, spacing: 4) {
            Group {
                if renaming { content(route) } else {
                    Button { model.select(chat.id) } label: { content(route) }.buttonStyle(.plain).disabled(!model.connected)
                }
            }
            .onDrag {
                let provider = NSItemProvider()
                guard !renaming else { return provider }
                provider.registerDataRepresentation(forTypeIdentifier: "com.mistralbridge.providerhub.chat-id", visibility: .ownProcess) { completion in
                    completion(Data(chat.id.utf8), nil)
                    return nil
                }
                return provider
            }
            if let count = chat.scheduledCount, count > 0 { scheduleButton(count, route: route) }
            let questions = model.openQuestions(in: chat.id)
            ChatRailQuestionMark(count: questions).padding(.top, 1)
            if questions == 0 || model.needsApproval(chat.id) { ZStack { status(route) }.frame(width: 16, height: 16).padding(.top, 1) }
        }
        .padding(Self.insets)
        .modifier(ChatRailBacking(selected: selected))
        // The selected row carries its model's accent as a 2pt leading bar,
        // the rail's one touch of colour; an unbranded route keeps it neutral.
        .overlay(alignment: .leading) {
            if selected {
                RoundedRectangle(cornerRadius: 1).fill(route?.accent ?? Semantic.secondaryInk)
                    .frame(width: 2).padding(.vertical, 8).padding(.leading, 4).accessibilityHidden(true)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            if paneOpener.open != nil {
                Menu("Open in") {
                    Button("Split View") { paneOpener.beside(chat.id) }
                    Button("Split View Below") { paneOpener.below(chat.id) }
                }.disabled(!model.connected)
                Divider()
            }
            Button("Rename") { renameText = chat.title; renaming = true }.disabled(model.isActive(chat.id))
            // The Tasks board shows this chat as a Team; the chat is untouched.
            if model.isOnBoard(chat.id) {
                Button("Remove from Tasks board") { model.setOnBoard(chat.id, false) }.disabled(!model.connected)
            } else {
                Button("Show on Tasks board") { model.setOnBoard(chat.id, true) }.disabled(!model.connected)
            }
            Button("Delete…") { delete() }.disabled(model.isActive(chat.id))
        }
    }

    private func content(_ route: ChatRoute?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            mark(route)
            VStack(alignment: .leading, spacing: 2) {
                if renaming {
                    TextField("Title", text: $renameText).textFieldStyle(.plain).font(.system(size: 13, weight: .medium))
                        .focused($renameFocused).onAppear { renameFocused = true }
                        .onSubmit {
                            let title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !title.isEmpty, title != chat.title { model.rename(chat.id, title: title) }
                            renaming = false
                        }.onExitCommand { renaming = false }
                } else {
                    Text(chat.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Semantic.ink)
                        .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                }
                // The age never gives way: the place and model truncate before it.
                // It keeps its own time, so an idle window does not show a stale one.
                // It counts from the user's last message, the rail's order.
                HStack(spacing: 0) {
                    let note = says ? standing?.note : nil
                    Text(note ?? detail(route)).lineLimit(1).truncationMode(.tail)
                        .foregroundStyle((note == nil ? nil : standing?.tone) ?? Semantic.secondaryInk).help(note ?? "")
                    TimelineView(.everyMinute) { _ in
                        if let age = ChatRailTime.short(chat.listOrder) { Text(" · " + age).fixedSize() }
                    }
                }.font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.contentShape(Rectangle())
    }

    private func scheduleButton(_ count: Int, route: ChatRoute?) -> some View {
        let label = count == 1 ? "1 scheduled message" : "\(count) scheduled messages"
        // No next time: the rest wait on work rather than a clock, or failed.
        let timing = chat.scheduledNext.map { "Next " + ChatScheduleTime.label(Date(timeIntervalSince1970: $0)) }
            ?? ((chat.scheduledAfter ?? 0) > 0 ? "Waiting on work" : "Failed")
        return Button { showingSchedule = true } label: {
            HStack(spacing: 2) {
                Image(systemName: "clock").font(.system(size: 12, weight: .medium))
                if count > 1 && !paneOpener.openChats.contains(chat.id) {
                    Text("\(count)").font(.system(size: 10, weight: .semibold)).monospacedDigit()
                }
            }
            .foregroundStyle(route?.accent ?? Semantic.secondaryInk)
            .fixedSize().padding(.horizontal, 3).frame(minWidth: 20, minHeight: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatRailBacking()).disabled(!model.connected)
        .help(label + " · " + timing)
        .accessibilityLabel(label).accessibilityValue(timing)
        .accessibilityHint("Opens scheduled messages for this thread")
        .popover(isPresented: $showingSchedule, arrowEdge: .trailing) {
            ChatSchedulePanel(model: model, draft: false, chatID: chat.id) { showingSchedule = false }
                .id(chat.id)
        }
    }

    @ViewBuilder private func mark(_ route: ChatRoute?) -> some View {
        if let presentation = route?.presentation { ProviderMark(presentation: presentation, size: 16) }
        else { Image(systemName: "bubble.left").font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk).frame(width: 16, height: 16) }
    }

    /// Exactly one mark: waiting on the user, working, finished unseen, or on
    /// screen in another pane. A question has its own, in place of these.
    @ViewBuilder private func status(_ route: ChatRoute?) -> some View {
        if model.needsApproval(chat.id) || standing?.asks == true {
            Image(systemName: "hand.raised.fill").font(.system(size: 11))
                .foregroundStyle(Semantic.approvalManual).accessibilityLabel(standing?.note ?? "Needs approval")
        } else if case .failed(let why) = standing {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10.5))
                .foregroundStyle(Semantic.approvalYolo).accessibilityLabel("Failed: " + why)
        } else if standing != nil || !paneOpener.openChats.contains(chat.id), model.isActive(chat.id) {
            ChatSharedSpinner(accent: route?.accent ?? Semantic.secondaryInk)
        } else if unread {
            Circle().fill(route?.accent ?? Semantic.secondaryInk).frame(width: 7, height: 7).accessibilityLabel("Finished, not yet seen")
        } else if paneOpener.split, paneOpener.openChats.contains(chat.id) {
            // On screen in one of the window's panes. A glyph, not Claude
            // Desktop's dot: here a dot means finished and unseen.
            Image(systemName: "rectangle.split.2x1").font(.system(size: 10)).foregroundStyle(Semantic.secondaryInk)
                .help("Open in a pane").accessibilityLabel("Open in a pane")
        }
    }

    private func detail(_ route: ChatRoute?) -> String {
        let label = route?.label ?? chat.route
        guard showWorkspace else { return label }
        if let project = model.project(chat.projectID) { return project.name + " · " + label }
        let resolved = ChatWorkspaceGroup.identity(chat.workspace)
        let name = resolved == "providerhub:no-folder" ? "No Folder" : (resolved as NSString).lastPathComponent
        return (resolved == NSHomeDirectory() ? "Home" : name.isEmpty ? "/" : name) + " · " + label
    }
}

/// What sits behind a rail row: the selection fill, or a quieter one that
/// fades in under the pointer.
private struct ChatRailBacking: ViewModifier {
    var selected = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                .fill(selected ? Semantic.selection : hovering ? Semantic.raisedSurface : Color.clear))
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
    }
}
