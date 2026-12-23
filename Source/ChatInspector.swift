import AppKit
import SwiftUI

private typealias Semantic = HubTheme.Semantic

struct ChatInspector: View {
    @ObservedObject var model: ChatModel
    var browserStore: ChatBrowserStore? = nil
    var browserInPane = false
    @State private var reports: [URL] = []
    @StateObject private var compute = ChatComputeModel()

    private var report: Binding<URL?> {
        Binding(get: { model.checkReportKey.flatMap { model.checkReports[$0] } },
                set: { if let key = model.checkReportKey { model.checkReports[key] = $0 } })
    }
    /// Checks comes and goes with the work: this workspace has run something,
    /// the chat named a report, or the user opened one.
    private var hasChecks: Bool {
        report.wrappedValue != nil || !reports.isEmpty || compute.snapshot?.jobs(in: model.selected?.workspace).isEmpty == false
    }
    private var tabs: [ChatInspectorTab] { ChatInspectorTab.allCases.filter { $0 != .checks || hasChecks } }
    private var checksRunning: Int { compute.snapshot?.jobs(in: model.selected?.workspace).filter(\.isActive).count ?? 0 }
    private var latestEntry: String {
        (model.checkReportKey ?? "") + "|" + (model.entries.last.map { $0.id + ($0.recorded == false ? ":running" : "") } ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            ChatSharedInspectorTabs(items: tabs.map {
                let count = $0 == .processes ? model.runningProcessCount : ($0 == .checks ? checksRunning : 0)
                return .init(id: $0.rawValue, label: $0.label, title: $0.title, icon: $0.icon, count: count)
            }, selected: model.inspectorTab.rawValue, accent: model.activeAccent) {
                if let tab = ChatInspectorTab(rawValue: $0) { model.inspectorTab = tab }
            }
            Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width)
            switch model.inspectorTab {
            case .changes: ChatChangesPane(model: model)
            case .agents: ChatAgentsPane(model: model)
            case .side: ChatSidePane(model: model)
            case .processes: ChatProcessesPane(model: model)
            case .browser:
                if browserInPane { ChatInspectorEmpty(icon: "globe", text: "Browser is open in a workspace pane.") }
                else if let browserStore, let chat = model.selectedID { ChatBrowserPane(chatID: chat, store: browserStore) }
                else { ChatInspectorEmpty(icon: "globe", text: "Choose a chat to open its browser.") }
            case .checks:
                ChatChecksPane(
                    compute: compute,
                    workspace: model.selected?.workspace,
                    reports: reports,
                    activity: latestEntry,
                    selection: report,
                    accent: model.activeAccent,
                    canPreviewMesh: { ChatMeshLoader.isSupported(path: $0) },
                    onPreviewMesh: { _ = ChatMeshViewer.shared.show(path: $0) }
                ).id(model.checkReportKey)
            }
        }.frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: latestEntry, initial: true) { _, _ in reports = namedReports() }
        // A chat with nothing to check has no Checks tab to stand on.
        .onChange(of: model.inspectorTab == .checks && !hasChecks, initial: true) { _, stranded in
            if stranded { model.inspectorTab = .changes }
        }
        .task {
            while !Task.isCancelled {
                await compute.observe()
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            }
        }
    }

    /// Reports this chat's recent shell output named, for checks run without
    /// the scheduler. Only those still on disk.
    private func namedReports() -> [URL] {
        guard let workspace = model.selected?.workspace else { return [] }
        let outputs = model.entries.suffix(64).reversed().compactMap { entry -> String? in
            guard entry.kind == "tool", entry.tool == "run_shell" || entry.tool == "read_process" else { return nil }
            return entry.detail ?? entry.text
        }
        return ChatVisualEvidence.suggestions(in: outputs, workspace: workspace).filter { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// A collapsible inspector section's title: a quiet chevron, then the name.
struct ChatInspectorSectionLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.font(.system(size: 9, weight: .semibold)).foregroundStyle(Semantic.secondaryInk).frame(width: 10)
            configuration.title.font(.system(size: 13, weight: .semibold)).foregroundStyle(Semantic.ink)
        }.contentShape(Rectangle())
    }
}

