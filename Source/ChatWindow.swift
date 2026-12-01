import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Provider Hub's Chat window. One quiet glass surface over ChatModel: a
// collapsible rail of saved chats, a header that names the chat, its working
// folder and branch, and a transcript that is the only main scroll. Under the
// transcript, on its reading column, sit the live activity line, the cards
// that wait on the user (a pending question, an approval) and a composer that
// carries the model, reasoning effort and approval mode and sends on Return.
//
// Colour comes from the Python branding records through ChatRoute.presentation
// and ChatModel.accent(for:); nothing here keeps a provider colour table. A
// known provider tints the model dot and the status
// spinner; an unknown provider keeps the neutral fallback those APIs return.

private typealias Semantic = HubTheme.Semantic

/// True while the workspace heads each pane with its chat's title (a split,
/// or one pane maximised), so the chat header does not say it twice.
private struct ChatPaneTitledKey: EnvironmentKey { static let defaultValue = false }
/// Where a transcript reports the room a legacy scroller takes beside its
/// rows, so what is docked under it stays on the same column as the text.
private struct ChatScrollerInsetKey: EnvironmentKey { static let defaultValue = Binding.constant(CGFloat(0)) }
private extension EnvironmentValues {
    var chatPaneTitled: Bool {
        get { self[ChatPaneTitledKey.self] }
        set { self[ChatPaneTitledKey.self] = newValue }
    }
    var chatScrollerInset: Binding<CGFloat> {
        get { self[ChatScrollerInsetKey.self] }
        set { self[ChatScrollerInsetKey.self] = newValue }
    }
}

struct ChatWindow: View {
    @ObservedObject var model: ChatModel
    @AppStorage("chatRailVisible") private var railPreferred = true
    @AppStorage("chatRailWidth") private var railWidth = Double(ChatPaneSizing.railDefault)
    @AppStorage("chatInspectorWidth") private var inspectorWidth = 0.0
    @AppStorage(HubTheme.WindowStyle.defaultsKey) private var windowStyle = HubTheme.WindowStyle.Mode.glass
    @AppStorage("chatMonospacedText") private var monospacedText = false
    @AppStorage("chatFontChoice") private var fontChoice = ""
    @AppStorage("chatCustomFontName") private var customFontName = ""
    @AppStorage("chatTextSize") private var textSize = 13.0
    @AppStorage(ChatZoom.defaultsKey) private var zoom = 1.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropTargeted = false
    @State private var editingTeam = false
    @State private var railSearchRequest: UUID?
    @StateObject private var workspace = ChatWorkspaceController()
    @StateObject private var browser = ChatBrowserStore(storageRoot: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.object(forInfoDictionaryKey: "BridgeStateName") as? String ?? "Provider Hub", isDirectory: true)
        .appendingPathComponent("browser", isDirectory: true))
    @Environment(\.hubWindow) private var hubWindow

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            if !model.connectionError.isEmpty {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(model.connectionError).font(.caption).textSelection(.enabled)
                        .lineLimit(5).frame(maxWidth: .infinity, alignment: .leading)
                        .help(model.connectionError)
                    Button("Retry connection") { Task { await model.start() } }
                }
                .padding(12)
                .background(Semantic.selection)
            }
            GeometryReader { proxy in
                let panes = ChatPaneSizing.layout(window: proxy.size.width, railPreferred: railPreferred,
                    inspectorVisible: model.inspectorVisible, rail: railWidth, inspector: inspectorWidth)
                HStack(spacing: 0) {
                    if panes.rail > 0 {
                        VStack(spacing: 0) {
                            // The window's Providers | Code switch heads the rail,
                            // where the Providers half keeps it too.
                            if let hubWindow { HubModeSwitchBand(tabs: hubWindow.tabs) }
                            ChatWorkspaceRail(model: model)
                        }
                        .hubGlassPane(.sidebar).frame(width: panes.rail)
                            .environment(\.chatPaneOpener, ChatPaneOpener(openChats: workspace.chatIDs, split: workspace.layout.panes.count > 1) { chat, below in
                                workspace.open(chat: chat, edge: below ? .bottom : .right, model: model)
                            })
                        ChatPaneDivider(label: "Workspace rail width", width: panes.rail, direction: 1,
                            resize: { railWidth = Double(ChatPaneSizing.clamp($0, 150, 360)) },
                            reset: { railWidth = Double(ChatPaneSizing.railDefault) })
                    }
                    VStack(spacing: 0) {
                        // Without the rail the switch keeps its place in a band
                        // over the panes, so it never leaves the window.
                        if panes.rail == 0, let hubWindow { HubModeSwitchBand(tabs: hubWindow.tabs) }
                        ChatWorkspaceContent(model: model, workspace: workspace, browser: browser,
                                             railVisible: panes.rail > 0, railAvailable: panes.railAvailable) { railPreferred.toggle() }
                            .environment(\.chatPaneTitled, workspace.layout.panes.count > 1 || workspace.focusedOnly)
                    }
                    if model.inspectorVisible {
                        ChatPaneDivider(label: "Inspector width", width: panes.inspector, direction: -1,
                            resize: { inspectorWidth = Double(ChatPaneSizing.clamp($0, ChatPaneSizing.inspectorMinimum,
                                ChatPaneSizing.inspectorMaximum(proxy.size.width))) },
                            reset: { inspectorWidth = 0 })
                        ChatInspector(model: model, browserStore: browser,
                                      browserInPane: model.selectedID.flatMap { workspace.browserPane(for: $0) } != nil,
                                      openTeamEditor: { editingTeam = true })
                            .hubGlassPane(.inspector)
                            .frame(width: panes.inspector)
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: railPreferred)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.inspectorVisible)
            }
            // A launch or gateway notice from the title row shows here, so
            // starting Claude or Codex mid-thread never switches to Providers.
            .overlay(alignment: .top) { if let hubWindow { HubNoticeOverlay(model: hubWindow.hub) } }
        }
        .frame(minWidth: 720, minHeight: 500)
        .environment(\.chatSearchRequest, railSearchRequest)
        .background {
            Button("Search all threads") { railPreferred = true; railSearchRequest = UUID() }
                .keyboardShortcut("f", modifiers: [.command, .shift]).frame(width: 0, height: 0).opacity(0)
        }
        .environment(\.hubSurfaceStyle, windowStyle)
        .environment(\.chatTextStyle, ChatTextStyle(size: textSize,
            selection: ChatFonts.selection(fontChoice, legacyMonospaced: monospacedText), customName: customFontName,
            zoom: ChatZoom.clamp(zoom)))
        .chatHues()
        .background {
            if windowStyle == .glass { VibrancyBackground().overlay(Semantic.glassScrim).ignoresSafeArea() }
            else { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
        }
        // Own the hidden title-bar band, as CompactShell does, so the masthead
        // shares the traffic-light row rather than sitting beneath it.
        .ignoresSafeArea()
        // Keep the editor owned by the window, not the inspector's selected
        // tab: browser activity may reveal that tab while the draft is open.
        .sheet(isPresented: $editingTeam) { ChatTeamEditor(model: model) }
        .onChange(of: model.selectedID) { _, _ in editingTeam = false }
        // Chat's own settings menu also switches Glass/Solid, which the
        // window, not this view, has to apply.
        .onChange(of: windowStyle) { _, _ in (NSApp.delegate as? AppDelegate)?.applyWindowStyle() }
        .dropDestination(for: URL.self, action: { urls, _ in acceptFolder(urls) }, isTargeted: { dropTargeted = $0 })
        .overlay { if dropTargeted { dropHint } }
        .onAppear {
            if !model.chats.isEmpty { workspace.reconcile(model) }
            model.nativeActionHandler = { event in
                guard model.browserUseEnabled, let request = event["id"] as? String, let chat = event["chat"] as? String,
                      model.chats.contains(where: { $0.id == chat }), let tool = event["tool"] as? String,
                      let arguments = event["arguments"] as? [String: Any] else {
                    return ChatBrowserResult.failure("Browser unavailable", "Browser Use is disabled or its chat is unavailable.")
                }
                if ["browser_open", "browser_new", "browser_navigate"].contains(tool),
                   model.selectedID == chat, workspace.browserPane(for: chat) == nil {
                    model.showInspector(.browser)
                }
                return await browser.perform(chatID: chat, requestID: request, tool: tool, arguments: arguments)
            }
            model.nativeCancelHandler = { request, chat in browser.cancel(chatID: chat, requestID: request) }
        }
    }

    /// The gateway and the Claude and Codex launchers ride along from the
    /// Providers half; a notice they leave shows over Code's own content.
    private var titleBar: some View {
        HubTitleRow {
            if let hubWindow { HubQuickControls(model: hubWindow.hub, attention: hubWindow.attention) }
        }
    }

    private var dropHint: some View {
        RoundedRectangle(cornerRadius: HubTheme.Radius.panel)
            .stroke(model.activeAccent.opacity(0.7), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            .padding(10)
            .overlay {
                Text(model.busy || model.branchBusy ? "Drop files to attach" : "Drop files to attach, or a folder to change workspace")
                    .font(HubTheme.Typography.rowTitle).foregroundStyle(Semantic.ink)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .hubCard(cornerRadius: HubTheme.Radius.row, accent: model.activeAccent)
            }
            .allowsHitTesting(false)
    }

    /// A folder changes the workspace, which waits for the turn to end; files
    /// attach to the draft at any time, as the + button does, so a dropped
    /// screenshot can ride along with an update mid-turn.
    private func acceptFolder(_ urls: [URL]) -> Bool {
        guard model.connected else { return false }
        var isDirectory: ObjCBool = false
        for url in urls where FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue {
                guard !model.busy, !model.branchBusy else { model.notice = "Finish or stop the turn before changing folder."; return false }
                model.setFolder(url.path); return true
            }
        }
        guard model.selectedID != nil else { return false }
        model.addAttachments(urls)
        return !urls.isEmpty
    }
}

