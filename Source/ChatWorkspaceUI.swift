import AppKit
import SwiftUI

@MainActor
final class ChatWorkspaceController: ObservableObject {
    @Published var layout: ChatWorkspaceLayout {
        didSet {
            guard layout != oldValue else { return }
            splitThresholds = nil
            if let data = try? layout.save() { UserDefaults.standard.set(data, forKey: Self.defaultsKey) }
        }
    }
    @Published var focusedOnly = false
    /// An explicit keyboard command; ordinary focus and streamed updates never move the caret.
    @Published var keyboardFocusRequest: (pane: UUID, token: UUID)?
    @Published var notice = ""
    private var splitThresholds: [CGSize]?
    var area = CGSize.zero {
        willSet {
            guard newValue != area, !focusedOnly, case .split = layout.root else { return }
            if splitThresholds == nil {
                splitThresholds = layout.panes.flatMap { pane in
                    [layout.root.minimumSize(splitting: pane.id, along: .horizontal),
                     layout.root.minimumSize(splitting: pane.id, along: .vertical)]
                }
            }
            func fits(_ size: CGSize, _ minimum: CGSize) -> Bool {
                size.width >= minimum.width && size.height >= minimum.height
            }
            if splitThresholds?.contains(where: { fits(area, $0) != fits(newValue, $0) }) == true {
                objectWillChange.send()
            }
        }
    }
    private var restored = false
    private var hasSavedLayout = false
    private var restoringChat: String?
    private static let defaultsKey = "chatWorkspaceLayoutV1"
    init() {
        let saved = UserDefaults.standard.data(forKey: Self.defaultsKey).flatMap { try? ChatWorkspaceLayout.load(from: $0) }
        layout = saved ?? .initial()
        hasSavedLayout = saved != nil
    }

    var chatIDs: Set<String> { Set(layout.panes.compactMap { if case .chat(let id) = $0.assignment { return id }; return nil }) }
    func browserPane(for chat: String) -> UUID? {
        layout.panes.first { if case .browser(let id) = $0.assignment { return id == chat }; return false }?.id
    }
    func focus(_ pane: UUID, model: ChatModel) {
        if pane != layout.focusedPaneID { layout.focus(paneID: pane) }
        let assignment = layout.panes.first { $0.id == pane }?.assignment
        let chat: String?
        switch assignment { case .chat(let id), .browser(let id): chat = id; case nil: chat = nil }
        if case .chat(let id) = assignment { model.setPaneFocus(id) } else { model.setPaneFocus(nil) }
        if let chat, model.selectedID != chat { model.select(chat) }
    }
    func selected(_ chat: String?, model: ChatModel) {
        guard restored else { return }
        if let restoringChat {
            guard chat == restoringChat else { return }
            self.restoringChat = nil
        }
        guard let chat else { return }
        if let existing = layout.panes.first(where: { $0.assignment == .chat(id: chat) }) {
            if browserPane(for: chat) != layout.focusedPaneID { layout.focus(paneID: existing.id) }
        } else if browserPane(for: chat) != layout.focusedPaneID {
            layout.assignChat(paneID: layout.focusedPaneID, chatID: chat)
        }
        model.observe(chats: chatIDs)
        let current = layout.panes.first { $0.id == layout.focusedPaneID }?.assignment
        if case .chat(let id) = current { model.setPaneFocus(id) } else { model.setPaneFocus(nil) }
    }
    func reconcile(_ model: ChatModel) {
        let ids = Set(model.chats.map(\.id))
        func trim(_ node: ChatWorkspaceNode) -> ChatWorkspaceNode {
            switch node {
            case .leaf(var pane):
                switch pane.assignment {
                case .chat(let id), .browser(let id): if !ids.contains(id) { pane.assignment = nil }
                case nil: break
                }
                return .leaf(pane)
            case .split(var split): split.first = trim(split.first); split.second = trim(split.second); return .split(split)
            }
        }
        layout.root = trim(layout.root)
        if !restored, model.connected {
            restored = true
            if hasSavedLayout {
                let saved = layout.panes.first { $0.id == layout.focusedPaneID }?.assignment
                switch saved {
                case .chat(let id), .browser(let id):
                    restoringChat = model.selectedID == id ? nil : id
                    focus(layout.focusedPaneID, model: model)
                case nil:
                    model.setPaneFocus(nil)
                }
                takeKeyboard()
            } else {
                selected(model.selectedID, model: model)
            }
        }
        model.observe(chats: chatIDs)
    }