/// An inspector tab with nothing to show: one quiet glyph and one line. A
/// second, fainter line says what would appear here.
private struct ChatInspectorEmpty: View {
    var icon: String
    var text: String
    var detail = ""
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 28, weight: .light)).foregroundStyle(.tertiary).accessibilityHidden(true)
            Text(text).font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
            if !detail.isEmpty { Text(detail).font(.system(size: 11)).foregroundStyle(.tertiary) }
        }.multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Loading, as every inspector section says it: a small spinner and the words on one baseline.
struct ChatInspectorLoading: View {
    var text: String
    var body: some View {
        HStack(spacing: 6) {
            ChatSharedSpinner(accent: Semantic.secondaryInk, size: 10).accessibilityHidden(true)
            Text(text).font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
        }
    }
}

private struct ChatChangesPane: View {
    @ObservedObject var model: ChatModel
    @State private var expanded = Set<String>()

    private var summary: String {
        guard let changes = model.gitChanges else { return "File Changes" }
        let count = changes.files.count
        var text = changes.truncated ? "Partial preview · \(count) shown" : "\(count) changed \(count == 1 ? "file" : "files")"
        if !changes.commits.isEmpty {
            let commits = changes.commits.count
            text += " · \(commits) \(commits == 1 ? "commit" : "commits") this turn"
        }
        return text
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                changesBody.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                Divider()
                ChatGitOverviewPane(model: model)
                    .frame(height: min(320, max(120, geometry.size.height * 0.4)))
            }
        }
    }

    private var changesBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(summary)
                    .font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk)
                Spacer()
                // The first read says so in the pane; only a refresh spins here.
                if model.gitChangesLoading, model.gitChanges != nil { ChatSharedSpinner(accent: Semantic.secondaryInk, size: 10) }
                Button { model.refreshChanges() } label: { Image(systemName: "arrow.clockwise").font(.system(size: 11)) }
                    .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk)
                    .disabled(model.gitChangesLoading).help("Refresh changes").accessibilityLabel("Refresh file changes")
            }.padding(.horizontal, 14).padding(.vertical, 10)
            if !model.inspectorNotice.isEmpty { ChatInspectorEmpty(icon: "exclamationmark.circle", text: model.inspectorNotice) }
            else if let changes = model.gitChanges {
                if changes.files.isEmpty && changes.commits.isEmpty {
                    ChatInspectorEmpty(icon: "plusminus", text: changes.truncated ? "Couldn’t finish reading changes." : "No file changes.")
                }
                else {
                    let authors = model.fileAuthors()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(changes.files) { file in
                                if file.status == "?", file.path.hasSuffix("/") {
                                    Label(file.path, systemImage: "folder").font(.system(size: 12))
                                        .lineLimit(1).truncationMode(.middle).help("Untracked folder · " + file.path)
                                } else {
                                    fileDisclosure(id: "work:\(file.path)", path: file.path, oldPath: file.oldPath, status: file.status, added: file.added, deleted: file.deleted, binary: file.binary, diff: file.diff, author: authors[file.path])
                                }
                            }
                            if !changes.commits.isEmpty {
                                Text("Committed this turn")
                                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                                    .padding(.top, changes.files.isEmpty ? 0 : 8)
                                ForEach(changes.commits) { commit in
                                    commitDisclosure(commit)
                                }
                            }
                            if changes.truncated { Text("Some files or patches are omitted. Untracked folders may be grouped.").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk) }
                        }.padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 14)
                    }
                }
            } else if model.gitChangesLoading { ChatInspectorLoading(text: "Reading changes…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { ChatInspectorEmpty(icon: "folder", text: "Choose a Git workspace.") }
            Spacer(minLength: 0)
        }
        .task(id: "\(model.selectedID ?? "")|\(model.selected?.workspace ?? "")|\(model.connected)") {
            model.primeChangesActivity()
            model.refreshChanges()
        }
        .onChange(of: model.busy) { _, busy in if !busy { model.refreshChanges() } }
        .task(id: "\(model.selectedID ?? "")|\(model.selected?.workspace ?? "")|\(model.busy)|\(model.connected)|\(model.inspectorVisible)|\(model.inspectorTab)") {
            await pollLiveChanges()
        }
        .onChange(of: model.gitChanges?.files.map(\.path)) { _, paths in
            if expanded.isEmpty, model.gitChanges?.truncated == false, let first = paths?.first { expanded.insert("work:\(first)") }
        }
    }

    private func pollLiveChanges() async {
        guard model.busy, let chat = model.selectedID, let workspace = model.selected?.workspace else { return }
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: 2_500_000_000) } catch { return }
            guard !Task.isCancelled, model.pollChangesActivity(chat: chat, workspace: workspace) else { return }
        }
    }

    private func expansion(_ id: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) }, set: { value in
            if value { expanded.insert(id) } else { expanded.remove(id) }
        })
    }

    private func commitWhen(_ value: String) -> String {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime]
        guard let date = parser.date(from: value) else { return value }
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }

    @ViewBuilder private func commitDisclosure(_ commit: ChatCommit) -> some View {
        let added = commit.files.reduce(0) { $0 + $1.added }
        let deleted = commit.files.reduce(0) { $0 + $1.deleted }
        let open = expansion(commit.id)
        VStack(alignment: .leading, spacing: 8) {
            Button { open.wrappedValue.toggle() } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(commit.subject.isEmpty ? String(commit.hash.prefix(7)) : commit.subject)
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(Semantic.ink).lineLimit(1)
                        Text(String(commit.hash.prefix(7)) + " · " + commit.author + " · " + commitWhen(commit.time))
                            .font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    ChatSharedLineCounts(added: added, deleted: deleted, secondary: Semantic.secondaryInk)
                    Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                        .rotationEffect(.degrees(open.wrappedValue ? 90 : 0))
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(commit.subject).accessibilityValue(open.wrappedValue ? "Expanded" : "Collapsed")
            if open.wrappedValue {
                if commit.files.isEmpty {
                    Text(commit.truncated ? "File list truncated." : "No files in this commit.")
                        .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(commit.files) { file in
                            fileDisclosure(id: commit.hash + ":" + file.path, path: file.path, oldPath: file.oldPath, status: file.status, added: file.added, deleted: file.deleted, binary: file.binary, diff: file.diff, author: nil)
                        }
                    }.padding(.leading, 10)
                }
            }
        }
    }

    @ViewBuilder private func fileDisclosure(id: String, path: String, oldPath: String?, status: String, added: Int, deleted: Int, binary: Bool, diff: String, author: ChatFileAuthor?) -> some View {
        ChatSharedDiffDisclosure(path: path, oldPath: oldPath, status: status, added: added, deleted: deleted, binary: binary, diff: diff,
                                 ink: Semantic.ink, secondary: Semantic.secondaryInk, fill: Semantic.cardFill, rim: Semantic.hairline,
                                 expanded: expansion(id)) {
            if let author {
                ChatProviderIcon(presentation: model.presentation(for: author), size: 12)
                if !author.name.isEmpty { Text(author.name).font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(1) }
            }
        }
    }
}