// MARK: - Helpers over the parent's model

extension ChatModel {
    func route(named route: String) -> ChatRoute? { models.first { $0.route == route } }
    /// Only a provider with branding metadata may colour the transcript.
    fileprivate func isKnownRoute(_ route: String) -> Bool { self.route(named: route)?.presentation != nil }
    func label(for route: String) -> String { self.route(named: route)?.label ?? route }
    fileprivate func providerTitle(_ route: ChatRoute) -> String { route.presentation?.displayProvider ?? route.provider }
    fileprivate func hasSeveralAccounts(_ provider: String) -> Bool {
        Set(models.filter { $0.provider == provider }.map(\.account)).count > 1
    }
}

private func shortPath(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
private func folderName(_ path: String) -> String {
    let name = (path as NSString).lastPathComponent
    return name.isEmpty ? shortPath(path) : name
}
private func tokenCount(_ value: Int) -> String {
    if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
    if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
    return String(value)
}

/// The wash a quiet control takes under the pointer: nothing at rest, the
/// hover surface on a short fade, and nothing while it is disabled.
private struct ChatHoverFill: ViewModifier {
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                .fill(hovering && enabled ? Semantic.raisedSurface : .clear))
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
    }
}

struct ChatProviderIcon: View {
    var presentation: ProviderPresentation?
    var size: CGFloat = 14
    @ViewBuilder var body: some View {
        if let presentation { ProviderMark(presentation: presentation, size: size) }
        else { Image(systemName: "sparkle").font(.system(size: size - 2)).foregroundStyle(.secondary).frame(width: size, height: size) }
    }
}

// MARK: - Pane

struct ChatPane: View {
    @ObservedObject var model: ChatModel
    var railVisible: Bool
    var railAvailable: Bool
    var compactHeader: Bool
    var toggleRail: () -> Void
    @Environment(\.chatTextStyle) private var textStyle
    /// What the transcript last reported through `chatScrollerInset`.
    @State private var scrollerInset: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            ChatHeader(model: model, railVisible: railVisible, railAvailable: railAvailable, compact: compactHeader, toggleRail: toggleRail)
            Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width)
            // One sheet of paper from the header rule to the window's bottom
            // edge: the live strip and the composer sit on the transcript
            // rather than on a band of glass under a hard edge.
            VStack(spacing: 0) {
                if model.selectedID == nil {
                    ChatWelcome(model: model, open: { model.select($0) }, newChat: { model.newChat() })
                } else {
                    ChatTranscript(model: model).environment(\.chatScrollerInset, $scrollerInset)
                }
                // Docked under the transcript, on its reading column: the
                // live line reads as the transcript's last row, and the cards
                // that wait on the user sit against the composer.
                VStack(spacing: 0) {
                    if model.selectedID != nil {
                        ChatActivityStrip(model: model)
                        // The pinned stack owns the pending questions: one
                        // card at a time. The identity wrapper keeps its
                        // queue memory inside one chat, so a chat switch
                        // starts the queue afresh.
                        ChatPinnedQuestions(model: model)
                            .id(model.stateChatID)
                    }
                    if let approval = model.approval { ChatApprovalCard(model: model, approval: approval) }
                    ChatComposer(model: model)
                }
                .frame(maxWidth: textStyle.scaled(760)).frame(maxWidth: .infinity)
                .padding(.horizontal, 20).padding(.trailing, model.selectedID == nil ? 0 : scrollerInset)
                .padding(.bottom, 12)
            }
            .hubGlassPane(.transcript)
        }
    }
}

// MARK: - Header