    func canSplit(_ zone: ChatPaneDropZone, pane: UUID, in size: CGSize? = nil) -> Bool {
        guard !focusedOnly else { return false }
        switch zone {
        case .left, .right: return layout.canSplit(pane, along: .horizontal, in: size ?? area)
        case .top, .bottom: return layout.canSplit(pane, along: .vertical, in: size ?? area)
        case .center: return true
        }
    }
    func split(_ zone: ChatPaneDropZone, pane: UUID, assignment: ChatPaneAssignment? = nil) {
        guard canSplit(zone, pane: pane) else { notice = "Enlarge the window or close a pane to make room."; return }
        notice = ""
        let edge: ChatWorkspaceEdge
        switch zone { case .left: edge = .left; case .top: edge = .top; case .bottom: edge = .bottom; case .right, .center: edge = .right }
        layout.split(pane, edge: edge, assignment: assignment)
    }
    /// The sidebar's Open in Split View: beside the focused pane, on the edge
    /// asked for when it has room and on the other axis otherwise. A chat
    /// already on screen is focused where it is, and an empty focused pane
    /// takes the chat rather than gaining an empty neighbour.
    func open(chat: String?, edge: ChatWorkspaceEdge, model: ChatModel) {
        guard model.connected else { return }
        if let chat {
            guard model.chats.contains(where: { $0.id == chat }) else { return }
            model.leaveHome()
            if let existing = layout.pane(showing: chat) { focusedOnly = false; focus(existing, model: model); return }
        } else if model.models.isEmpty {
            model.newChat()
            return
        }
        if focusedOnly { focusedOnly = false }
        let pane = layout.focusedPaneID
        if case .some(nil) = layout.assignment(for: pane) {
            notice = ""
            if let chat { layout.assignChat(paneID: pane, chatID: chat) }
        } else {
            let asked: ChatPaneDropZone = edge == .bottom || edge == .top ? .bottom : .right
            guard let zone = [asked, asked == .right ? .bottom : .right].first(where: { canSplit($0, pane: pane) }) else {
                notice = "Enlarge the window or close a pane to make room."; return
            }
            split(zone, pane: pane, assignment: chat.map { .chat(id: $0) })
        }
        focus(layout.focusedPaneID, model: model)
        model.observe(chats: chatIDs)
        if chat == nil {
            restoringChat = nil
            model.newChat()
        }
    }
    /// Move focus to the next or previous pane in reading order.
    func focusAdjacent(_ step: Int, model: ChatModel) {
        guard layout.panes.count > 1 else { return }
        focus(layout.adjacentPane(step), model: model)
        takeKeyboard()
    }
    /// The caret goes to the pane that has the focus: as the saved panes open,
    /// and as Code or Lanes comes forward with the panes they share.
    func takeKeyboard() { keyboardFocusRequest = (layout.focusedPaneID, UUID()) }
    func drop(chat: String, pane: UUID, zone: ChatPaneDropZone, model: ChatModel) {
        guard model.chats.contains(where: { $0.id == chat }) else { return }
        model.leaveHome()
        if let existing = layout.panes.first(where: { $0.assignment == .chat(id: chat) }) {
            focus(existing.id, model: model); return
        }
        if zone == .center { layout.assignChat(paneID: pane, chatID: chat); layout.focus(paneID: pane) }
        else { split(zone, pane: pane, assignment: .chat(id: chat)) }
        focus(layout.focusedPaneID, model: model)
        model.observe(chats: chatIDs)
    }
    /// Home gives way to the chat just opened. One that was selected all along
    /// brings no change of selection to place it, so an empty pane takes it now.
    /// The composer Home took the keyboard from gets it back.
    func leftHome(_ model: ChatModel) {
        if !model.startingChat, model.pendingSelection == nil, let chat = model.selectedID,
           case .some(nil) = layout.assignment(for: layout.focusedPaneID) { selected(chat, model: model) }
        takeKeyboard()
    }
    func close(_ pane: UUID, model: ChatModel) {
        layout.close(paneID: pane); focusedOnly = false
        focus(layout.focusedPaneID, model: model); model.observe(chats: chatIDs)
    }

    /// The View menu's pane commands (ChatPaneCommands), by name.
    func perform(_ command: String, model: ChatModel) {
        let pane = layout.focusedPaneID
        switch command {
        case "right": split(.right, pane: pane); model.setPaneFocus(nil)
        case "below": split(.bottom, pane: pane); model.setPaneFocus(nil)
        case "close": close(pane, model: model)
        case "focus": focusedOnly.toggle()
        case "next": focusAdjacent(1, model: model)
        case "previous": focusAdjacent(-1, model: model)
        default: break
        }
    }
    func allows(_ command: String, model: ChatModel) -> Bool {
        guard !model.atHome else { return false }
        switch command {
        case "right": return canSplit(.right, pane: layout.focusedPaneID)
        case "below": return canSplit(.bottom, pane: layout.focusedPaneID)
        case "close", "focus", "next", "previous": return layout.panes.count > 1
        default: return false
        }
    }
}