private struct ChatAgentsPane: View {
    @ObservedObject var model: ChatModel
    @Environment(\.hubWindow) private var window
    @State private var showEarlierTasks = false
    private var selected: ChatAgent? { model.agents.first { $0.id == model.inspectedAgentID } }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let selected {
                let route = model.models.first { $0.route == selected.route && $0.account == selected.account }
                HStack(spacing: 7) {
                    Button { model.inspectedAgentID = nil } label: {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)).frame(width: 16, height: 20).contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk).help("All subagents").accessibilityLabel("All subagents")
                    ChatProviderIcon(presentation: route?.presentation, size: 16)
                    Text(selected.label).font(.system(size: 13, weight: .semibold)).foregroundStyle(Semantic.ink).lineLimit(1)
                    Spacer(minLength: 0)
                    if selected.busy { ChatSharedSpinner(accent: route?.accent ?? Semantic.secondaryInk) }
                }.padding(.horizontal, 14).padding(.vertical, 10)
                Text(selected.task).font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(3).padding(.horizontal, 14).padding(.bottom, 8)
                InspectorTranscript(model: model, entries: selected.entries, busy: selected.busy, workspace: selected.workspace, userTitle: "Parent task")
                if selected.truncated == true { Text("Recent activity shown; full transcript is saved.").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).padding(.horizontal, 14) }
                Text(selected.status.capitalized + (selected.readOnly == true ? " · Read only" : "") + (selected.changedFiles.isEmpty ? "" : " · \(selected.changedFiles.count) files changed"))
                    .font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).padding(14)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if let window, let tasks = window.tasks, let chat = model.stateChatID {
                            ChatTaskInspectorLink(model: tasks, chat: chat, tabs: window.tabs)
                        }
                        ChatTeamControls(model: model)
                        if let chat = model.selectedID {
                            Divider().padding(.horizontal, 14)
                            ChatTodosSection(model: model)
                            Divider().padding(.horizontal, 14)
                            ChatBlackboardSection(model: model, chat: chat)
                            Divider().padding(.horizontal, 14)
                            ChatBlackboardFilesSection(model: model, chat: chat)
                        }
                        if !model.agents.isEmpty {
                        Divider().padding(.horizontal, 14)
                        HStack(spacing: 6) {
                            Button { showEarlierTasks.toggle() } label: {
                                Label("Earlier delegated tasks", systemImage: showEarlierTasks ? "chevron.down" : "chevron.right")
                            }.buttonStyle(.plain).labelStyle(ChatInspectorSectionLabel()).accessibilityValue(showEarlierTasks ? "Expanded" : "Collapsed")
                            Text("\(model.agents.count)").font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
                            Spacer(minLength: 0)
                        }.padding(.horizontal, 14).padding(.top, 14).padding(.bottom, showEarlierTasks ? 4 : 14)
                        if showEarlierTasks { ForEach(model.agents) { agent in
                            let route = model.models.first { $0.route == agent.route && $0.account == agent.account }
                            Button { model.inspectedAgentID = agent.id } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    ChatProviderIcon(presentation: route?.presentation, size: 16)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(agent.label).font(.system(size: 12, weight: .semibold)).foregroundStyle(Semantic.ink).lineLimit(1)
                                        Text(agent.task).font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(2).multilineTextAlignment(.leading)
                                        Text(agent.status.capitalized).font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
                                    }
                                    Spacer(minLength: 0)
                                    if agent.busy { ChatSharedSpinner(accent: route?.accent ?? Semantic.secondaryInk).accessibilityHidden(true) }
                                    else { Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk).frame(height: 16) }
                                }.padding(.horizontal, 14).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        } }
                        }
                    }.padding(6)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct ChatSidePane: View {
    @ObservedObject var model: ChatModel
    @State private var showingModels = false
    @State private var choiceID: String?
    @State private var effort: String?
    @State private var height: CGFloat = 24
    private var route: ChatRoute? {
        if let side = model.sideChat { return model.models.first { $0.route == side.route && $0.account == side.account } }
        return choiceID.flatMap { id in model.models.first { $0.id == id } } ?? model.selectedRoute ?? model.models.first
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { showingModels = true; if !model.busy { model.refresh() } } label: {
                    HStack(spacing: 6) {
                        ChatProviderIcon(presentation: route?.presentation)
                        Text(route?.label ?? "Choose model").font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 8))
                    }
                }.buttonStyle(.plain).disabled(model.sideChat?.busy == true || model.sideOpening || model.branchBusy)
                    .accessibilityLabel("Side Chat model")
                    .popover(isPresented: $showingModels, arrowEdge: .bottom) {
                        ChatModelPicker(model: model, dismiss: { showingModels = false }, initialChoiceID: route?.id,
                                        initialEffort: model.sideChat?.effort ?? effort ?? "", onSelect: { id, level in
                            choiceID = id; effort = level
                            if model.sideChat != nil { model.setSideModel(choice: id, effort: level) }
                        })
                    }
                Spacer(minLength: 0)
                if model.sideChat != nil {
                    Button { model.closeSideChat() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("Discard Side Chat").help("Discard this temporary conversation")
                }
            }.padding(14)
            if let side = model.sideChat {
                InspectorTranscript(model: model, entries: side.entries, busy: side.busy, workspace: side.workspace)
                if side.truncated == true { Text("Recent activity shown.").font(.system(size: 10)).foregroundStyle(.secondary) }
                if let workspace = side.workspace, workspace != model.selected?.workspace {
                    Text((workspace as NSString).abbreviatingWithTildeInPath).font(.system(size: 10)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help("Side Chat keeps its original workspace").padding(.horizontal, 12)
                }
                HStack(alignment: .bottom, spacing: 5) {
                    ComposerTextView(text: $model.sideDraft, height: $height, placeholder: "Ask a side question…",
                                     enabled: model.connected && model.pendingSideText == nil && !model.branchBusy,
                                     maxHeight: 120) { model.sendSide() }
                        .frame(height: min(height, 120)).accessibilityLabel("Side Chat message")
                    if side.busy {
                        if !model.sideDraft.isEmpty { sideSendButton("arrow.uturn.forward", label: "Send update to the running Side Chat") }
                        Button { model.stopSide() } label: { Image(systemName: "stop.fill").frame(width: 24, height: 24) }
                            .buttonStyle(.plain).accessibilityLabel("Stop Side Chat")
                    } else { sideSendButton("arrow.up", label: "Send to Side Chat") }
                }.padding(8).hubCard(cornerRadius: 10, accent: model.activeAccent).padding(.horizontal, 12)
                Text(model.sideNotice.isEmpty ? "Temporary · Read only" : model.sideNotice)
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(3).padding(12)
            } else {
                Spacer()
                Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 28, weight: .light)).foregroundStyle(.tertiary).accessibilityHidden(true)
                Text("A side conversation from this point.").font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk).padding(.top, 8)
                Text("Temporary · Read only").font(.system(size: 11)).foregroundStyle(.tertiary).padding(.top, 4)
                Button("Fork conversation") {
                    if let route { model.openSideChat(choice: route.id, effort: effort ?? "") }
                }.controlSize(.small).disabled(route == nil || model.sideOpening || !model.connected || model.selectedID == nil || model.branchBusy).padding(.top, 12)
                if model.sideOpening { ChatInspectorLoading(text: "Opening…").padding(10) }
                if !model.sideNotice.isEmpty { Text(model.sideNotice).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).multilineTextAlignment(.center).padding(12) }
                Spacer()
            }
        }
    }
    private func sideSendButton(_ icon: String, label: String) -> some View {
        Button { model.sendSide() } label: { Image(systemName: icon).frame(width: 24, height: 24).foregroundStyle(route?.accent ?? .primary) }
            .buttonStyle(.plain).disabled(!model.canSendSide).accessibilityLabel(label)
    }
}