/// The chat's name, then where it works (folder and branch) as quiet menus,
/// with what it has used on the right. The model belongs to the composer.
/// A narrow pane, or a Team with its row of member rings, moves the folder,
/// branch and Git summary to a second row.
private struct ChatHeader: View {
    @ObservedObject var model: ChatModel
    var railVisible: Bool
    var railAvailable: Bool
    var compact: Bool
    var toggleRail: () -> Void
    @State private var showingChats = false
    @Environment(\.chatSearchRequest) private var searchRequest
    @Environment(\.chatPaneTitled) private var paneTitled
    private var workspaceOnSecondRow: Bool { compact || model.team?.enabled == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: HubTheme.Spacing.sm) {
                railButton
                // The rail has its own New chat row; without the rail this is the way in.
                if !railVisible { newChatButton }
                if model.selectedID != nil {
                    if !paneTitled { title }
                    if !workspaceOnSecondRow { workspaceMenus.padding(.leading, 4) }
                }
                Spacer(minLength: 4)
                if model.selectedID != nil, !workspaceOnSecondRow { gitSummary }
                usage
                connection
                ChatZoomControl()
                inspectorButton
            }
            if workspaceOnSecondRow, model.selectedID != nil {
                HStack(spacing: 9) {
                    workspaceMenus
                    Spacer(minLength: 0)
                    gitSummary
                }.padding(.leading, 4)
            }
        }
        .padding(.horizontal, HubTheme.Spacing.md).padding(.vertical, 7)
        // ⌘N stays with the header whether or not its button shows.
        .background {
            Button("New chat") { model.newChat() }.disabled(!model.connected)
                .keyboardShortcut(model.hasPaneFocus ? KeyboardShortcut("n", modifiers: .command) : nil)
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }

    private var title: some View {
        let title = model.selected?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Text(title.isEmpty ? "New chat" : title)
            .font(.system(size: 13, weight: .semibold)).foregroundStyle(Semantic.ink)
            .lineLimit(1).truncationMode(.tail)
            .help(title).accessibilityAddTraits(.isHeader)
    }

    private var workspaceMenus: some View {
        HStack(spacing: 9) {
            folderMenu
            ChatBranchChip(model: model)
        }
        .layoutPriority(1)
    }

    private var gitSummary: some View {
        ChatGitIndicator(model: model).contentShape(Rectangle())
            .layoutPriority(1)
            .onTapGesture { model.showInspector(.changes) }
            .accessibilityAction(named: Text("Inspect file changes")) { model.showInspector(.changes) }
    }

    private var inspectorButton: some View {
        Button { model.inspectorVisible.toggle() } label: {
            Image(systemName: "sidebar.right").font(.system(size: 13))
                .foregroundStyle(model.inspectorVisible ? Semantic.ink : Semantic.secondaryInk)
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }.buttonStyle(.plain).keyboardShortcut(model.hasPaneFocus ? KeyboardShortcut("i", modifiers: [.command, .control]) : nil)
            .accessibilityLabel(model.inspectorVisible ? "Hide inspector" : "Show inspector")
            .help("Inspector (⌃⌘I)")
    }

    private var railButton: some View {
        Button {
            if railAvailable { toggleRail() } else { showingChats.toggle() }
        } label: {
            Image(systemName: "sidebar.left").font(.system(size: 13)).foregroundStyle(Semantic.secondaryInk)
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(model.hasPaneFocus ? KeyboardShortcut("s", modifiers: [.command, .control]) : nil)
        .accessibilityLabel(railVisible ? "Hide saved chats" : "Show saved chats")
        .help(railVisible ? "Hide saved chats (⌃⌘S)" : "Show saved chats (⌃⌘S)")
        .popover(isPresented: $showingChats, arrowEdge: .bottom) {
            ChatWorkspaceRail(model: model.rootModel).frame(width: 260, height: 420)
        }
        .onChange(of: model.selectedID) { _, _ in showingChats = false }
        .onChange(of: searchRequest) { _, request in
            if request != nil && !railAvailable && model.hasPaneFocus { showingChats = true }
        }
    }

    private var newChatButton: some View {
        Button { model.newChat() } label: {
            Image(systemName: "square.and.pencil").font(.system(size: 13)).foregroundStyle(Semantic.secondaryInk)
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!model.connected)
        .accessibilityLabel("New chat").help("New chat (⌘N)")
    }

    private var folderMenu: some View {
        let path = model.selected?.workspace ?? ""
        return Menu {
            Button("Choose Folder…") { model.chooseFolder() }
            if !model.recentFolders.isEmpty {
                Divider()
                ForEach(model.recentFolders, id: \.self) { folder in
                    Button { model.setFolder(folder) } label: {
                        if folder == path { Label(shortPath(folder), systemImage: "checkmark") } else { Text(shortPath(folder)) }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "folder").font(.system(size: 11))
                Text(path.isEmpty ? "Choose folder" : folderName(path)).font(HubTheme.Typography.detail)
                    .lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 8))
            }
            .foregroundStyle(Semantic.secondaryInk).contentShape(Rectangle())
        }
        // Plain, so the label stays the quiet secondary the branch beside it
        // is (a borderless menu draws it in full ink), and as wide as its
        // name up to a point: a fixed slot left a gap before the branch.
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .frame(maxWidth: 170, alignment: .leading).fixedSize()
        .disabled(model.busy || model.branchBusy)
        .accessibilityLabel("Working folder")
        .help(path.isEmpty ? "Choose the folder tools work in" : shortPath(path) + " — drop a folder here to change it")
    }

    @ViewBuilder private var usage: some View {
        if let team = model.team, team.enabled, model.busy || team.status == "working" {
            // Every member's own window while the Team works; they are never
            // added together. The parent's returns once the Team stops.
            ViewThatFits(in: .horizontal) {
                teamContext(team, named: true)
                teamContext(team, named: false)
            }
        } else if let used = model.tokenUsage {
            let readout = model.contextLimit.map { tokenCount(used) + " / " + tokenCount($0) } ?? tokenCount(used) + " tokens"
            HStack(spacing: 6) {
                if let limit = model.contextLimit, limit > 0 {
                    ChatContextRing(used: used, limit: limit, accent: model.activeAccent)
                }
                Text(readout).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Semantic.secondaryInk)
            }
            .help(model.contextLimit.map { "\(Int((ChatContextRing.fraction(used: used, limit: $0) * 100).rounded()))% of context used in this chat" }
                  ?? "Context used in this chat")
            .accessibilityElement(children: .combine).accessibilityLabel("Context used: " + readout)
        }
    }

    private func teamContext(_ team: ChatTeamSnapshot, named: Bool) -> some View {
        HStack(spacing: 10) {
            ForEach(team.members) { member in
                memberContext(member, active: member.status == "working" || member.id == team.activeMemberID,
                              named: named, counted: named && (!compact || team.members.count < 4),
                              capped: compact && team.members.count > 3)
            }
        }
    }

    /// A ring and name per member; the token count drops out on a narrow
    /// header with a larger Team. On a compact header with four or five
    /// members the names also yield and truncate to keep every ring visible;
    /// both remain in the tooltip and accessibility label.
    private func memberContext(_ member: ChatTeamMember, active: Bool, named: Bool, counted: Bool, capped: Bool) -> some View {
        let accent = model.accent(for: member.route)
        let readout = member.usage.map { tokenCount($0) + (member.context.map { " / " + tokenCount($0) } ?? "") } ?? "not started"
        return ChatSharedMemberChip(name: member.name, model: member.label, used: member.usage, limit: member.context,
            active: active, named: named, counted: counted, capped: capped,
            accent: accent, ink: Semantic.ink, secondary: Semantic.secondaryInk) {
                ChatProviderIcon(presentation: model.models.first(where: { $0.id == member.choice })?.presentation, size: 13)
        }
        .lineLimit(1)
        .help(member.name + " · " + readout + (active ? " · working" : "") + ". Each member has its own context window.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(member.name + " context " + readout + (active ? ", working" : ""))
    }

    @ViewBuilder private var connection: some View {
        if !model.connected {
            HStack(spacing: 5) {
                if model.connectionError.isEmpty {
                    ProgressView().controlSize(.mini)
                    Text("Connecting").font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
                } else {
                    Button("Retry connection") { Task { await model.start() } }
                        .help(model.connectionError)
                }
            }
        }
    }
}

/// The reading zoom for transcript and composer text, in the header only
/// while it is away from 100%: a chip such as "115%" that resets on a click
/// and shows − and + under the pointer. The View menu offers the same steps
/// as ⌘+, ⌘− and ⌘0 at any zoom.
private struct ChatZoomControl: View {
    @AppStorage(ChatZoom.defaultsKey) private var zoom = 1.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let current = ChatZoom.clamp(zoom)
        if current != 1 {
            HStack(spacing: 0) {
                if hovering {
                    step("minus", label: "Zoom out", help: "Smaller text (⌘−)", enabled: current > ChatZoom.steps[0]) { zoom = ChatZoom.smaller(zoom) }
                }
                Button { zoom = 1 } label: {
                    Text(ChatZoom.percent(current)).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Semantic.ink)
                        .padding(.horizontal, hovering ? 0 : 8).frame(minWidth: 34).frame(height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Text zoom · click for actual size (⌘0)")
                .accessibilityLabel("Text zoom \(ChatZoom.percent(current))").accessibilityHint("Resets to 100%")
                .accessibilityAdjustableAction { direction in
                    zoom = direction == .increment ? ChatZoom.larger(zoom) : ChatZoom.smaller(zoom)
                }
                if hovering {
                    step("plus", label: "Zoom in", help: "Larger text (⌘+)", enabled: current < ChatZoom.steps[ChatZoom.steps.count - 1]) { zoom = ChatZoom.larger(zoom) }
                }
            }
            .background(Capsule().fill(Semantic.raisedSurface))
            .fixedSize()
            .onHover { hovering = $0 }
            // Back at 100% the chip goes while the pointer is still on it.
            .onDisappear { hovering = false }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        }
    }

    private func step(_ icon: String, label: String, help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 9, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.35)
        .help(help).accessibilityLabel(label)
    }
}

// MARK: - Empty states

/// No chat is open here: the newest chats to reopen, and a way to start one
/// that says what it would use. The pane with no chats at all shows it over
/// its composer; the split workspace can show it in an empty pane, where
/// `open` puts the chat in that pane and a chat dragged from the sidebar
/// lands as before.
struct ChatWelcome: View {
    @ObservedObject var model: ChatModel
    /// Opens a saved chat here.
    var open: (String) -> Void
    /// Starts a chat here.
    var newChat: () -> Void
    /// Shows the selected chat's browser here, where the workspace offers one.
    var openBrowser: (() -> Void)? = nil

    private var recents: [ChatSummary] {
        Array(model.chats.sorted { $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated }.prefix(5))
    }