/// The window's panes, drawn as Code's transcripts or as Lanes' lanes. There
/// is one arrangement of them for both, so a pane opened, moved, closed or
/// focused in either part is the same in the other. Each keeps it in step with
/// the chats whether it is on screen or not; the second to do so finds it done.
struct ChatWorkspaceContent<Header: View, Pane: View>: View {
    private typealias Semantic = HubTheme.Semantic
    @ObservedObject var model: ChatModel
    @ObservedObject var workspace: ChatWorkspaceController
    @ObservedObject var browser: ChatBrowserStore
    var railVisible: Bool
    var railAvailable: Bool
    var toggleRail: () -> Void
    var lanes = false
    /// One line over every pane, which Home covers with them.
    @ViewBuilder var header: () -> Header
    /// A chat, or the room for the first one, drawn from its own model.
    @ViewBuilder var pane: (ChatModel) -> Pane

    private struct PaneHeader: Hashable {
        let title: String
        let presentation: ProviderPresentation?
        let focused: Bool
        let maximized: Bool
        let canSplitRight: Bool
        let canSplitBelow: Bool
    }

    private struct PaneContentKey: Hashable {
        let owner: ObjectIdentifier
        let workspace: ObjectIdentifier
        let model: ObjectIdentifier
        let browser: ObjectIdentifier
        let railVisible: Bool
        let railAvailable: Bool
        let openChats: Set<String>
        let header: PaneHeader?
        let emptyChat: Bool
        let starting: Bool
        let pickerBrowser: String?
    }