private struct InspectorTranscript: View {
    @ObservedObject var model: ChatModel
    var entries: [ChatEntry]
    var busy: Bool
    var workspace: String?
    var userTitle = "You"
    @State private var expanded = Set<String>()
    @State private var nearBottom = true
    var body: some View {
      GeometryReader { outer in
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 15) {
                    ForEach(entries) { entry in
                        switch entry.kind {
                        case "user": UserRow(entry: entry, title: userTitle)
                        case "assistant":
                            let route = model.models.first { $0.route == entry.route }
                            let streaming = busy && entries.last?.id == entry.id
                            if streaming || !ChatReplySources.isBlank(entry.text) {
                                VStack(alignment: .leading, spacing: 6) {
                                    ChatSpeakerHeader(member: entry.memberName, label: route?.label ?? entry.route, presentation: route?.presentation,
                                                      accent: route?.accent ?? .secondary, live: streaming)
                                    AssistantRow(entry: entry, accent: route?.accent ?? .secondary, streaming: streaming)
                                }
                            }
                        case "tool": ToolRow(entry: entry, accent: model.accent(for: entry.route), expanded: Binding(get: { expanded.contains(entry.id) }, set: { yes in
                            if yes { expanded.insert(entry.id) } else { expanded.remove(entry.id) }
                        }), workspace: workspace, live: busy && entry.detail == "Running…")
                        default:
                            if ChatNotice.style(entry.text) != .hidden { NoticeRow(entry: entry) }
                        }
                    }
                    Color.clear.frame(height: 1).id("inspector-bottom")
                }.padding(14).background(GeometryReader { inner in
                    Color.clear.preference(key: InspectorBottomKey.self, value: inner.frame(in: .named("inspector-transcript")).maxY)
                })
            }.coordinateSpace(name: "inspector-transcript")
                .environment(\.chatWorkspace, workspace)
                .onPreferenceChange(InspectorBottomKey.self) { y in nearBottom = y - outer.size.height < 100 }
                .onChange(of: entries.count) { _, _ in if nearBottom || entries.last?.kind == "user" { proxy.scrollTo("inspector-bottom", anchor: .bottom) } }
                .onChange(of: entries.last?.text.count) { _, _ in if nearBottom { proxy.scrollTo("inspector-bottom", anchor: .bottom) } }
                .onChange(of: entries.first?.id) { _, _ in proxy.scrollTo("inspector-bottom", anchor: .bottom) }
                .onAppear { proxy.scrollTo("inspector-bottom", anchor: .bottom) }
        }
        }.frame(maxHeight: .infinity)
    }
}