    var body: some View {
        let recents = recents
        VStack(spacing: 0) {
            Text(recents.isEmpty ? "Start a chat" : "Open a chat")
                .font(.system(size: 17, weight: .semibold)).foregroundStyle(Semantic.ink)
            Text(invitation(recents.isEmpty)).font(.system(size: 12.5)).foregroundStyle(Semantic.secondaryInk)
                .multilineTextAlignment(.center).padding(.top, 6)
            if !recents.isEmpty {
                VStack(spacing: 2) { ForEach(recents) { row($0) } }.padding(.top, 18)
            }
            HStack(spacing: 8) {
                Button("New chat", action: newChat).buttonStyle(ChatButtonStyle(primary: true))
                    .disabled(!model.connected || model.models.isEmpty)
                if let openBrowser { Button("Browser", action: openBrowser).buttonStyle(ChatButtonStyle()) }
            }
            .padding(.top, 18)
            // What New chat would use, as ChatModel.newChat chooses it.
            if let route = model.selectedRoute ?? model.models.first {
                HStack(spacing: 12) {
                    HStack(spacing: 5) { ChatProviderIcon(presentation: route.presentation, size: 13); Text(route.label) }
                    Label(folderName(model.selected?.workspace ?? model.recentFolders.first ?? NSHomeDirectory()), systemImage: "folder")
                    // With no chat selected this sets the folder the next one starts in.
                    if model.selectedID == nil {
                        Button("Choose Folder…") { model.chooseFolder() }.buttonStyle(.plain).underline()
                            .disabled(model.busy || model.branchBusy || !model.connected)
                    }
                }
                .font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
                .padding(.top, 10)
            }
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(HubTheme.Spacing.xl)
    }

    private func invitation(_ empty: Bool) -> String {
        if !model.connected { return model.connectionError.isEmpty ? "Connecting to the chat runtime…" : "Chat is disconnected." }
        if model.models.isEmpty { return "Configure a provider and refresh its models in Provider Hub, then come back here." }
        return empty ? "A new chat uses the model and folder below. Both can be changed once it is open."
                     : "Choose a chat or drag one from the sidebar."
    }

    private func row(_ chat: ChatSummary) -> some View {
        let route = model.models.first { $0.route == chat.route && $0.account == chat.account }
        // The age as the rail writes it.
        let age = ChatRailTime.short(chat.updated) ?? ""
        return Button { open(chat.id) } label: {
            HStack(spacing: 9) {
                ChatProviderIcon(presentation: route?.presentation, size: 15)
                Text(chat.title).font(.system(size: 13)).foregroundStyle(Semantic.ink).truncationMode(.tail)
                Spacer(minLength: 12)
                Text(folderName(chat.workspace) + (age.isEmpty ? "" : " · " + age))
                    .font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk).layoutPriority(1)
            }
            .lineLimit(1).padding(.horizontal, 10).frame(height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill()).disabled(!model.connected)
        .accessibilityLabel(chat.title + ", " + folderName(chat.workspace) + (age.isEmpty ? "" : ", " + age))
    }
}

/// A chat is open but has no turns yet. The transcript centres it in the
/// room above the composer; it scales with the reading zoom like the rows
/// that will replace it.
private struct ChatInvitation: View {
    @ObservedObject var model: ChatModel
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        VStack(spacing: textStyle.scaled(6)) {
            ChatProviderIcon(presentation: model.selectedRoute?.presentation, size: textStyle.scaled(28))
                .padding(.bottom, textStyle.scaled(8))
            Text(headline).font(textStyle.system(17, weight: .semibold)).foregroundStyle(Semantic.ink)
            Text("Tools run inside that folder and ask before changing files. Changing the model, account or folder starts a fresh context; the transcript stays.")
                .font(textStyle.system(12.5)).foregroundStyle(Semantic.secondaryInk)
        }
        .multilineTextAlignment(.center).frame(maxWidth: textStyle.scaled(420))
        .padding(.horizontal, 20)
    }

    private var headline: String {
        let folder = model.selected.map { folderName($0.workspace) } ?? "a folder"
        guard let route = model.selectedRoute else { return "Choose a model to start." }
        return "Message \(route.label) about \(folder)."
    }
}

// MARK: - Transcript

/// Find in transcript. The typed text lives here rather than on the
/// transcript, so a keystroke redraws this bar instead of the whole eager
/// transcript. A search waits for typing to pause and needs two characters
/// unless Return asks for it; it scans a snapshot off the main thread, and
/// only a changed query jumps.
@MainActor
private struct ChatTranscriptFindBar: View {
    let model: ChatModel
    /// New rows refresh the matches without moving the reader.
    let entryCount: Int
    let focusRequest: Int
    let jump: (String) -> Void
    let close: () -> Void
    @State private var text = ""
    @State private var matches: [String] = []
    @State private var index = 0
    @State private var searchedQuery = ""
    @FocusState private var focused: Bool
    private static let minimumLength = 2

    private struct Key: Equatable { var query: String; var entryCount: Int }

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in transcript", text: $text).textFieldStyle(.plain)
                .focused($focused).onSubmit(submit)
            Text(status).font(.system(size: 11)).foregroundStyle(.secondary)
            Button { move(-1) } label: { Image(systemName: "chevron.up") }
                .disabled(matches.isEmpty).help("Previous match")
            Button { move(1) } label: { Image(systemName: "chevron.down") }
                .disabled(matches.isEmpty).help("Next match")
            Button { close() } label: { Image(systemName: "xmark") }
                .help("Close transcript search")
        }.buttonStyle(.plain).padding(10)
        .onExitCommand { close() }
        .onAppear { focused = true }
        .onChange(of: focusRequest) { _, _ in focused = true }
        .task(id: Key(query: query, entryCount: entryCount)) {
            let query = query
            guard !query.isEmpty, query.count >= Self.minimumLength || query == searchedQuery else {
                matches = []; index = 0; searchedQuery = ""
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await search(query)
        }
    }

    private var status: String {
        if query != searchedQuery {
            return !query.isEmpty && query.count < Self.minimumLength ? "Return to search" : ""
        }
        return matches.isEmpty ? "0 results" : "\(min(index + 1, matches.count)) of \(matches.count)"
    }

    private func submit() {
        let query = query
        guard !query.isEmpty else { return }
        if query == searchedQuery { move(1) } else { Task { await search(query) } }
    }

    private func move(_ amount: Int) {
        guard !matches.isEmpty else { return }
        index = (index + amount + matches.count) % matches.count
        jump(matches[index])
    }

    private func search(_ query: String) async {
        let snapshot = model.entries.map { entry in
            (entry.id, [entry.text, entry.summary ?? "", entry.detail ?? "", entry.memberName ?? ""])
        }
        let scan = Task.detached(priority: .userInitiated) { () -> [String]? in
            var found: [String] = []
            for (offset, (id, fields)) in snapshot.enumerated() {
                if offset % 64 == 0, Task.isCancelled { return nil }
                if fields.contains(where: { $0.localizedCaseInsensitiveContains(query) }) { found.append(id) }
            }
            return found
        }
        let result = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        guard let found = result, !Task.isCancelled, query == self.query else { return }
        if query == searchedQuery {
            // Same words, new rows: stay on the current match.
            let current = matches.indices.contains(index) ? matches[index] : nil
            matches = found
            index = current.flatMap { found.firstIndex(of: $0) } ?? min(index, max(found.count - 1, 0))
        } else {
            matches = found; searchedQuery = query; index = 0
            if let first = found.first { jump(first) }
        }
    }
}