    var body: some View {
        let openChats = workspace.chatIDs
        let multiple = workspace.layout.panes.count > 1
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header()
                ChatSplitWorkspace(layout: $workspace.layout,
                    focusedPaneID: Binding(get: { workspace.layout.focusedPaneID }, set: { if let id = $0 { focusPane(id) } }),
                    leafContent: { id, assignment in leaf(id, assignment) },
                    onFocus: { focusPane($0) },
                    // Over Home there are no panes to aim between.
                    onDropChat: { pane, zone, chat in workspace.drop(chat: chat, pane: pane, zone: model.atHome ? .center : zone, model: model) },
                    focusedOnly: workspace.focusedOnly, keyboardFocusRequest: workspace.keyboardFocusRequest,
                    contentKey: { id, assignment in
                        PaneContentKey(owner: ObjectIdentifier(model), workspace: ObjectIdentifier(workspace),
                            model: ObjectIdentifier(paneModel(assignment)),
                            browser: ObjectIdentifier(browser), railVisible: railVisible, railAvailable: railAvailable,
                            openChats: openChats, header: multiple || workspace.focusedOnly ? headerState(id, assignment) : nil,
                            emptyChat: assignment == nil && !multiple && model.chats.isEmpty,
                            starting: isStarting(id, assignment),
                            pickerBrowser: assignment == nil ? pickerBrowser : nil)
                    }, onRoom: { workspace.area = $0 })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            // Home covers the panes and leaves them as they are, so they
            // come back with their places, drafts and scrolling.
            .opacity(model.atHome ? 0 : 1).allowsHitTesting(!model.atHome).accessibilityHidden(model.atHome)
            .overlay {
                if model.atHome {
                    ChatHome(model: model, railVisible: railVisible, railAvailable: railAvailable, toggleRail: toggleRail, lanes: lanes) {
                        workspace.drop(chat: $0, pane: workspace.layout.focusedPaneID, zone: .center, model: model)
                    }
                }
            }
            if !workspace.notice.isEmpty {
                Text(workspace.notice).font(.caption).foregroundStyle(.secondary).padding(5)
            }
        }
        .onChange(of: openChats) { _, ids in model.observe(chats: ids) }
        .onChange(of: model.selectedID) { _, id in workspace.selected(id, model: model) }
        .onChange(of: model.chats.map(\.id)) { _, _ in workspace.reconcile(model) }
        .onChange(of: model.connected) { _, connected in if connected { workspace.reconcile(model) } }
        .onChange(of: model.atHome) { _, home in if !home { workspace.leftHome(model) } }
    }

    /// The panes watch every click over them, Home's own included.
    private func focusPane(_ id: UUID) { if !model.atHome { workspace.focus(id, model: model) } }

    /// The empty pane the next chat is about to fill.
    private func isStarting(_ id: UUID, _ assignment: ChatPaneAssignment?) -> Bool {
        assignment == nil && model.startingChat && id == workspace.layout.focusedPaneID
    }

    private func paneModel(_ assignment: ChatPaneAssignment?) -> ChatModel {
        if case .chat(let chat) = assignment { return model.paneModel(for: chat) }
        return model
    }

    @ViewBuilder private func leaf(_ id: UUID, _ assignment: ChatPaneAssignment?) -> some View {
        VStack(spacing: 0) {
            if workspace.layout.panes.count > 1 || workspace.focusedOnly { paneHeader(id, assignment, headerState(id, assignment)) }
            switch assignment {
            case .chat: pane(paneModel(assignment))
            case .browser(let chat): ChatBrowserPane(chatID: chat, store: browser)
            case nil:
                if model.chats.isEmpty && workspace.layout.panes.count == 1 { pane(model) }
                else if isStarting(id, assignment) { ChatStartingPane(header: !lanes) } else { picker(id) }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.chatPaneOpener, workspace.paneOpener(model: model))
    }
    private func headerState(_ id: UUID, _ assignment: ChatPaneAssignment?) -> PaneHeader {
        let chat: ChatSummary? = { if case .chat(let chat) = assignment { return model.chats.first { $0.id == chat } }; return nil }()
        let route = chat.flatMap { chat in model.models.first { $0.route == chat.route && $0.account == chat.account } }
        return PaneHeader(title: paneTitle(assignment, chat: chat), presentation: route?.presentation,
            focused: id == workspace.layout.focusedPaneID,
            maximized: workspace.focusedOnly, canSplitRight: workspace.canSplit(.right, pane: id),
            canSplitBelow: workspace.canSplit(.bottom, pane: id))
    }

    /// Each pane names what it shows, with a menu of what can be done to the
    /// pane itself; the focused pane's name is in full ink, the others recede.
    private func paneHeader(_ id: UUID, _ assignment: ChatPaneAssignment?, _ header: PaneHeader) -> some View {
        return HStack(spacing: 6) {
            Menu {
                Button("Split Right") { workspace.focus(id, model: model); workspace.split(.right, pane: id); model.setPaneFocus(nil) }
                    .disabled(!header.canSplitRight)
                Button("Split Below") { workspace.focus(id, model: model); workspace.split(.bottom, pane: id); model.setPaneFocus(nil) }
                    .disabled(!header.canSplitBelow)
                Divider()
                Button(header.maximized ? "Show All Panes" : "Maximize Pane") {
                    workspace.focus(id, model: model); workspace.focusedOnly.toggle()
                }
                Button("Close Pane") { workspace.close(id, model: model) }
            } label: {
                HStack(spacing: 6) {
                    if assignment != nil {
                        if case .browser = assignment { Image(systemName: "globe").font(.system(size: 11)) }
                        else { ChatProviderIcon(presentation: header.presentation, size: 13) }
                    }
                    Text(header.title).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                }
                .foregroundStyle(header.focused ? Semantic.ink : Semantic.secondaryInk)
            }
            // A plain button-style menu keeps the label as drawn, so the
            // unfocused pane's name can recede; a borderless one restyles it.
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Pane: " + header.title)
            .help("Pane actions")
            Spacer(minLength: 4)
            Button { workspace.focus(id, model: model); workspace.focusedOnly.toggle() } label: {
                Image(systemName: header.maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11)).frame(width: 22, height: 22).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk)
                .help(header.maximized ? "Show all panes (⌃⌥⌘F)" : "Maximize pane (⌃⌥⌘F)")
                .accessibilityLabel(header.maximized ? "Show all panes" : "Maximize pane")
            Button { workspace.close(id, model: model) } label: {
                Image(systemName: "xmark").font(.system(size: 11)).frame(width: 22, height: 22).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk)
                .help("Close pane (⌥⌘W)").accessibilityLabel("Close pane")
        }
        .padding(.leading, 12).padding(.trailing, 8).frame(height: 32).contentShape(Rectangle())
        .onTapGesture { workspace.focus(id, model: model) }
    }

    private func paneTitle(_ assignment: ChatPaneAssignment?, chat: ChatSummary?) -> String {
        switch assignment {
        case .chat: return chat?.title ?? "Chat"
        case .browser: return "Browser"
        case nil: return "New pane"
        }
    }
    private var pickerBrowser: String? {
        model.selectedID.flatMap { chat in workspace.browserPane(for: chat) == nil ? chat : nil }
    }
    private func picker(_ pane: UUID) -> some View {
        return ChatWelcome(model: model,
            open: { workspace.drop(chat: $0, pane: pane, zone: .center, model: model) },
            newChat: { workspace.focus(pane, model: model); model.newChat() },
            openBrowser: pickerBrowser.map { chat in
                { workspace.layout.assignBrowser(paneID: pane, surface: chat); workspace.focus(pane, model: model) }
            })
    }
}