private struct InspectorBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Parallel activity lives with its originating tool call. These quiet links
/// reuse the existing inspector; they never create another composer or tab.
/// They sit in the transcript column, so they follow its reading zoom.
struct ChatParallelLanes: View {
    @ObservedObject var model: ChatModel
    var agentIDs: [String]
    /// Once every helper has finished cleanly the lanes fold to one line;
    /// a failure or a helper still working keeps them open.
    @State private var expanded = false
    @Environment(\.chatTextStyle) private var textStyle
    private var agents: [ChatAgent] {
        agentIDs.compactMap { id in model.agents.first { $0.id == id } }
    }
    private var settled: Bool {
        let agents = agents
        return !agents.isEmpty && agents.allSatisfy { $0.status == "ready" }
    }
    var body: some View {
        if settled && !expanded {
            summary
        } else {
            VStack(alignment: .leading, spacing: textStyle.scaled(4)) {
                if settled { summary }
                lanes
            }
        }
    }
    private var summary: some View {
        let count = agents.count
        let label = count == 1 ? "1 helper finished" : "\(count) helpers finished"
        return Button { expanded.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "checkmark").font(textStyle.system(10, weight: .semibold))
                Text(label).font(textStyle.system(11.5))
                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(textStyle.system(8.5, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(Semantic.secondaryInk).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(agents.map(\.label).joined(separator: ", "))
        .accessibilityLabel(label)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
    private var lanes: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: textStyle.scaled(180)), alignment: .topLeading)], alignment: .leading,
                  spacing: textStyle.scaled(9)) {
            ForEach(agents) { agent in lane(agent) }
        }
    }
    private func lane(_ agent: ChatAgent) -> some View {
        let route = model.models.first { $0.route == agent.route && $0.account == agent.account }
        return Button {
            model.inspectedAgentID = agent.id; model.showInspector(.agents)
        } label: {
            VStack(alignment: .leading, spacing: textStyle.scaled(3)) {
                HStack(spacing: 5) {
                    ChatProviderIcon(presentation: route?.presentation, size: textStyle.scaled(13))
                    Text(agent.label).font(textStyle.system(11.5, weight: .semibold)).foregroundStyle(Semantic.ink).lineLimit(1)
                    Spacer(minLength: 0)
                    activity(agent, accent: route?.accent ?? Semantic.secondaryInk)
                }
                Text(agent.task).font(textStyle.system(11.5)).lineLimit(2).foregroundStyle(Semantic.secondaryInk)
            }
            .padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).help(agent.task + " · " + agent.status + " · Read only")
            .accessibilityLabel(agent.label + ": " + agent.task + ", " + agent.status)
    }
    @ViewBuilder private func activity(_ agent: ChatAgent, accent: Color) -> some View {
        if agent.busy { ChatSharedSpinner(accent: accent, size: 10).accessibilityHidden(true) }
        else { Image(systemName: agent.status == "ready" ? "checkmark" : "exclamationmark.circle").font(.system(size: 10)).foregroundStyle(.secondary) }
    }
}