@MainActor
struct ChatTranscript: View {
    @ObservedObject var model: ChatModel
    @State private var searching = false
    /// Bumped by Cmd-F so an open find bar takes focus again.
    @State private var searchFocusRequest = 0
    @State private var expanded: Set<String> = []
    /// Explicit open/closed choices per fold; a fold without one stays closed
    /// unless it holds a row the user expanded.
    @State private var foldChoice: [String: Bool] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatTextStyle) private var textStyle
    @StateObject private var follow = ChatTranscriptFollow()
    @State private var visibleSegmentLimit = 100
    /// Set by a jump to a row far above the tail: the rows around it, so the
    /// eager stack never lays out everything from there to the bottom.
    @State private var jumpWindow: JumpWindow?
    private struct JumpWindow: Equatable { var anchor: String; var before = 60; var after = 60 }
    private let bottomID = "chat-transcript-bottom"
    /// How far back a jump may still page the tail rather than open a window.
    private static let jumpPagingReach = 200
    /// The transcript as it stood when following paused, so Latest can say
    /// that more has arrived since.
    @State private var pausedVersion: UInt64 = 0
    @Environment(\.chatScrollerInset) private var scrollerInset
    /// The scroll view's own frame, scroller included, for the inset probe.
    fileprivate static let viewport = "chat-transcript-viewport"

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
            if searching {
                ChatTranscriptFindBar(model: model, entryCount: model.entries.count, focusRequest: searchFocusRequest,
                                      jump: { jump(to: $0, proxy: proxy) }, close: { searching = false })
            }
            ScrollView {
                content(proxy).background(ChatTranscriptScrollObserver(follow: follow))
                    .background(ChatScrollerInsetProbe())
            }
            .coordinateSpace(.named(Self.viewport))
            .onChange(of: model.transcriptVersion) { _, _ in scrollToEnd(proxy) }
            // Back at the latest activity, history paged in for reading goes
            // again, so the eager stack stays one page tall while it streams.
            .onChange(of: follow.followsLatest) { _, follows in if follows { visibleSegmentLimit = 100; jumpWindow = nil } }
            .onChange(of: follow.followsLatest) { _, follows in if !follows { pausedVersion = model.transcriptVersion } }
            .onChange(of: jumpWindow) { _, window in follow.holdsAboveLatest = window != nil }
            .onChange(of: model.jumpRequest) { _, request in
                if let request { jump(to: request.id, proxy: proxy) }
            }
            .onChange(of: model.selectedID) { _, _ in
                visibleSegmentLimit = 100; jumpWindow = nil; follow.resume()
                scrollToEnd(proxy)
            }
            .onAppear {
                if let request = model.jumpRequest {
                    DispatchQueue.main.async { jump(to: request.id, proxy: proxy) }
                } else { scrollToEnd(proxy) }
            }
            .onDisappear { follow.cancel() }
            // A chat with no turns yet says what it would do, in the middle
            // of the room above the composer.
            .overlay {
                if model.entries.isEmpty {
                    ChatInvitation(model: model).padding(.trailing, scrollerInset.wrappedValue).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) { latest(proxy) }
            }
            .background {
                Button("Find in transcript") { searching = true; searchFocusRequest += 1 }
                    .keyboardShortcut(model.hasPaneFocus ? KeyboardShortcut("f", modifiers: .command) : nil)
                    .frame(width: 0, height: 0).opacity(0)
            }
        }
    }

    /// Back to the latest activity, while following is paused: a round button
    /// over the foot of the column, with a dot in the chat's accent once more
    /// has arrived than was there when the reader left.
    private func latest(_ proxy: ScrollViewProxy) -> some View {
        let unseen = model.transcriptVersion != pausedVersion
        return ZStack {
            if !follow.followsLatest {
                Button {
                    jumpWindow = nil; follow.resume(); scrollToEnd(proxy)
                } label: {
                    Image(systemName: "arrow.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(Semantic.ink)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(.regularMaterial).chatElevation())
                        .overlay(Circle().strokeBorder(Semantic.hairline, lineWidth: 1))
                        .overlay(alignment: .topTrailing) {
                            if unseen { Circle().fill(model.activeAccent).frame(width: 7, height: 7).offset(x: -2, y: 2) }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain).help("Latest")
                .accessibilityLabel("Go to latest activity").accessibilityValue(unseen ? "New activity" : "")
                .transition(.opacity)
            }
        }
        .padding(.bottom, 10).padding(.trailing, scrollerInset.wrappedValue)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: follow.followsLatest)
    }

    private func content(_ proxy: ScrollViewProxy) -> some View {
        let liveEntryIDs = model.streamingEntryIDs()
        // While a turn runs its close-out waits; it appears once the turn ends.
        let segments = ChatTranscriptSegment<ChatEntry>.outline(model.entries, open: model.busy) {
            liveEntryIDs.contains($0.id)
        }
        // Streaming belongs to a member's current section, which can sit
        // above sections opened by peers. Do not assume the bottom row is live.
        var liveSpeakers: Set<String> = []
        var currentSpeaker: String?
        for segment in segments {
            switch segment.content {
            case .speaker: currentSpeaker = segment.id
            case .entry(let entry):
                if liveEntryIDs.contains(entry.id), let currentSpeaker { liveSpeakers.insert(currentSpeaker) }
            case .fold(let entries):
                if entries.contains(where: { liveEntryIDs.contains($0.id) }), let currentSpeaker { liveSpeakers.insert(currentSpeaker) }
            case .changes: currentSpeaker = nil
            }
        }
        if model.team?.enabled != true, model.busy, let speaker = segments.last(where: \.isSpeaker) {
            liveSpeakers.insert(speaker.id)
        }
        let anchor = jumpWindow.flatMap { window in segments.firstIndex { $0.id == window.anchor } }
        let visible: [ChatTranscriptSegment<ChatEntry>], hasEarlier: Bool, hasLater: Bool
        if let jumpWindow, let anchor {
            (visible, hasEarlier, hasLater) = ChatTranscriptSegment<ChatEntry>.visibleWindow(
                segments, around: anchor, before: jumpWindow.before, after: jumpWindow.after, liveEntryIDs: liveEntryIDs)
        } else {
            visible = ChatTranscriptSegment<ChatEntry>.visibleTail(segments, limit: visibleSegmentLimit, liveEntryIDs: liveEntryIDs)
            (hasEarlier, hasLater) = (segments.count > visibleSegmentLimit, false)
        }
        // Eager, not lazy: a lazy stack only estimates the height of rows it
        // has not drawn, so when a Team member's section above the viewport
        // shrinks or leaves the tail, the viewport can land past the rows it
        // drew and show nothing until a scroll makes it measure again, and a
        // follow aimed at the estimated end stops short of it. The tail is
        // paged, so every row it holds is measured exactly.
        return VStack(alignment: .leading, spacing: 0) {
            if hasEarlier {
                Button("Load earlier messages") {
                    follow.pause()
                    if jumpWindow != nil { jumpWindow?.before += 100 } else { visibleSegmentLimit += 100 }
                    // Rows arrive above the one being read; keep it in place.
                    if let first = visible.first?.id { DispatchQueue.main.async { proxy.scrollTo(first, anchor: .top) } }
                }
                .frame(maxWidth: .infinity).padding(.bottom, 16)
            }
            ForEach(visible) { segment in
                Group {
                    switch segment.content {
                    case .speaker(let entry):
                        ChatSpeakerHeader(member: entry.memberName, time: entry.time, label: model.label(for: entry.route),
                                          presentation: model.route(named: entry.route)?.presentation,
                                          accent: model.accent(for: entry.route), live: liveSpeakers.contains(segment.id))
                    case .entry(let entry): row(entry, after: segment.previousSpeaker, liveEntryIDs: liveEntryIDs)
                    case .fold(let entries):
                        fold(entries, live: model.team?.enabled == true
                             ? entries.contains { liveEntryIDs.contains($0.id) }
                             : model.busy && segment.id == segments.last?.id, liveEntryIDs: liveEntryIDs)
                    case .changes(let entries):
                        ChatTurnChangesRow(entries: entries, workspace: model.selected?.workspace) { expandedBinding($0) }
                    }
                }
                .padding(.top, gap(segment.spacing))
            }
            if hasLater {
                // Rows arrive below the one being read, so nothing moves. A
                // window that would reach the bottom becomes the tail again,
                // so scrolling to the end can resume following.
                Button("Load later messages") {
                    guard let window = jumpWindow, let anchor else { return }
                    if anchor + window.after + 101 >= segments.count {
                        visibleSegmentLimit = segments.count - max(0, anchor - window.before)
                        jumpWindow = nil
                    } else { jumpWindow?.after += 100 }
                }
                    .frame(maxWidth: .infinity).padding(.top, 16)
            }
            // Headroom: the follow target is this spacer's bottom edge, so the
            // newest row sits a little above the composer instead of against
            // it. Growing the spacer moves nothing else: scrollToEnd still
            // anchors the same id, and the observer still measures the
            // document's end, so following engages and disengages as before.
            Color.clear.frame(height: textStyle.scaled(36)).id(bottomID)
        }
        .frame(maxWidth: textStyle.scaled(760)).frame(maxWidth: .infinity)
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 4)
        .environment(\.chatLabelsUser, labelsUser)
    }

    /// The user's bubble names its speaker wherever members' words interleave
    /// with it: while a Team is on, and over turns a Team took before it went
    /// off. A solo chat's bubble is only the message.
    private var labelsUser: Bool {
        model.team?.enabled == true || model.entries.contains { $0.memberName?.isEmpty == false }
    }

    /// Wide between speakers, tight inside one speaker's block.
    private func gap(_ spacing: ChatTranscriptSegment<ChatEntry>.Spacing) -> CGFloat {
        switch spacing {
        case .none: return 0
        case .speaker: return textStyle.scaled(26)
        case .header: return textStyle.scaled(6)
        case .item: return textStyle.scaled(6)
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        follow.request { proxy.scrollTo(bottomID, anchor: .bottom) }
    }

    /// Show the segment holding an entry: its own row, or the fold it sits
    /// in, which opens so the row is visible. A row within reach of the tail
    /// pages the tail out to it; one further back gets a window of its own
    /// rather than everything below it. The user asked for this position, so
    /// following pauses as it does for a manual scroll; Latest resumes it.
    private func jump(to entryID: String, proxy: ScrollViewProxy) {
        let liveEntryIDs = model.streamingEntryIDs()
        let segments = ChatTranscriptSegment<ChatEntry>.outline(model.entries, open: model.busy) { liveEntryIDs.contains($0.id) }
        guard let index = segments.firstIndex(where: { segment in
            switch segment.content {
            case .entry(let entry): return entry.id == entryID
            case .fold(let entries): return entries.contains { $0.id == entryID }
            case .changes(let entries): return entries.contains { $0.id == entryID }
            default: return false
            }
        }) else { return }
        let target = segments[index].id
        var inFold = false
        follow.pause()
        expanded.insert(entryID)
        if case .fold = segments[index].content { foldChoice[target] = true; inFold = true }
        if let window = jumpWindow, let anchor = segments.firstIndex(where: { $0.id == window.anchor }),
           (anchor - window.before)...(anchor + window.after) ~= index {
            // Already on screen in the current window.
        } else if segments.count - index <= max(visibleSegmentLimit, Self.jumpPagingReach) {
            jumpWindow = nil
            visibleSegmentLimit = max(visibleSegmentLimit, segments.count - index + 20)
        } else {
            jumpWindow = JumpWindow(anchor: target)
        }
        func scroll(to id: String) {
            if reduceMotion { proxy.scrollTo(id, anchor: .center) }
            else { withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) } }
        }
        // After the paging and fold state above have laid out: the segment
        // first, then, once an opened fold has its rows, the row itself, so a
        // tall fold never leaves the current row off screen.
        DispatchQueue.main.async {
            scroll(to: target)
            if inFold { DispatchQueue.main.async { scroll(to: entryID) } }
        }
    }

    @ViewBuilder private func row(_ entry: ChatEntry, after speaker: ChatEntry? = nil, liveEntryIDs: Set<String>) -> some View {
        let last = entry.id == model.entries.last?.id
        let live = model.busy && entry.detail == "Running…"
        let canPin = model.team?.enabled == true && model.connected && ["user", "assistant", "tool"].contains(entry.kind)
            && !live && (!entry.text.isEmpty || entry.detail?.isEmpty == false)
        let canReact = model.connected && ["user", "assistant"].contains(entry.kind) && !liveEntryIDs.contains(entry.id)
            && (!entry.text.isEmpty || entry.attachments?.isEmpty == false)
        let react: ((String, Bool) -> Void)? = canReact ? { emoji, mine in model.react(entry, emoji: emoji, remove: mine) } : nil
        Group {
        switch entry.kind {
        case "user":
            UserRow(entry: entry, accent: { model.accent(for: $0) }, onReact: react)
        case "assistant":
            AssistantRow(entry: entry, accent: model.accent(for: entry.route), streaming: liveEntryIDs.contains(entry.id),
                         onReact: react, mentionAccent: { model.accent(for: $0) })
        case "question":
            // A pending question is drawn by the pinned stack above the
            // composer, so it is not drawn twice. The answered ones stay in
            // the transcript: they are the record of what was asked.
            if let question = entry.question, question.status != "pending" {
                ChatQuestionCard(question: question, accent: model.accent(for: entry.route), enabled: model.connected) { answers, dismiss in
                    model.answerQuestion(question, answers: answers, dismiss: dismiss)
                }
            }
        case "tool":
            if let ids = entry.agentIDs, !ids.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ToolRow(entry: entry, accent: model.accent(for: entry.route), expanded: expandedBinding(entry.id), workspace: entry.workspace ?? model.selected?.workspace, onInspect: {
                        model.inspectedAgentID = nil; model.showInspector(.agents)
                    }, running: model.agents.contains { ids.contains($0.id) && $0.busy }, live: live)
                    // Under the tool row's text, past its glyph, as its details are.
                    ChatParallelLanes(model: model, agentIDs: ids).padding(.leading, textStyle.scaled(22))
                }
            } else if let agentID = entry.agentID {
                ToolRow(entry: entry, accent: model.accent(for: entry.route), expanded: expandedBinding(entry.id), workspace: model.selected?.workspace, onInspect: {
                    model.inspectedAgentID = agentID; model.showInspector(.agents)
                }, running: model.agents.first { $0.id == agentID }?.busy == true, live: live)
            } else {
                ToolRow(entry: entry, accent: model.accent(for: entry.route), expanded: expandedBinding(entry.id),
                        workspace: entry.workspace ?? model.selected?.workspace, live: live)
            }
        case "error":
            ErrorRow(entry: entry, canRetry: last && !model.busy && model.connected) { model.retry() }
        default:
            NoticeRow(entry: entry, member: speaker?.memberName)
        }
        }
        .environment(\.chatBlackboardPin, canPin ? { pinEntry(entry) } : nil)
        .environment(\.chatReact, canReact ? { emoji in model.react(entry, emoji: emoji) } : nil)
        .environment(\.chatWorkspace, entry.workspace ?? model.selected?.workspace)
        .contextMenu {
            if canReact {
                Menu("React") {
                    ForEach(chatReactionTapbacks, id: \.self) { emoji in
                        Button(emoji) { model.react(entry, emoji: emoji) }
                    }
                }
            }
            if canPin {
                Button("Pin to Blackboard") { pinEntry(entry) }
            }
        }
    }

    private func pinEntry(_ entry: ChatEntry) {
        let source = entry.kind == "tool" ? (entry.detail?.isEmpty == false ? entry.detail! : entry.text) : entry.text
        // Keep an exact bounded prefix; the worker retains the source ID.
        var body = ""
        for character in source {
            if (body + String(character)).utf8.count > 1500 { break }
            body.append(character)
        }
        model.postToBlackboard(key: "quote-" + entry.id.lowercased(), body: body, category: "note", quote: entry.id)
    }

    private func expandedBinding(_ id: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) }, set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } })
    }

    /// A run of local tool rows behind one disclosure. It opens only by hand
    /// (or a jump to a row inside it): opening a live run on each call and
    /// closing it between rounds made busy Team transcripts jump. Collapsed
    /// and live, the header carries the counts and latest step, so progress
    /// updates in place. A row the user expanded before the run folded keeps
    /// it open. Open, the steps hang from a hairline under the header's glyphs.
    @ViewBuilder private func fold(_ entries: [ChatEntry], live: Bool, liveEntryIDs: Set<String>) -> some View {
        let id = ChatTranscriptSegment<ChatEntry>.foldID(entries)
        let open = foldChoice[id] ?? entries.contains { expanded.contains($0.id) }
        ChatFoldHoverGroup(open: open) { hovering in
            VStack(alignment: .leading, spacing: textStyle.scaled(4)) {
                Button {
                    if reduceMotion { foldChoice[id] = !open } else { withAnimation(.easeInOut(duration: 0.15)) { foldChoice[id] = !open } }
                } label: {
                    ChatFoldHeader(entries: entries, live: live, open: open, accent: model.accent(for: entries.first?.route ?? ""), hovering: hovering)
                }
                .buttonStyle(.plain)
                .accessibilityLabel((live ? "Working, " : "Worked, ") + ChatToolDisplay.activity(entries.map(\.tool)))
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                if open {
                    // Each row is a scroll target of its own, so a jump from the
                    // activity strip lands on the row, not the fold's centre.
                    VStack(alignment: .leading, spacing: textStyle.scaled(2)) { ForEach(entries) { entry in row(entry, liveEntryIDs: liveEntryIDs).id(entry.id) } }
                        .padding(.leading, textStyle.scaled(18))
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Semantic.hairline).frame(width: 1).padding(.leading, textStyle.scaled(7)).padding(.vertical, 2)
                        }
                }
            }
        }
    }
}

/// Measures the room a legacy scroller takes beside the transcript's rows:
/// the scroll view's own width less the width its content is laid out in.
/// Nothing with an overlay scroller, about 15 points with "Always" showing.
private struct ChatScrollerInsetProbe: View {
    @Environment(\.chatScrollerInset) private var inset
    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.bounds(of: .named(ChatTranscript.viewport))?.width ?? proxy.size.width
            Color.clear.onChange(of: max(0, (viewport - proxy.size.width).rounded()), initial: true) { _, value in
                inset.wrappedValue = value
            }
        }
    }
}

private struct ErrorRow: View {
    var entry: ChatEntry
    var canRetry: Bool
    var retry: () -> Void
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(textStyle.system(11)).foregroundStyle(Semantic.approvalYolo).padding(.top, 2)
            Text(entry.text).font(textStyle.system(13)).foregroundStyle(Semantic.ink).textSelection(.enabled)
            Spacer(minLength: 0)
            if canRetry {
                Button("Retry", action: retry).controlSize(.small)
                    .help("Resume from the last recorded result")
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Approval

/// A tool waiting for the user's word, docked above the composer: what it
/// would do in a code well, where it would do it, and the two answers. The
/// text is the thing to read, so it follows the reading zoom.
private struct ChatApprovalCard: View {
    @ObservedObject var model: ChatModel
    var approval: ChatApproval
    @State private var showDetail = false
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        VStack(alignment: .leading, spacing: textStyle.scaled(10)) {
            HStack(spacing: 7) {
                Image(systemName: "hand.raised.fill").font(textStyle.system(11.5)).foregroundStyle(model.activeAccent)
                Text("Approval needed").font(textStyle.system(12.5, weight: .semibold)).foregroundStyle(Semantic.ink).fixedSize()
                Spacer(minLength: 12)
                Text(shortPath(approval.workspace)).font(textStyle.system(10.5, design: .monospaced)).foregroundStyle(Semantic.secondaryInk)
                    .lineLimit(1).truncationMode(.middle).help(approval.workspace)
            }
            action
            if let detail = approval.detail, !detail.isEmpty { detailDisclosure(detail) }
            HStack(spacing: 8) {
                Spacer()
                Button { model.decideApproval(allow: false, target: approval) } label: { answer("Deny", "⌘D") }
                    .buttonStyle(ChatButtonStyle())
                    .keyboardShortcut(model.hasPaneFocus ? KeyboardShortcut("d", modifiers: .command) : nil).help("Deny (⌘D)")
                    .accessibilityLabel("Deny")
                Button { model.decideApproval(allow: true, target: approval) } label: { answer("Allow once", "⌘Y") }
                    .buttonStyle(ChatButtonStyle(primary: true))
                    .keyboardShortcut(model.hasPaneFocus ? KeyboardShortcut("y", modifiers: .command) : nil).help("Allow this once (⌘Y)")
                    .accessibilityLabel("Allow once")
            }
        }
        .padding(14)
        .chatDockedCard()
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Approval needed: \(approval.summary)")
    }

    /// The action as the tool states it: up to six lines, then it scrolls.
    private var action: some View {
        ChatCappedHeight(ceiling: textStyle.scaled(6 * 15 + 16)) {
            ScrollView(.vertical) {
                Text(approval.summary).font(textStyle.system(11.5, design: .monospaced)).foregroundStyle(Semantic.ink)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.raisedSurface))
    }

    /// A button's words with its existing shortcut beside them.
    private func answer(_ title: String, _ shortcut: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
            Text(shortcut).opacity(0.55)
        }
    }