/// Commands agents left running between turns. The worker owns the processes
/// and publishes snapshots; this pane only asks it to refresh, stop or clear.
private struct ChatProcessesPane: View {
    @ObservedObject var model: ChatModel
    @State private var expanded = Set<String>()
    private var running: [ChatProcess] { model.processes.filter(\.running) }
    private var finished: [ChatProcess] { model.processes.filter { !$0.running } }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(model.processes.isEmpty ? "Background Processes" : "\(running.count) running · \(finished.count) finished")
                    .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
                Spacer()
                Button { model.clearFinishedProcesses() } label: { Image(systemName: "trash").font(.system(size: 11)) }
                    .buttonStyle(.plain).disabled(finished.isEmpty || !model.connected)
                    .help("Clear finished processes").accessibilityLabel("Clear finished processes")
                Button { model.refreshProcesses(userInitiated: true) } label: { Image(systemName: "arrow.clockwise").font(.system(size: 11)) }
                    .buttonStyle(.plain).disabled(!model.connected).help("Refresh processes").accessibilityLabel("Refresh background processes")
            }.foregroundStyle(Semantic.secondaryInk).padding(.horizontal, 14).padding(.vertical, 10)
            if !model.processesNotice.isEmpty {
                Text(model.processesNotice).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).lineLimit(3)
                    .padding(.horizontal, 14).padding(.bottom, 8)
            }
            if model.processes.isEmpty {
                ChatInspectorEmpty(icon: "terminal", text: "No background processes.",
                                   detail: "When an agent starts a server, watcher or long job in the background, it appears here.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(running) { row($0) }
                        if !finished.isEmpty {
                            Text("Finished").font(.system(size: 11, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                                .padding(.top, running.isEmpty ? 0 : 8).accessibilityAddTraits(.isHeader)
                        }
                        ForEach(finished) { row($0) }
                    }.padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 14)
                }
            }
            Text("Background processes keep running between turns. They stop when you stop them here, delete this chat or quit Provider Hub.")
                .font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).fixedSize(horizontal: false, vertical: true).padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: model.selectedID) { expanded = []; model.refreshProcesses() }
        // Poll only while something is alive; the task is cancelled when the
        // pane disappears, the chat changes or the last process finishes.
        .task(id: "\(model.selectedID ?? "")|\(model.runningProcessCount > 0)") {
            guard model.runningProcessCount > 0 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { break }
                model.refreshProcesses()
            }
        }
    }
    private func route(_ process: ChatProcess) -> ChatRoute? {
        if let account = process.account, let match = model.models.first(where: { $0.route == process.route && $0.account == account }) { return match }
        return model.models.first { $0.route == process.route }
    }
    private func row(_ process: ChatProcess) -> some View {
        let route = route(process)
        let owner = process.owner.isEmpty ? route?.label ?? "Agent" : process.owner
        return ChatSharedProcessRow(owner: owner, command: process.command, canStop: process.status == "running", stopDisabled: !model.connected,
            fill: Semantic.cardFill, rim: Semantic.hairline,
            expanded: Binding(get: { expanded.contains(process.id) }, set: { value in
                if value { expanded.insert(process.id) } else { expanded.remove(process.id) }
            }), stop: { model.stopProcess(process.id) }, mark: { ChatProviderIcon(presentation: route?.presentation, size: 16) },
            status: { status(process) }, detail: { detail(process) })
    }
    /// Running wears a green dot and its clock; a failure wears the red triangle and its exit code.
    @ViewBuilder private func status(_ process: ChatProcess) -> some View {
        switch process.status {
        case "running":
            TimelineView(.periodic(from: .now, by: 1)) { context in
                ChatSharedStatusChip(label: process.statusText(now: context.date), mark: .dot, tone: ChatSharedPatchText.added, quiet: true,
                                     ink: Semantic.ink, secondary: Semantic.secondaryInk)
            }
        case "stopping":
            ChatSharedStatusChip(label: process.statusText(), mark: .spinner, ink: Semantic.ink, secondary: Semantic.secondaryInk)
        default:
            ChatSharedStatusChip(label: process.statusText(), mark: process.failed ? .warning : .none,
                                 tone: process.failed ? Semantic.contextCritical : nil, ink: Semantic.ink, secondary: Semantic.secondaryInk)
                .help(stoppedHelp(process))
        }
    }
    private func stoppedHelp(_ process: ChatProcess) -> String {
        switch process.stoppedBy {
        case "user": "Stopped by you"
        case "agent": "Stopped by agent"
        case "chat": "Stopped with the chat"
        default: process.code.map { "Exit status \($0)" } ?? process.statusText()
        }
    }
    private func detail(_ process: ChatProcess) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PID \(process.pid) · " + (process.workspace as NSString).abbreviatingWithTildeInPath)
                .font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.middle).help(process.workspace)
            if process.truncated { Text("Earlier output not shown.").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk) }
            // A code well in the window's own appearance, one step inside the card's corner.
            ScrollView {
                Text(process.output.isEmpty ? (process.running ? "(no output yet)" : "(no output)") : process.output)
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(process.output.isEmpty ? Semantic.secondaryInk : Semantic.ink)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.defaultScrollAnchor(.bottom)
                .frame(minHeight: 44, maxHeight: 220)
                .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.cardFill))
                .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).strokeBorder(Semantic.hairline, lineWidth: 0.5))
                .accessibilityLabel("Output")
        }
    }
}