    /// The details as the tool sent them, on the same well as the action.
    /// Details that fit scroll only down, from the well's leading edge; a
    /// longer line scrolls sideways too.
    private func detailDisclosure(_ detail: String) -> some View {
        DisclosureGroup(isExpanded: $showDetail) {
            ChatCappedHeight(ceiling: 220) {
                ViewThatFits(in: .horizontal) {
                    ScrollView(.vertical) { PatchText(text: detail, gutter: 8).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading) }
                    ScrollView([.vertical, .horizontal]) { PatchText(text: detail, gutter: 8).padding(.vertical, 8) }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.raisedSurface))
            .clipShape(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous))
        } label: {
            Text("Action details").font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
        }
    }
}

// MARK: - Composer

/// One card on the reading column: any attachments, the text, then a toolbar
/// that holds what used to sit around the composer. On the left, attach, the
/// model with its reasoning effort (a Team's roster in a Team chat) and the
/// approval mode; on the right, context used, the running turn's clock and
/// send or stop. In a narrow pane the pills keep their glyphs and drop their
/// words.
private struct ChatComposer: View {
    @Environment(\.chatHues) private var hues
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: ChatModel
    @State private var height: CGFloat = 22
    @State private var focused = false
    @State private var showingModels = false
    @StateObject private var mentionMenu = ChatMentionMenu()
    /// The workspace waiting on a first-time YOLO confirmation, while shown.
    @State private var yoloWorkspace: String?
    @State private var yoloChatID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                if !model.attachments.isEmpty {
                    ChatAttachmentStrip(attachments: model.attachments, remove: model.removeAttachment)
                        .padding(.horizontal, 4)
                }
                ComposerTextView(text: $model.draft, height: $height, placeholder: placeholder, enabled: editable,
                                 onSend: { model.send() }, onPasteFiles: { urls in
                    guard editable else { return false }
                    model.addAttachments(urls); return true
                }, mentions: model.mentionTargets, mentionMenu: mentionMenu,
                                 // Focus can change inside a SwiftUI update, where state may not.
                                 onFocus: { value in DispatchQueue.main.async { focused = value } })
                    .frame(height: height)
                    // With the text view's own 5 pt of line padding, the text
                    // starts under the + glyph's left edge.
                    .padding(.horizontal, 2)
                    .accessibilityLabel("Message")
                ViewThatFits(in: .horizontal) {
                    toolbar(labels: true)
                    toolbar(labels: false)
                }
            }
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 8)
            .background(composerSurface)
            .overlay(alignment: .topLeading) {
                ChatMentionList(menu: mentionMenu, model: model).padding(.leading, 6).alignmentGuide(.top) { $0[.bottom] + 6 }
            }
            // Anything the chat has to say about the last action: a refused
            // update, an attachment that could not be read. Nothing is drawn
            // while there is nothing to say.
            if !model.notice.isEmpty {
                Text(model.notice).font(HubTheme.Typography.detail).foregroundStyle(Semantic.accentOnSurface)
                    .textSelection(.enabled).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).help(model.notice)
            }
        }
        .confirmationDialog("Run tools without approval prompts?", isPresented: Binding(
            get: { yoloWorkspace != nil }, set: { if !$0 { yoloWorkspace = nil; yoloChatID = nil } }
        ), titleVisibility: .visible) {
            Button("Use YOLO") {
                if let yoloWorkspace, let yoloChatID {
                    ChatYoloAcknowledgement.record(yoloWorkspace)
                    model.setApprovalMode("yolo", chat: yoloChatID, workspace: yoloWorkspace)
                }
                yoloWorkspace = nil; yoloChatID = nil
            }
            Button("Cancel", role: .cancel) { yoloWorkspace = nil; yoloChatID = nil }
        } message: {
            Text("YOLO edits files and runs commands in \(folderName(yoloWorkspace ?? "")) without asking first. This is asked once per folder.")
        }
    }

    private var composerSurface: some View {
        let shape = RoundedRectangle(cornerRadius: HubTheme.Radius.composer, style: .continuous)
        return shape.fill(hues.composerFill ?? Semantic.composerFill)
            .chatElevation()
            .overlay(shape.strokeBorder(rim, lineWidth: 1))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: focused)
    }

    /// YOLO is the one mode worth marking on the composer itself: the outline
    /// takes a faint red, the way TaskWraith tints full access. Otherwise the
    /// rim is neutral, a step brighter while the text has the keyboard.
    private var rim: Color {
        if yolo { return Semantic.approvalYolo.opacity(focused ? 0.55 : 0.38) }
        return focused ? Semantic.composerRimFocused : Semantic.composerRim
    }

    private var editable: Bool { model.connected && model.selectedID != nil }
    private var yolo: Bool { model.selectedID != nil && model.approvalMode == "yolo" }
    private var hasDraft: Bool {
        !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.attachments.isEmpty
    }

    private var placeholder: String {
        guard model.selectedID != nil else { return "Start a new chat to begin" }
        guard model.connected else { return model.connectionError.isEmpty ? "Connecting…" : "Chat disconnected" }
        if model.team?.enabled == true { return "Message the Team, or @ a member…" }
        guard let route = model.selectedRoute else { return "Choose a model below" }
        return "Message " + route.label + "…"
    }

    // MARK: Toolbar

    private func toolbar(labels: Bool) -> some View {
        HStack(spacing: 2) {
            Button { model.chooseAttachments() } label: {
                Image(systemName: "plus").font(.system(size: 14, weight: .medium)).foregroundStyle(Semantic.secondaryInk)
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain).modifier(ChatHoverFill()).disabled(!editable)
            .help("Attach files or images").accessibilityLabel("Attach files or images")
            if model.selectedID != nil {
                if model.team?.enabled == true { teamPill(labels) } else { modelPill(labels) }
            }
            approvalModeMenu(labels)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                contextRing
                ChatTurnTime(model: model)
                if model.busy {
                    if hasDraft { interruptButton }
                    stopButton
                } else { sendButton }
            }
        }
    }

    /// A toolbar pill's content at one height, so words and glyph-only pills
    /// line up and the hover wash has room around them.
    private func pill<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 5, content: content).lineLimit(1).padding(.horizontal, 7).frame(height: 26).contentShape(Rectangle())
    }

    /// The model and its reasoning effort; a click opens the picker. While a
    /// turn runs, or a branch is changing, the model cannot change but is
    /// still the one at work, so it shows as a plain label, as the approval
    /// mode does, rather than as a dimmed control.
    @ViewBuilder private func modelPill(_ labels: Bool) -> some View {
        let route = model.selectedRoute
        let name = route?.label ?? "Choose model"
        // The account only where the provider has several; then the effort.
        let details = [route.flatMap { model.hasSeveralAccounts($0.provider) && !$0.accountLabel.isEmpty ? $0.accountLabel : nil },
                       model.selected.flatMap { $0.effort.isEmpty ? nil : ChatSharedEffort.title($0.effort) }].compactMap { $0 }
        let locked = model.busy || model.branchBusy
        let help = route.map { "\(model.providerTitle($0)) · \($0.accountLabel)" } ?? "Choose a model"
        let label = pill {
            ChatProviderIcon(presentation: route?.presentation)
            if labels {
                Text(name).font(HubTheme.Typography.rowTitle).foregroundStyle(Semantic.ink)
                if !details.isEmpty {
                    Text(details.joined(separator: " · ")).font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
                }
            }
            if let speed = model.selected?.speed, !speed.isEmpty {
                ChatSpeedGlyph(speed: speed).foregroundStyle(route?.accent ?? Semantic.secondaryInk)
                    .accessibilityLabel(speed == "ultrafast" ? "Ultrafast" : "Fast")
            }
            if !locked {
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
            }
        }
        if locked {
            label.accessibilityElement(children: .ignore)
                .accessibilityLabel("Model: " + ([name] + details).joined(separator: ", "))
                .help(help + ". The model can change once the chat is idle.")
        } else {
            Button { showingModels = true; model.refresh() } label: { label }
                .buttonStyle(.plain).modifier(ChatHoverFill())
                .popover(isPresented: $showingModels, arrowEdge: .top) {
                    ChatModelPicker(model: model) { showingModels = false }
                }
                .accessibilityLabel("Model").accessibilityValue(([name] + details).joined(separator: ", "))
                .help(help)
        }
    }

    /// A Team chat has no one model to pick: the pill counts the roster and
    /// opens it in the inspector.
    private func teamPill(_ labels: Bool) -> some View {
        Button { model.inspectedAgentID = nil; model.showInspector(.agents) } label: {
            pill {
                Image(systemName: "person.3").font(.system(size: 11)).foregroundStyle(Semantic.ink)
                if labels {
                    Text("Team · \(model.team?.members.count ?? 0)").font(HubTheme.Typography.rowTitle).foregroundStyle(Semantic.ink)
                }
            }
        }
        .buttonStyle(.plain).modifier(ChatHoverFill())
        .accessibilityLabel("Team · \(model.team?.members.count ?? 0)").help("Team members and progress")
    }

    /// The parent chat's context as a ring, wherever the header shows the
    /// same figure in numbers. While a Team works each member has a ring of
    /// its own up there, and this one would speak for none of them.
    @ViewBuilder private var contextRing: some View {
        let teamWorking = model.team.map { $0.enabled && (model.busy || $0.status == "working") } ?? false
        if !teamWorking, let used = model.tokenUsage, let limit = model.contextLimit, limit > 0 {
            let percent = Int((ChatContextRing.fraction(used: used, limit: limit) * 100).rounded())
            ChatContextRing(used: used, limit: limit, accent: model.activeAccent, size: 14)
                .frame(width: 18, height: 26).contentShape(Rectangle())
                .help("\(percent)% of context used · \(tokenCount(used)) / \(tokenCount(limit))")
                .accessibilityElement(children: .ignore).accessibilityLabel("Context used: \(percent)%")
        }
    }

    private var sendButton: some View {
        Button { model.send() } label: {
            Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold)).foregroundStyle(Semantic.surface)
                .frame(width: 28, height: 28).background(Circle().fill(Semantic.ink))
        }
        .buttonStyle(.plain).disabled(!model.canSend).opacity(model.canSend ? 1 : 0.35)
        .accessibilityLabel("Send").help("Send (Return)")
    }

    private var stopButton: some View {
        Button { model.stop() } label: {
            Image(systemName: "stop.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(Semantic.surface)
                .frame(width: 28, height: 28).background(Circle().fill(Semantic.ink))
        }
        .buttonStyle(.plain).keyboardShortcut(model.hasPaneFocus ? KeyboardShortcut(".", modifiers: .command) : nil)
        .accessibilityLabel("Stop").help("Stop and keep what has arrived (⌘.)")
    }
    private var interruptButton: some View {
        Button { model.send() } label: {
            Image(systemName: "arrow.uturn.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(model.activeAccent)
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!model.canInterrupt)
            .help("Interrupt and send this update (Return)").accessibilityLabel("Interrupt and send update")
    }

    /// A plain-styled menu, so the label keeps its dot and colour: AppKit's
    /// borderless menu flattens both to label grey. While a turn runs the mode
    /// cannot change, but it is still in force, so it shows as a plain label
    /// in full colour rather than a dimmed control. What is running belongs
    /// to the activity strip above the composer, never to a status word here.
    @ViewBuilder private func approvalModeMenu(_ labels: Bool) -> some View {
        let modes = [("manual", "Manual"), ("accept_edits", "Accept Edits"), ("yolo", "YOLO")]
        let title = modes.first { $0.0 == model.approvalMode }?.1 ?? "Manual"
        let accent = ChatApprovalAccent.color(model.approvalMode)
        let help = "Manual asks for edits and commands. Accept Edits allows repository patches and asks for commands. YOLO runs tools without prompts."
        let label = pill {
            Circle().fill(accent).frame(width: 6, height: 6)
            if labels { Text(title).font(HubTheme.Typography.detail).foregroundStyle(accent) }
            if !model.busy {
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold)).foregroundStyle(accent.opacity(0.7))
            }
        }
        if model.busy, model.selectedID != nil {
            label.fixedSize()
                .accessibilityElement(children: .ignore).accessibilityLabel("Approval mode: " + title)
                .help(help + " The mode can change when this turn ends.")
        } else {
            Menu {
                ForEach(modes, id: \.0) { mode in
                    Button { chooseApprovalMode(mode.0) } label: {
                        if model.approvalMode == mode.0 { Label(mode.1, systemImage: "checkmark") }
                        else { Text(mode.1) }
                    }
                }
            } label: { label }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .modifier(ChatHoverFill())
            .disabled(model.selectedID == nil)
            .accessibilityLabel("Approval mode: " + title)
            .help(help)
        }
    }

    /// YOLO asks once per folder before it is first used there; every other
    /// change, and a repeat choice, applies at once.
    private func chooseApprovalMode(_ mode: String) {
        if mode == "yolo", let workspace = model.selected?.workspace, !ChatYoloAcknowledgement.contains(workspace) {
            yoloWorkspace = workspace; yoloChatID = model.selectedID; return
        }
        model.setApprovalMode(mode)
    }
}

/// The Team members `@` can address, floated above the composer while a tag
/// is typed: each member's mark, name and model, the chosen row tinted with
/// its accent. The text view keeps the keys; a click or hover works too.
private struct ChatMentionList: View {
    @ObservedObject var menu: ChatMentionMenu
    var model: ChatModel

    var body: some View {
        if let state = menu.state {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(state.candidates.enumerated()), id: \.element.id) { index, target in
                    row(target, index: index, selected: index == state.selected)
                }
            }
            .padding(4)
            .frame(width: 270, alignment: .leading)
            // Opaque, a step above the window, so the transcript never shows through.
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Semantic.surface)
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Semantic.cardFill))
            }
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(model.activeAccent.opacity(0.22), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 14, y: 4)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Team members to address")
        }
    }

    private func row(_ target: ChatMentionTarget, index: Int, selected: Bool) -> some View {
        let route = model.route(named: target.route)
        return Button { menu.choose?(target) } label: {
            HStack(spacing: 8) {
                ChatProviderIcon(presentation: route?.presentation, size: 15)
                Text(target.name).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Semantic.ink)
                Text(route?.label ?? target.route).font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "return").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 8).frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? Color(nsColor: ChatMentionStyle.fill(target.accent)) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if $0 { menu.select(index) } }
        .accessibilityLabel("Address " + target.name + ", " + (route?.label ?? target.route))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
