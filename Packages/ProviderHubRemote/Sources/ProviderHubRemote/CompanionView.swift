import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

/// A remote session, on the main thread. Views observe what they read of it,
/// so a view that reads the draft or the rows redraws with every key or every
/// piece of a reply: read those where they are shown and nowhere above.
/// (`ObservableObject` publishes nothing here; it lets a view hold the model
/// as `@ObservedObject`.)
@Observable public final class CompanionModel: ObservableObject {
    public let store = CompanionFeed()
    public var draft = "" { didSet { weighDraft() } }
    public var confirmCode: String?
    public var status = "Not paired"
    /// The Mac address the connection reached; nil while it tries them all.
    public private(set) var address: String?
    public var selectedChatID: String? {
        didSet {
            if let oldValue { drafts[oldValue] = draft }
            draft = selectedChatID.flatMap { drafts[$0] } ?? ""
            findSelectedChat(); weighDraft()
            if oldValue != selectedChatID, !selectionBound { updateTurnClock(resumed: false) }
        }
    }
    /// The selected chat's row in the Mac's list, which changes as the chat
    /// works, and whether there is one, which seldom does.
    public private(set) var selectedChat: RemoteChat?
    public private(set) var hasSelectedChat = false
    @ObservationIgnored private var drafts: [String: String] = [:]
    @ObservationIgnored private var pendingDrafts: [String: (String, String)] = [:] { didSet { weighDraft() } }
    @ObservationIgnored var pendingControls: [String: CheckedContinuation<RemoteValue, Error>] = [:]
    public var attachmentDrafts: [String: [RemoteDraftAttachment]] = [:] { didSet { weighDraft() } }
    public var attachmentSending = false { didSet { weighDraft() } }
    /// Text or files in the composer.
    public private(set) var hasDraft = false
    /// Something to send that is not already on its way to the Mac.
    private var draftReady = false
    public var uploadProgress = ""
    public var composeNotice = ""
    public var historyLoading = false
    public var downloadedFiles: [String: URL] = [:]
    public var fullModelCatalogue: [RemoteValue] = []
    public var attachmentThumbnails: [String: Data] = [:]
    var activityJumpID: String?
    var activityJumpToken = 0
    /// When the selected chat's open run began, for the composer's turn clock.
    public private(set) var turnStartedAt: Date?
    @ObservationIgnored private var turnChatID: String?
    /// Snapshots received, so a refresh can tell when the one it asked for lands.
    @ObservationIgnored private var snapshots = 0
    @ObservationIgnored var fileDownloads = Set<String>()
    @ObservationIgnored var loadingThumbnails = Set<String>()
    @ObservationIgnored public weak var link: CompanionLink?
    public var pairingText = ""
    /// The lanes last read, and what they were read from (CompanionLanesModel).
    @ObservationIgnored var lanesRead: (key: CompanionLanesKey, lanes: CompanionLanes)?
    private let connection: CompanionTransport
    private let preferences: UserDefaults
    @ObservationIgnored private var resumeEnabled = true
    public var isConnected: Bool { status == "Connected" }
    public var canSend: Bool { isConnected && hasSelectedChat && !runIsOpen && draftReady }
    /// A draft typed during a run is an update that steers it, as the Mac's
    /// composer sends it. Hosts before extension 5 take sends between turns only.
    public var steeringAvailable: Bool { store.panel("extensionVersion").int >= 5 }
    public var canSteer: Bool {
        isConnected && hasSelectedChat && runIsOpen && steeringAvailable && selectionBound && !store.selectedInterrupting && draftReady
    }
    /// Every key passes here. The composer's buttons read the two answers and
    /// not the draft, so they redraw when an answer changes and not with each key.
    private func weighDraft() {
        let some = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(attachmentDrafts[selectedChatID ?? ""] ?? []).isEmpty
        let ready = some && !attachmentSending && !pendingDrafts.values.contains(where: { $0.0 == selectedChatID && $0.1 == draft })
        if hasDraft != some { hasDraft = some }
        if draftReady != ready { draftReady = ready }
    }
    private func findSelectedChat() {
        let chat = store.chat(selectedChatID)
        if selectedChat != chat { selectedChat = chat }
        if hasSelectedChat != (chat != nil) { hasSelectedChat = chat != nil }
    }

    public init(preferences: UserDefaults = .standard, transport: CompanionTransport? = nil) {
        self.preferences = preferences
        let native = transport == nil ? RemoteConnection() : nil
        connection = transport ?? native!
        link = connection
        native?.onStatus = { [weak self] status, code in
            DispatchQueue.main.async {
                // Said again after every message.
                if self?.status != status { self?.status = status }
                if self?.confirmCode != code { self?.confirmCode = code }
                if status.hasPrefix("Disconnected") || status.hasPrefix("Command failed") {
                    self?.pendingDrafts.removeAll()
                    if let self {
                        let pending = self.pendingControls; self.pendingControls.removeAll()
                        for continuation in pending.values { continuation.resume(throwing: RemoteControlFailure.rejected("Disconnected; reconnect and inspect before retrying. Your draft is retained.")) }
                    }
                }
            }
        }
        native?.onMessage = { [weak self] message in
            DispatchQueue.main.async { self?.receiveRemote(message) }
        }
        native?.onAddress = { [weak self] address in
            DispatchQueue.main.async { if self?.address != address { self?.address = address } }
        }
        native?.onPairing = { [weak self] text in
            DispatchQueue.main.async { self?.keep(pairing: text) }
        }
        pairingText = preferences.string(forKey: "remote-bootstrap") ?? ""
    }

    /// Saves what the connection learned about the paired Mac: the address
    /// that reached it, tried first next time, and the addresses it listens
    /// on now. Only over a pairing with that same Mac, and an unsaved edit in
    /// the pairing field stays as it is.
    func keep(pairing text: String) {
        guard let saved = preferences.string(forKey: "remote-bootstrap"),
              let old = try? RemoteBootstrap.decodePairingText(saved),
              let new = try? RemoteBootstrap.decodePairingText(text), new.isSameMac(as: old) else { return }
        if pairingText == saved { pairingText = text }
        preferences.set(text, forKey: "remote-bootstrap")
    }

    /// The address in use, or while there is none every address the saved
    /// pairing names, for the connection status. Nil when nothing is paired.
    public var addressSummary: String? {
        if let address { return address }
        return (try? RemoteBootstrap.decodePairingText(preferences.string(forKey: "remote-bootstrap") ?? ""))?
            .addresses.joined(separator: ", ")
    }

    private func take(_ message: [String: Any]) throws {
        defer { findSelectedChat() }
        try store.receive(message)
    }

    func receiveRemote(_ message: [String: Any]) {
        do {
            try take(message)
            if message["method"] as? String == "session.ack", let params = message["params"] as? [String: Any],
               let id = params["requestId"] as? String, let continuation = pendingControls.removeValue(forKey: id) {
                if params["ok"] as? Bool == true {
                    continuation.resume(returning: RemoteValue(json: params["result"] ?? [String: Any]()))
                } else { continuation.resume(throwing: RemoteControlFailure.rejected(params["error"] as? String ?? "The Mac rejected this action")) }
            }
            if message["method"] as? String == "session.ack",
               let params = message["params"] as? [String: Any],
               let id = params["requestId"] as? String,
               let (chat, text) = pendingDrafts.removeValue(forKey: id),
               params["ok"] as? Bool == true {
                if drafts[chat] == text { drafts[chat] = "" }
                if selectedChatID == chat && draft == text { draft = "" }
            }
            if message["method"] as? String == "session.snapshot" {
                snapshots += 1
                let saved = selectedChat?.id
                let next = saved ?? store.selectedID ?? store.chats.first?.id
                selectedChatID = next
                // A full snapshot restores presentation, not the server's
                // remote subscription. Rebind even when both IDs match so
                // controls and live activity are admitted after a reconnect.
                if let next { select(next) }
            } else if message["method"] as? String == "session.delta",
                      let event = (message["params"] as? [String: Any])?["event"] as? [String: Any],
                      ["selected", "snapshot"].contains(event["event"] as? String ?? ""),
                      let next = store.selectedID {
                if selectedChat == nil {
                    selectedChatID = next
                }
                if next == selectedChatID {
                    requestControls(next)
                }
            }
            if store.takeSnapshotRequest() { connection.snapshot() }
            if selectedChatID != nil, selectedChat == nil,
               let replacement = store.selectedID, store.chats.contains(where: { $0.id == replacement }) {
                selectedChatID = replacement
                requestControls(replacement)
            }
            let delta = (message["params"] as? [String: Any])?["event"] as? [String: Any]
            updateTurnClock(resumed: message["method"] as? String == "session.snapshot" ||
                ["selected", "snapshot"].contains(delta?["event"] as? String ?? ""))
        } catch { status = "Invalid server event" }
    }

    /// Use the host's clock even if it arrives after an older-host estimate.
    private func updateTurnClock(resumed: Bool) {
        guard runIsOpen, let chat = selectedChatID, store.selectedID == chat else {
            if turnStartedAt != nil { turnStartedAt = nil }
            turnChatID = nil; return
        }
        if let started = store.selectedTurnStartedAt {
            if turnStartedAt != started { turnStartedAt = started }
            turnChatID = chat
            return
        }
        // Older hosts can only supply an estimate from the transcript or receipt time.
        guard turnStartedAt == nil || turnChatID != chat else { return }
        turnChatID = chat
        let opened = resumed ? store.visibleEntries.last(where: { $0.role == "user" })?.time.map(Date.init(timeIntervalSince1970:)) : nil
        turnStartedAt = min(opened ?? Date(), Date())
    }

    /// "Connecting" or "Offline" while the Mac is out of reach; nil when it is
    /// connected or was never paired. A live connection needs no label.
    public var connectionPhase: String? {
        if isConnected || status == "Not paired" { return nil }
        return status.contains("onnecting") || status.hasPrefix("Compare code") ? "Connecting" : "Offline"
    }

    /// The selected chat's approval mode, read once: the Mac's configuration
    /// first, the recent-list summary (which may lag it) as a fallback.
    public var approvalMode: String {
        let configured = selectionBound ? configuration["approvalMode"].text : ""
        return configured.isEmpty ? selectedChat?.approvalMode ?? "manual" : configured
    }
    /// Workspace selection stays idle-only; model, effort, speed, and approval
    /// mode can change mid-turn on hosts that support live solo edits.
    public var configurable: Bool {
        isConnected && controlSurfaceAvailable && selectionBound && !runIsOpen && !configuration["busy"].flag
    }
    public var canEditSettings: Bool {
        isConnected && controlSurfaceAvailable && selectionBound && !store.selectedInterrupting
    }

    public func connect() {
        do { _ = try RemoteBootstrap.decodePairingText(pairingText) }
        catch { status = error.localizedDescription; return }
        resumeEnabled = true
        preferences.set(pairingText, forKey: "remote-bootstrap")
        if preferences === UserDefaults.standard, let saved = try? RemoteBootstrap.decodePairingText(pairingText),
           !SavedComputers.shared.computers.contains(where: { $0.pairing.macIdentityPubKey == saved.macIdentityPubKey }) {
            _ = try? SavedComputers.shared.add(name: saved.host, pairingText: pairingText)
        }
        connection.connect(text: pairingText)
    }
    public func connect(scannedCode: String) {
        do { _ = try RemoteBootstrap.decodePairingText(scannedCode) }
        catch { status = error.localizedDescription; return }
        pairingText = scannedCode
        connect()
    }
    public func disconnect() {
        resumeEnabled = false
        connection.disconnect()
    }
    /// Resume the pinned Mac endpoint, not an unsubmitted edit in the pairing
    /// field. Keychain identity and Mac allowlist decide trust as before.
    public func resumeSavedConnection() {
        guard resumeEnabled, !isConnected,
              let saved = preferences.string(forKey: "remote-bootstrap"),
              (try? RemoteBootstrap.decodePairingText(saved)) != nil else { return }
        connection.connect(text: saved)
    }
    public func select(_ id: String) {
        if id != selectedChatID { store.clearNotices() }
        selectedChatID = id
        link?.send(RemoteCommand(method: "chat.select", requestId: UUID().uuidString, chat: id))
    }
    /// Pull to refresh: asks the Mac for everything again, as a missed update
    /// does, and returns when that snapshot lands or after a few seconds
    /// without one.
    @MainActor public func refreshSnapshot() async {
        guard isConnected else { return }
        let before = snapshots
        connection.snapshot()
        for _ in 0..<40 where snapshots == before { try? await Task.sleep(nanoseconds: 100_000_000) }
    }
    private func requestControls(_ id: String) {
        guard controlSurfaceAvailable else { return }
        var command = RemoteCommand(method: "chat.control", requestId: UUID().uuidString, chat: id)
        command.action = "remote_inspect"; command.arguments = [:]
        link?.send(command)
    }

    public func apply(method: String, snapshot: RemoteSnapshot? = nil, delta: RemoteDelta? = nil, requestId: String? = nil, ok: Bool? = nil) {
        store.apply(method: method, snapshot: snapshot, delta: delta, requestId: requestId, ok: ok)
        findSelectedChat()
        if selectedChatID == nil { selectedChatID = store.chats.first?.id }
    }

    /// Sends between turns; during a run, steers it with the draft instead.
    public func sendDraft() {
        let steer = runIsOpen
        guard steer ? canSteer : canSend else { return }
        if !(attachmentDrafts[selectedChatID ?? ""] ?? []).isEmpty {
            Task { @MainActor in await sendWithAttachments(steer: steer) }
            return
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let chat = selectedChatID, !text.isEmpty else { return }
        let id = UUID().uuidString
        pendingDrafts[id] = (chat, draft)
        store.clearNotices(); composeNotice = ""
        var command = RemoteCommand(method: steer ? "chat.steer" : "chat.send", requestId: id, chat: chat, text: text)
        let chips = mentionChips(in: text)
        if !chips.isEmpty { command.mentions = chips }
        link?.send(command)
    }

    public func stop() {
        guard let chat = selectedChatID else { return }
        link?.send(RemoteCommand(method: "chat.stop", requestId: UUID().uuidString, chat: chat))
    }

    /// `shown` is the approval on the card: never one that has just replaced it.
    public func decide(_ allow: Bool, on shown: RemoteApproval? = nil) {
        guard let approval = shown ?? store.approval, let chat = approval.chat else { return }
        link?.send(RemoteCommand(method: "chat.approve", requestId: UUID().uuidString, chat: chat, approvalId: approval.id, allow: allow))
    }
    public func answerQuestion(_ question: RemoteQuestion, chat: String, answers: [String: [String]], dismiss: Bool) {
        guard isConnected else { return }
        var command = RemoteCommand(method: "chat.answer_question", requestId: UUID().uuidString, chat: chat)
        command.questionId = question.id; command.answers = answers; command.dismiss = dismiss
        link?.send(command)
    }
}

/// The whole screen. It reads what decides which panes there are; each pane
/// reads its own part of the model, so a reply streaming into the transcript
/// or a key typed in the composer redraws that pane alone.
@MainActor
public struct CompanionView: View {
    var model: CompanionModel
    @State private var scanning = false
    @State private var settings = false
    @State private var scanAfterSettings = false
    @State private var computersAfterSettings = false
    @State private var chatList = false
    @State private var inspector = false
    @State private var inspectorTab: RemoteInspectorTab = .agents
    @State private var showingPermissionConfirmation = false
    @State private var creatingChat = false
    @State private var tasksOpen = false
    @State private var tasksChat: String?
    @State private var importingFiles = false
    #if os(iOS)
    @State private var photos: [PhotosPickerItem] = []
    #endif
    @State private var showingPhotos = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewWidth: CGFloat = 0
    @AppStorage("companionAppearance") private var appearance = "system"
    @AppStorage("companionSurface") private var surfaceStyle = "solid"
    @AppStorage("companionRailVisible") private var railVisible = true
    /// The chat as one row an agent in place of its transcript.
    @AppStorage("companionLanes") private var lanesOn = false

    var computerName: String?
    var openComputers: (() -> Void)?
    public init(model: CompanionModel, computerName: String? = nil, openComputers: (() -> Void)? = nil) {
        self.model = model; self.computerName = computerName; self.openComputers = openComputers
    }
    private var hostName: String {
        let name = model.store.panel("options")["host"]["name"].text
        return computerName ?? (name.isEmpty ? "Paired Mac" : name)
    }

    public var body: some View {
        // Read here rather than in the closures below, so this view follows
        // them whichever way a release of SwiftUI tracks a closure.
        let hasChats = model.store.hasChats, chatOpen = model.hasSelectedChat, phase = model.connectionPhase
        let outdated = model.isConnected && !model.extendedControlsAvailable, host = hostName
        GeometryReader { geometry in
            let fits = CompanionFit.showsRail(geometry.size.width), rail = fits && railVisible && hasChats
            let inspecting = !horizontalInspectorIsSheet && inspector && chatOpen, inspectorWidth = min(370, geometry.size.width * 0.32)
            // With a pane beside it, the middle one is told what is left. Left to
            // find that out, the stack asks it for its size with no width and with
            // endless width too, and every row of the transcript is laid out for each.
            let beside = rail || inspecting
            let middle = max(0, geometry.size.width - (rail ? CompanionFit.rail + 1 : 0) - (inspecting ? inspectorWidth + 1 : 0))
            HStack(spacing: 0) {
                if rail {
                    sidebar.frame(width: CompanionFit.rail)
                    CompanionTheme.hairline.frame(width: 1)
                }
                VStack(spacing: 0) {
                    CompanionHeader(model: model, rail: fits, compact: CompanionFit.compact(geometry.size.width), railVisible: $railVisible, lanesOn: $lanesOn, inspector: $inspector,
                                    showChats: { chatList = true }, newChat: { creatingChat = true }, openTasks: { tasksOpen = true },
                                    openSettings: { settings = true }, inspect: { inspectorTab = $0; inspector = true })
                    if outdated {
                        Text("Update the Mac host to enable older messages, attachments, new chats and Blackboard.")
                            .font(.caption).foregroundStyle(.orange).padding(.horizontal, 18).padding(.bottom, 8)
                    }
                    // The connection only shows when it is missing, and then
                    // as one quiet line: the chat stays readable under it.
                    if chatOpen, let phase {
                        HStack(spacing: 6) {
                            if phase == "Connecting" { ProgressView().controlSize(.mini) }
                            else { Circle().fill(CompanionTheme.secondary).frame(width: 6, height: 6) }
                            Text(phase == "Connecting" ? "Connecting…" : "Offline").font(.caption)
                        }.foregroundStyle(CompanionTheme.secondary).frame(maxWidth: .infinity).padding(.vertical, 5)
                            .background(CompanionTheme.raised).accessibilityElement(children: .combine)
                    }
                    CompanionTheme.hairline.frame(height: 1)
                    // One sheet of paper from the header rule to the bottom
                    // edge, as on the Mac: the live strip and the composer sit
                    // on the transcript rather than on a band under a hard edge.
                    Group {
                        if chatOpen {
                            CompanionChatColumn(model: model, window: geometry.size, lanesOn: $lanesOn,
                                hostName: host, computers: openComputers,
                                attachFiles: { importingFiles = true }, attachPhotos: { showingPhotos = true },
                                choosePermission: choosePermission, showChanges: { inspectorTab = .changes; inspector = true })
                        } else {
                            CompanionWelcome(model: model, newChat: { creatingChat = true }, openTasks: { tasksOpen = true }, scan: scan)
                        }
                    }
                    .background(CompanionTheme.pane(.transcript, surfaceStyle: surfaceStyle).ignoresSafeArea(edges: .bottom))
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(width: beside ? middle : nil, height: beside ? geometry.size.height : nil)
                if inspecting {
                    CompanionTheme.hairline.frame(width: 1)
                    CompanionInspector(model: model, tab: $inspectorTab, viewInTasks: viewInTasks).frame(width: inspectorWidth)
                }
            }
            .onChange(of: geometry.size.width, initial: true) { _, width in viewWidth = width }
        }
        .foregroundStyle(CompanionTheme.ink)
        .background {
            if surfaceStyle == "glass" { Rectangle().fill(.ultraThinMaterial).ignoresSafeArea() }
            else { CompanionTheme.surface.ignoresSafeArea() }
        }
        .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { model.resumeSavedConnection() }
        }
        .task(id: "\(model.isConnected)-\(model.store.panel("extensionVersion").int)") {
            if model.isConnected && model.controlSurfaceAvailable { await model.refreshRemoteOptions() }
            // The board's panel follows every change once subscribed (extension 7).
            model.subscribeTasks()
        }
        .sheet(isPresented: $creatingChat) { CompanionNewChat(model: model) }
        .sheet(isPresented: $tasksOpen, onDismiss: { tasksChat = nil }) {
            CompanionTasksView(model: model, initialChat: tasksChat) { chat in model.select(chat) }
        }
        .fileImporter(isPresented: $importingFiles, allowedContentTypes: [.image, .pdf, .text, .sourceCode, .json, .data], allowsMultipleSelection: true) { result in
            do {
                for url in try result.get() {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let values = try url.resourceValues(forKeys: [.fileSizeKey])
                    guard (values.fileSize ?? 0) <= 8 * 1024 * 1024 else { throw RemoteControlFailure.rejected("Choose files under 8 MiB") }
                    try model.addAttachment(name: url.lastPathComponent, data: Data(contentsOf: url))
                }
            } catch { model.composeNotice = error.localizedDescription }
        }
        #if os(iOS)
        .photosPicker(isPresented: $showingPhotos, selection: $photos, maxSelectionCount: 8, matching: .images)
        .onChange(of: photos) { _, selected in
            Task { @MainActor in
                for item in selected {
                    do {
                        guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                        guard let image = UIImage(data: data), let jpeg = image.jpegData(compressionQuality: 0.88) else { throw RemoteControlFailure.rejected("This photo could not be decoded") }
                        try model.addAttachment(name: "Photo-\(UUID().uuidString.prefix(8)).jpg", data: jpeg)
                    } catch { model.composeNotice = error.localizedDescription }
                }
                photos = []
            }
        }
        #endif
        .sheet(isPresented: $chatList) {
            NavigationStack {
                CompanionChatList(model: model) { chatList = false }
                    .navigationTitle("Chats").companionInlineTitle()
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { chatList = false } } }
            }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $settings, onDismiss: {
            if scanAfterSettings { scanAfterSettings = false; scanning = true }
            else if computersAfterSettings { computersAfterSettings = false; openComputers?() }
        }) {
            CompanionSettings(model: model, appearance: $appearance, surfaceStyle: $surfaceStyle, scan: scan,
                              manageComputers: openComputers == nil ? nil : { computersAfterSettings = true; settings = false },
                              done: { settings = false })
        }
        .sheet(isPresented: Binding(get: { inspector && horizontalInspectorIsSheet }, set: { inspector = $0 }), onDismiss: {
            if tasksChat != nil { tasksOpen = true }
        }) {
            NavigationStack {
                CompanionInspector(model: model, tab: $inspectorTab, viewInTasks: viewInTasks)
                    .navigationTitle("Inspector").companionInlineTitle()
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { inspector = false } } }
            }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .confirmationDialog("Run tools without approval prompts?", isPresented: $showingPermissionConfirmation, titleVisibility: .visible) {
            Button("Use YOLO", role: .destructive) { model.configure(["approvalMode": .string("yolo")]) }
        } message: {
            Text("YOLO lets tools edit files and run commands on your Mac without asking first. This also applies to the Team.")
        }
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            PairingScannerView { text in
                scanning = false
                model.connect(scannedCode: text)
            }
        }
        #endif
    }

    /// The scanner cannot open over the settings sheet, so it waits for that to close.
    private func scan() {
        if settings { scanAfterSettings = true; settings = false }
        else { scanning = true }
    }
    private func viewInTasks(_ chat: String) {
        tasksChat = chat
        if horizontalInspectorIsSheet { inspector = false } else { tasksOpen = true }
    }

    private var horizontalInspectorIsSheet: Bool { !CompanionFit.inspectorBeside(viewWidth) }
    private func choosePermission(_ mode: String) {
        if mode == "yolo" { showingPermissionConfirmation = true }
        else { model.configure(["approvalMode": .string(mode)]) }
    }

    /// The iPad's rail. A phone shows the same list in a sheet.
    private var sidebar: some View {
        // A navigation stack of one screen: it is what gives the list its title and search field.
        NavigationStack {
            CompanionChatList(model: model).navigationTitle("Recents").companionInlineTitle()
        }.background(CompanionTheme.pane(.sidebar, surfaceStyle: surfaceStyle)).foregroundStyle(CompanionTheme.ink)
    }
}

/// The start of the app: how to pair, or what to open once paired.
struct CompanionWelcome: View {
    var model: CompanionModel
    var newChat: () -> Void
    var openTasks: () -> Void
    var scan: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                CompanionBrandMark().padding(.top, 36)
                VStack(spacing: 8) {
                    Text(model.isConnected ? "Your chats, here" : "Your Mac, within reach").font(.title2.weight(.semibold))
                    Text(model.isConnected ? "Start a chat here or on your Mac. It appears in both." : "Continue a conversation, check on work and answer approvals from your phone.")
                        .font(.callout).foregroundStyle(CompanionTheme.secondary).multilineTextAlignment(.center)
                }
                if model.isConnected { Button("New chat", action: newChat).buttonStyle(.borderedProminent) }
                if model.tasksAvailable { Button("Tasks board", action: openTasks).buttonStyle(.bordered) }
                if !model.isConnected { pairingSteps; CompanionPairingControls(model: model, scan: scan) }
                if !model.isConnected && !["Not paired", "Disconnected"].contains(model.status) {
                    Text(model.status + (model.addressSummary.map { "\n" + $0 } ?? ""))
                        .font(.caption).foregroundStyle(CompanionTheme.secondary).multilineTextAlignment(.center)
                }
            }.padding(22).frame(maxWidth: 440).frame(maxWidth: .infinity)
        }
    }

    /// What pairing takes, in the order it happens. Once the Mac's code has
    /// been scanned the first step is behind and the code is on screen.
    private var pairingSteps: some View {
        let scanned = model.confirmCode != nil
        return VStack(alignment: .leading, spacing: 14) {
            ForEach(Array([("Scan", "Open Devices in Provider Hub on your Mac and scan the QR code it shows."),
                           ("Compare", "Check that the six-digit code is the same on both screens."),
                           ("Approve", "Approve the pairing on your Mac.")].enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Group {
                        if index == 0 && scanned { Image(systemName: "checkmark").font(.caption2.weight(.bold)) }
                        else { Text("\(index + 1)").font(.caption.weight(.semibold)).monospacedDigit() }
                    }.foregroundStyle(CompanionTheme.secondary).frame(width: 24, height: 24).background(CompanionTheme.raised, in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.0).font(.subheadline.weight(.semibold))
                        Text(step.1).font(.footnote).foregroundStyle(CompanionTheme.secondary)
                    }
                }.accessibilityElement(children: .combine).accessibilityLabel("Step \(index + 1), \(step.0). \(step.1)")
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6)
    }
}

/// Scan or paste the Mac's code, and the code to compare once it answers.
private struct CompanionPairingControls: View {
    var model: CompanionModel
    var scan: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            #if os(iOS)
            Button(action: scan) {
                Label("Scan your Mac’s QR code", systemImage: "qrcode.viewfinder")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(CompanionTheme.surface)
                    .frame(maxWidth: .infinity, minHeight: 48).background(CompanionTheme.ink, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }.buttonStyle(.plain).companionHover(cornerRadius: 12)
            #endif
            DisclosureGroup("Use pairing text") {
                VStack(spacing: 10) {
                    TextField("Paste from Devices on your Mac", text: Binding(get: { model.pairingText }, set: { model.pairingText = $0 }), axis: .vertical)
                        .lineLimit(2...4).font(.system(.caption, design: .monospaced)).textFieldStyle(.plain)
                        .padding(12).background(CompanionTheme.raised, in: RoundedRectangle(cornerRadius: 8))
                    Button("Connect", action: model.connect).buttonStyle(.bordered).frame(maxWidth: .infinity, alignment: .trailing)
                }.padding(.top, 10)
            }.font(.subheadline).tint(CompanionTheme.secondary)
            if let code = model.confirmCode, !model.isConnected {
                VStack(spacing: 6) {
                    Text(code).font(.system(.title, design: .monospaced).weight(.semibold))
                    Text("Match this code and approve pairing on your Mac.").font(.caption).foregroundStyle(CompanionTheme.secondary)
                }.frame(maxWidth: .infinity).padding(.top, 4)
            }
            CompanionTheme.hairline.frame(height: 1)
            Text("The code carries every address your Mac listens on, and the app uses whichever it can reach. Away from home? Connect Tailscale on your iPhone and Mac to the same tailnet and turn on the Mac’s Tailscale address in Devices. Keep Provider Hub running on your Mac.")
                .font(.caption).foregroundStyle(CompanionTheme.secondary)
        }.padding(16).companionCard(cornerRadius: CompanionTheme.panelRadius)
    }
}

/// The connection, and how the app looks.
private struct CompanionSettings: View {
    var model: CompanionModel
    @Binding var appearance: String
    @Binding var surfaceStyle: String
    var scan: () -> Void
    var manageComputers: (() -> Void)?
    var done: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Your Mac") {
                    if let manageComputers { Button("Manage computers…", action: manageComputers) }
                    LabeledContent("Connection", value: model.isConnected ? "Connected" : model.connectionPhase ?? "Not paired")
                    // The address in use, or every one being tried while none is.
                    if let address = model.addressSummary { LabeledContent("Address", value: address) }
                    let host = model.store.panel("options")["host"]
                    LabeledContent("Mac host", value: host["version"].text.isEmpty ? "Older host — update required for all controls" : host["version"].text + " (" + host["build"].text + ")")
                    LabeledContent("iOS companion", value: (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development") + " (" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "source") + ")")
                    if !model.extendedControlsAvailable { Text("Update the Mac host to use older messages, attachments, New Chat and Blackboard. Pairing is already saved; an update does not require pairing again.").font(.caption).foregroundStyle(.orange) }
                    if model.isConnected { Button("Disconnect", action: model.disconnect) }
                    else { CompanionPairingControls(model: model, scan: scan) }
                    Text("Provider keys and execution stay on your Mac. Remote actions use the chat’s existing approval mode.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Appearance") {
                    Picker("Theme", selection: $appearance) { Text("System").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark") }
                    Picker("Surface", selection: $surfaceStyle) { Text("Solid").tag("solid"); Text("Glass").tag("glass") }
                }
            }.navigationTitle("Settings").companionInlineTitle()
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", action: done) } }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
}

/// One row of controls with the chat's title between them. An open, connected
/// app needs no label saying so; a missing connection has its own line under
/// this one. A phone keeps the chat list, the switch to Lanes and New chat, and
/// the rest is under the title.
struct CompanionHeader: View {
    var model: CompanionModel
    /// The chat list has room beside the chat.
    var rail: Bool
    var compact: Bool
    @Binding var railVisible: Bool
    @Binding var lanesOn: Bool
    @Binding var inspector: Bool
    var showChats: () -> Void
    var newChat: () -> Void
    var openTasks: () -> Void
    var openSettings: () -> Void
    var inspect: (RemoteInspectorTab) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let chat = model.selectedChat, folded = compact && chat != nil
        HStack(spacing: 0) {
            if model.store.hasChats {
                Button { if rail { railVisible.toggle() } else { showChats() } } label: {
                    glyph("sidebar.left", alert: waitingElsewhere && !(rail && railVisible))
                }
                .companionHover().accessibilityLabel(rail && railVisible ? "Hide chats" : waitingElsewhere ? "Show chats, one is waiting on you" : "Show chats")
                .keyboardShortcut("s", modifiers: [.command, .control])
            }
            if !folded {
                newChatButton
                if model.tasksAvailable {
                    // A Team waiting on an approval is the board's one alert.
                    Button(action: openTasks) { glyph("checklist", alert: !(model.store.tasksBoard?.approvals.isEmpty ?? true)) }
                        .companionHover().accessibilityLabel("Tasks board").keyboardShortcut("t", modifiers: [.command, .shift])
                }
            }
            if folded { titleMenu } else {
                Text(chat?.title ?? "")
                    .font(.headline).lineLimit(1).truncationMode(.tail)
                    .padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }
            if chat != nil { lanesSwitch }
            if folded { newChatButton } else {
                if chat != nil {
                    Button { inspector.toggle() } label: { glyph("sidebar.right") }
                        .companionHover().accessibilityLabel(inspector ? "Hide inspector" : "Show inspector")
                        .keyboardShortcut("i", modifiers: [.command, .control])
                }
                Button(action: openSettings) { glyph("gearshape") }
                    .companionHover().accessibilityLabel("Connection and appearance settings")
            }
        }.buttonStyle(.plain).padding(.horizontal, 10)
    }

    private func glyph(_ symbol: String, alert: Bool = false) -> some View {
        Image(systemName: symbol).frame(width: 40, height: 40).contentShape(Rectangle())
            .overlay(alignment: .topTrailing) { if alert { Circle().fill(CompanionTheme.manual).frame(width: 7, height: 7).padding(8) } }
    }

    /// Another chat has stopped until its person answers.
    private var waitingElsewhere: Bool { model.store.chats.contains { $0.waiting && $0.id != model.selectedChatID } }

    @ViewBuilder private var newChatButton: some View {
        if model.isConnected {
            Button(action: newChat) { glyph("square.and.pencil") }
                .companionHover().accessibilityLabel("New chat").keyboardShortcut("n", modifiers: .command)
        }
    }

    /// The chat as lanes, or as its transcript. It is one choice for every
    /// chat, as the Mac's tab is.
    private var lanesSwitch: some View {
        Button { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { lanesOn.toggle() } } label: {
            glyph("rectangle.grid.1x2").foregroundStyle(lanesOn ? CompanionTheme.ink : CompanionTheme.secondary)
                .background(lanesOn ? CompanionTheme.selection : .clear, in: RoundedRectangle(cornerRadius: CompanionTheme.rowRadius, style: .continuous).inset(by: 3))
        }
        .companionHover().keyboardShortcut("l", modifiers: [.command, .control])
        .accessibilityLabel("Lanes").accessibilityHint("Shows one row for each agent in place of the transcript")
        .accessibilityAddTraits(lanesOn ? .isSelected : [])
    }

    /// A phone's title holds everything that is not used every minute: the
    /// inspector's pages, the Tasks board and Settings.
    private var titleMenu: some View {
        Menu {
            Section {
                ForEach(RemoteInspectorTab.allCases) { tab in
                    Button { inspect(tab) } label: { Label(tab.title, systemImage: tab.icon) }
                }
            }
            Section {
                if model.tasksAvailable { Button(action: openTasks) { Label("Tasks board", systemImage: "checklist") } }
                Button(action: openSettings) { Label("Settings", systemImage: "gearshape") }
            }
        } label: {
            HStack(spacing: 5) {
                Text(model.selectedChat?.title ?? "").font(.headline).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(CompanionTheme.secondary)
            }
            .padding(.horizontal, 6).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .accessibilityLabel(model.selectedChat?.title ?? "Chat").accessibilityHint("Shows the inspector, the Tasks board and Settings").accessibilityAddTraits(.isHeader)
    }
}

/// One chat, as its transcript or as lanes, down to its composer: one sheet of
/// paper, with the live strip, what waits on the user and the composer on it
/// rather than on a band under a hard edge. It reads no row itself; each view
/// under it reads its own part.
struct CompanionChatColumn: View {
    var model: CompanionModel
    /// What the app is given, less the keyboard; the header is in it too.
    var window: CGSize
    @Binding var lanesOn: Bool
    var hostName: String
    var computers: (() -> Void)?
    var attachFiles: () -> Void
    var attachPhotos: () -> Void
    var choosePermission: (String) -> Void
    var showChanges: () -> Void
    /// What the user has put away without settling it: a failure's card.
    @State private var cleared = Set<String>()
    /// The card brought forward by hand, by its own button or from its lane.
    @State private var raised: String?
    /// The composer grows with a long draft, its files and its notices.
    @State private var composerHeight: CGFloat = 150
    /// Held, not observed: only the composer redraws as a tag is typed.
    @State private var mentionMenu = CompanionMentionMenu()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            if let chat = model.selectedChat {
                if model.store.selectedID != chat.id {
                    VStack(spacing: 10) { ProgressView(); Text("Opening conversation…").font(.caption).foregroundStyle(CompanionTheme.secondary) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if lanesOn {
                    CompanionChatLanes(model: model, chat: chat, cleared: cleared, raised: $raised, write: write, show: show, showChanges: showChanges)
                        .id(chat.id).transition(.opacity)
                } else {
                    CompanionChatTranscript(model: model, chat: chat).id(chat.id).transition(.opacity)
                }
                CompanionChatNeeds(model: model, chat: chat, room: window.height - 45 - composerHeight, inLanes: lanesOn, cleared: $cleared, raised: $raised, write: write)
                CompanionComposer(model: model, chat: chat, window: window, mentionMenu: mentionMenu, hostName: hostName, computers: computers,
                                  attachFiles: attachFiles, attachPhotos: attachPhotos, choosePermission: choosePermission, showChanges: showChanges)
                    .background {
                        GeometryReader { slot in Color.clear.onChange(of: slot.size.height, initial: true) { _, height in composerHeight = height } }
                    }
            }
        }
    }

    /// Writes to one member from the composer.
    private func write(to lane: CompanionLane) {
        model.address(lane)
        mentionMenu.focus?()
    }

    /// Goes to a row in the transcript, which has to be there first.
    private func show(_ row: String) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { lanesOn = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { model.jumpToActivity(row) }
    }
}

/// The chat as lanes. It reads the rows and the panels, once for each change
/// of them (`CompanionModel.lanes`).
private struct CompanionChatLanes: View {
    var model: CompanionModel
    var chat: RemoteChat
    var cleared: Set<String>
    @Binding var raised: String?
    var write: (CompanionLane) -> Void
    var show: (String) -> Void
    var showChanges: () -> Void

    var body: some View {
        let rows = model.store.visibleEntries
        // An empty chat has no lanes to show: its invitation is the transcript's.
        if rows.isEmpty, !model.runIsOpen { CompanionChatTranscript(model: model, chat: chat) } else {
            let lanes = model.lanes, needs = model.needs(lanes, cleared: cleared)
            CompanionLanesView(lanes: lanes, prompt: rows.last { $0.role == "user" }?.text ?? "", activities: model.liveActivities,
                               models: model.models, changes: model.lastChanges, docked: Set(needs.compactMap(\.lane)),
                               actions: CompanionLaneActions(message: write, stop: model.stopMember, start: model.startMember, show: show, review: showChanges,
                                                             // As it stands at the tap: a lane does not redraw for a card that only replaced another.
                                                             raise: { lane in raised = model.needs(model.lanes, cleared: cleared).first { $0.lane == lane.id }?.id },
                                                             loadOlder: model.store.hasOlder && model.extendedControlsAvailable && !model.historyLoading
                                                                 ? { Task { @MainActor in await model.loadOlder() } } : nil),
                               refresh: { await model.refreshSnapshot() })
        }
    }
}

/// What is going on, and what waits on the user, from the same reading as the
/// lanes. Lanes say what everyone is doing themselves, and where there is
/// little room what waits comes first.
private struct CompanionChatNeeds: View {
    var model: CompanionModel
    var chat: RemoteChat
    var room: CGFloat
    var inLanes: Bool
    @Binding var cleared: Set<String>
    @Binding var raised: String?
    var write: (CompanionLane) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let lanes = model.lanes, needs = model.needs(lanes, cleared: cleared)
        if !inLanes, needs.isEmpty || room >= CompanionFit.tight { CompanionActivityStrip(model: model) }
        CompanionNeeds(needs: needs, lanes: lanes.lanes, models: model.models, accent: chat.providerAccent, enabled: model.isConnected, room: room, inLanes: inLanes,
                       actions: CompanionNeedActions(answer: { model.answerQuestion($0, chat: chat.id, answers: $1, dismiss: $2) }, decide: { model.decide($1, on: $0) },
                                                     reply: write, resume: model.startMember, give: model.giveTask, dismiss: { cleared.insert($0) }),
                       chosen: $raised)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: needs.map(\.id))
    }
}

/// The one view that reads the rows, so a piece of a reply redraws the
/// transcript and nothing round it.
private struct CompanionChatTranscript: View {
    var model: CompanionModel
    var chat: RemoteChat

    var body: some View {
        CompanionTranscript(model: model, entries: model.store.visibleEntries, chat: chat, connected: model.isConnected,
            models: model.models, members: model.members, fallbackRoute: String(model.configuration["choice"].text.split(separator: "|").first ?? ""),
            hasOlder: model.store.hasOlder && model.extendedControlsAvailable, firstInOrder: model.store.firstInOrder?.id, loadingOlder: model.historyLoading,
            loadOlder: { Task { @MainActor in await model.loadOlder() } }, turnSummaries: model.store.turnSummaries,
            runIsOpen: model.runIsOpen, activities: model.liveActivities, jumpEntryID: model.activityJumpID,
            jumpToken: model.activityJumpToken, workspace: model.configuration["workspace"].text,
            teamEnabled: model.team["enabled"].flag, dispatches: model.team["dispatches"].rows)
    }
}

/// The draft and the tools that act on it. It reads no row of the transcript,
/// only its field reads the draft (CompanionDraftField), and what a working
/// Team changes all the time is read by the small views that show it.
struct CompanionComposer: View {
    var model: CompanionModel
    var chat: RemoteChat
    var window: CGSize
    /// The column's, which starts a message to one member with it. Observed by
    /// the field and the list, not here.
    var mentionMenu: CompanionMentionMenu
    var hostName: String
    var computers: (() -> Void)?
    var attachFiles: () -> Void
    var attachPhotos: () -> Void
    var choosePermission: (String) -> Void
    var showChanges: () -> Void
    @State private var rosterOpen = false
    @State private var scheduleOpen = false
    @State private var choosingWorkspace = false
    @State private var dropTargeted = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let git = model.selectionBound ? CompanionGitSummary(model.store.panel("git")) : nil
        let folders = model.remoteWorkspaces
        return VStack(alignment: .leading, spacing: 8) {
            Group {
                if !model.composeNotice.isEmpty { Text(model.composeNotice).foregroundStyle(CompanionTheme.yolo).textSelection(.enabled) }
                if !model.uploadProgress.isEmpty { Text(model.uploadProgress) }
                // A plain reconnect is already said under the header and by the
                // placeholder; anything with a reason (an error, a pairing step)
                // keeps it here.
                if model.store.needsSnapshot || model.connectionPhase != nil && !["Connecting…", "Disconnected. Reconnecting…"].contains(model.status) {
                    Text(model.store.needsSnapshot ? "Refreshing after a missed update…" : model.status).lineLimit(2)
                } else if model.isConnected, let notice = model.store.notices.last {
                    Text(notice).lineLimit(2)
                }
            }.font(.caption).foregroundStyle(CompanionTheme.secondary).padding(.horizontal, 6)
            if model.scheduleAvailable, !model.scheduled.isEmpty {
                CompanionScheduledLine(model: model, accent: chat.providerAccent) { scheduleOpen = true }
            }
            if let git, !changesOnLine { CompanionGitPill(git: git, showChanges: showChanges) }
            // One card: the draft, then the tools that act on it. Nothing in
            // it comes or goes with the keyboard, so raising it moves the card
            // and changes nothing inside.
            VStack(alignment: .leading, spacing: 0) {
                if let files = model.attachmentDrafts[chat.id], !files.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(files) { file in
                                HStack(spacing: 6) {
                                    Image(systemName: "paperclip")
                                    Text(file.name).lineLimit(1)
                                    Button { model.removeAttachment(file.id, chat: chat.id) } label: {
                                        Image(systemName: "xmark.circle.fill").frame(width: 28, height: 28).contentShape(Rectangle()).padding(-6)
                                    }.buttonStyle(.plain).accessibilityLabel("Remove \(file.name)").disabled(model.attachmentSending)
                                }.font(.caption).padding(8).background(CompanionTheme.raised, in: RoundedRectangle(cornerRadius: CompanionTheme.rowRadius, style: .continuous))
                            }
                        }.padding(.horizontal, 12)
                    }.padding(.top, 12)
                }
                CompanionDraftField(model: model, chat: chat, menu: mentionMenu)
                    .accessibilityLabel("Message to \(chat.title)")
                    .padding(.horizontal, 14).padding(.top, 12)
                // On a narrow phone the solo model's effort and name give way first,
                // then the turn time and approval name. The Team stack fits its
                // marks to the remaining width in the compact row, and looks the
                // same whatever the solo model may show, so a Team leaves out the
                // two rows that would only be measured again. The row's height is
                // its own whatever is on offer; asked for at every height the
                // column tries, every row above would be measured each time.
                ViewThatFits(in: .horizontal) {
                    toolRow(chat, chip: .full, turnTime: true)
                    if !(model.selectionBound && model.store.hasTeam) {
                        toolRow(chat, chip: .name, turnTime: true)
                        toolRow(chat, chip: .mark, turnTime: true)
                    }
                    toolRow(chat, chip: .mark, turnTime: false)
                    toolRow(chat, chip: .mark, turnTime: false, approvalName: false)
                }.fixedSize(horizontal: false, vertical: true)
            }
                .overlay(alignment: .topLeading) {
                    CompanionMentionList(menu: mentionMenu, models: model.models, accent: chat.providerAccent)
                        .padding(.leading, 10)
                        .alignmentGuide(.top) { $0[.bottom] + 6 }
                }
                .modifier(CompanionElevation(cornerRadius: sizeClass == .compact ? 22 : 16,
                    rim: dropTargeted ? chat.providerAccent : CompanionTheme.composerRim, lineWidth: dropTargeted ? 2 : 0.5))
                .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { model.acceptAttachmentDrop($0, chat: chat.id) }
            if model.selectionBound {
                CompanionWorkspaceFooter(hostName: hostName, computers: computers,
                                         chooseWorkspace: model.canPickWorkspace ? { choosingWorkspace = true } : nil,
                                         workspace: model.configuration["workspace"].text, git: git, showChanges: changesOnLine ? showChanges : nil)
            }
        }.modifier(CompanionColumn()).padding(.top, 8).padding(.bottom, 10)
        .task(id: scenePhase == .active ? model.gitRefreshKey : nil) {
            if scenePhase == .active, model.gitRefreshKey != nil { model.control("git_status") }
        }
        .sheet(isPresented: $choosingWorkspace) {
            CompanionWorkspacePicker(rows: folders, selected: model.configuration["workspace"].text) { path in
                let owner = chat.id, expected = model.configuration["workspace"].text
                guard path != expected, model.selectedChatID == owner else { return }
                Task { @MainActor in
                    do {
                        let result = try await model.performControl("remote_workspace", ["workspace": .string(path), "expectedWorkspace": .string(expected)], chat: owner)
                        if model.selectedChatID == owner, !result["chat"].text.isEmpty { model.select(result["chat"].text) }
                    } catch { if model.selectedChatID == owner { model.composeNotice = error.localizedDescription } }
                }
            }
        }
        .sheet(isPresented: $rosterOpen) { CompanionRosterSheet(model: model) }
        .sheet(isPresented: $scheduleOpen) { CompanionScheduleSheet(model: model, accent: chat.providerAccent) }
    }

    /// Where a pill of its own would take room the chat needs, what has
    /// changed ends the line under the composer.
    private var changesOnLine: Bool { CompanionFit.compact(window.width) || CompanionFit.short(window.height) }

    /// The card's bottom row: attach, mention, the approval mode and how the
    /// last turn ended on the left; the roster chip, the turn time, the clock
    /// and send on the right.
    private func toolRow(_ chat: RemoteChat, chip: CompanionRosterChip.Detail, turnTime: Bool, approvalName: Bool = true) -> some View {
        HStack(spacing: 0) {
            if model.extendedControlsAvailable {
                Menu {
                    Button("Attach files…", action: attachFiles)
                    #if os(iOS)
                    Button(action: attachPhotos) { Label("Photo library", systemImage: "photo") }
                    #endif
                } label: { Image(systemName: "plus").font(.system(size: 17, weight: .medium)).frame(width: 38, height: 38).contentShape(Rectangle()) }
                    .companionHover().disabled(model.attachmentSending).accessibilityLabel("Add attachment")
            }
            CompanionMentionButton(model: model, menu: mentionMenu)
            approvalMenu(named: approvalName)
            CompanionRestingStatus(model: model)
            Spacer(minLength: 8)
            CompanionRosterChip(model: model, detail: chip) { rosterOpen = true }
            if !CompanionFit.narrow(window.width) { CompanionComposerContext(model: model).id(chat.id) }
            if turnTime, let started = model.turnStartedAt { CompanionTurnTime(startedAt: started).font(.footnote).padding(.horizontal, 6) }
            if model.scheduleAvailable {
                CompanionScheduleButton(model: model, accent: chat.providerAccent) { scheduleOpen = true }.padding(.trailing, 4)
            }
            if model.runIsOpen && model.steeringAvailable && model.hasDraft {
                // Typing during a run makes an update, as on the Mac:
                // Send steers the turn with it and Stop stays one tap away.
                Button { model.stop() } label: { composerGlyph("stop.fill", primary: false) }
                    .disabled(!model.isConnected).keyboardShortcut(".", modifiers: .command).accessibilityLabel("Stop this chat")
                    .padding(.trailing, 14)
                Button { CompanionHaptic.light.play(); model.sendDraft() } label: { composerGlyph("arrow.up", primary: true) }
                    .disabled(!model.canSteer).opacity(model.canSteer ? 1 : 0.35)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel("Send update").accessibilityHint("Interrupts the running turn with this message")
            } else {
                Button { if model.runIsOpen { model.stop() } else { CompanionHaptic.light.play(); model.sendDraft() } } label: {
                    composerGlyph(model.runIsOpen ? "stop.fill" : "arrow.up", primary: true)
                }.disabled(!model.isConnected || !model.runIsOpen && !model.canSend)
                    .opacity(!model.runIsOpen && !model.canSend ? 0.35 : 1)
                    .keyboardShortcut(model.runIsOpen ? KeyboardShortcut(".", modifiers: .command) : KeyboardShortcut(.return, modifiers: .command))
                    .accessibilityLabel(model.runIsOpen ? "Stop this chat" : "Send message")
            }
        }.buttonStyle(.plain).padding(.leading, 5).padding(.trailing, 9).padding(.bottom, 10)
    }

    /// A 32-point circle whose touch target is the 44 points around it.
    private func composerGlyph(_ symbol: String, primary: Bool) -> some View {
        Image(systemName: symbol).font(.system(size: symbol == "stop.fill" ? 12 : 15, weight: .bold))
            .foregroundStyle(primary ? CompanionTheme.surface : CompanionTheme.ink)
            .frame(width: 32, height: 32).background(primary ? CompanionTheme.ink : CompanionTheme.selection, in: Circle())
            .frame(width: 44, height: 44).contentShape(Rectangle()).padding(-6)
    }

    /// The approval mode in its state colour, as the Mac's composer shows it.
    /// It stays adjustable during a turn and falls back to a plain label while
    /// disconnected or interrupting.
    @ViewBuilder private func approvalMenu(named: Bool) -> some View {
        let mode = model.approvalMode, configurable = model.canEditSettings
        let label = HStack(spacing: 5) {
            Circle().fill(CompanionTheme.approvalColor(mode)).frame(width: 6, height: 6)
            if named { Text(CompanionTheme.approvalLabel(mode)).font(.footnote.weight(.medium)) }
            if configurable { Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)) }
        }.foregroundStyle(CompanionTheme.approvalColor(mode)).padding(.horizontal, 8).frame(height: 38).contentShape(Rectangle())
        if configurable {
            Menu {
                ForEach(["manual", "accept_edits", "yolo"], id: \.self) { option in
                    Button { choosePermission(option) } label: {
                        if option == mode { Label(CompanionTheme.approvalLabel(option), systemImage: "checkmark") }
                        else { Text(CompanionTheme.approvalLabel(option)) }
                    }
                }
            } label: { label }.companionHover().accessibilityLabel("Change chat permissions")
        } else {
            label.accessibilityElement(children: .ignore).accessibilityLabel("Approval mode: " + CompanionTheme.approvalLabel(mode))
        }
    }
}

/// The one view that reads the draft, so a key redraws the field and leaves
/// the composer round it as it is.
private struct CompanionDraftField: View {
    var model: CompanionModel
    var chat: RemoteChat
    var menu: CompanionMentionMenu

    var body: some View {
        // Read here so this view follows it; the field reads it through the binding.
        let _ = model.draft
        CompanionMentionField(text: Binding(get: { model.draft }, set: { model.draft = $0 }), placeholder: placeholder,
            enabled: model.isConnected && !model.store.needsSnapshot,
            mentions: model.mentionTargets, menu: menu,
            onAttachmentDrop: model.extendedControlsAvailable && !model.attachmentSending ? { model.acceptAttachmentDrop($0, chat: chat.id) } : nil)
    }

    private var placeholder: String {
        if let phase = model.connectionPhase { return phase == "Connecting" ? "Connecting…" : "Offline" }
        if model.team["enabled"].flag { return model.mentionTargets.isEmpty ? "Message the Team…" : "Message the Team, or @ a member…" }
        return "Message " + chat.displayModel + "…"
    }
}

/// Starts a tag at the caret, in a Team whose Mac takes them.
private struct CompanionMentionButton: View {
    var model: CompanionModel
    var menu: CompanionMentionMenu

    var body: some View {
        if !model.mentionTargets.isEmpty {
            Button { menu.begin?() } label: {
                Image(systemName: "at").font(.system(size: 16, weight: .medium)).frame(width: 38, height: 38).contentShape(Rectangle())
            }.companionHover().disabled(!model.isConnected).accessibilityLabel("Mention a Team member")
        }
    }
}

/// How the last turn of a solo chat ended, when it did not simply finish.
/// A run is the activity strip's to describe, in a Team and a solo chat
/// alike, and Ready is the absence of news.
private struct CompanionRestingStatus: View {
    var model: CompanionModel

    var body: some View {
        if let status {
            Text(status).font(.footnote).foregroundStyle(status == "Request failed" ? CompanionTheme.yolo : CompanionTheme.secondary)
                .lineLimit(1).padding(.leading, 4)
        }
    }

    private var status: String? {
        guard !model.team["enabled"].flag, !model.runIsOpen, model.selectionBound else { return nil }
        let status = model.store.selectedStatus
        return status.isEmpty || status == "Ready" ? nil : status
    }
}

/// The ring that shows how full the model's context is, or each member's.
private struct CompanionComposerContext: View {
    var model: CompanionModel

    var body: some View {
        if let context = model.composerContext, !context.seats.isEmpty {
            CompanionContextButton(context: context, models: model.models)
        }
    }
}

/// A chat's schedule opened from the list, once the Mac has the chat open too.
private struct CompanionOpenedSchedule: View {
    var model: CompanionModel
    var owner: RemoteChat

    var body: some View {
        if model.selectedChatID == owner.id, model.selectionBound {
            CompanionScheduleSheet(model: model, accent: owner.providerAccent)
        } else {
            ProgressView("Opening schedule…").presentationDetents([.medium])
        }
    }
}

/// The Mac's chats as its rail lists them: the provider's mark, the title, the
/// model and how the chat stands, and one mark for a run, a wait or a failure.
struct CompanionChatList: View {
    var model: CompanionModel
    /// Called once a chat has been chosen, so a sheet can close.
    var chosen: () -> Void = {}
    @State private var query = ""
    @State private var scheduleChat: RemoteChat?
    @State private var scheduledExpanded = true
    @AppStorage("companionSurface") private var surfaceStyle = "solid"

    var body: some View {
        // Newest message first: replies and helpers never move a row.
        let chats = RemoteChat.newestFirst(query.isEmpty ? model.store.chats
                                           : model.store.chats.filter { $0.title.localizedCaseInsensitiveContains(query) })
        ScrollView {
            LazyVStack(spacing: 2) {
                let scheduled = RemoteChat.scheduled(in: chats)
                if query.isEmpty, !scheduled.isEmpty {
                    DisclosureGroup("Scheduled", isExpanded: $scheduledExpanded) {
                        ForEach(scheduled) { chat in row(chat, opensSchedule: true) }
                    }.font(.subheadline).padding(.horizontal, 6)
                    Text("Recents").font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6).accessibilityAddTraits(.isHeader)
                }
                ForEach(chats) { row($0) }
                if chats.isEmpty && !query.isEmpty {
                    Text("No chat titles match.").font(.footnote).foregroundStyle(CompanionTheme.secondary).padding(.top, 24)
                }
            }.padding(.horizontal, 8).padding(.vertical, 8)
        }
        // The field stays in view under the title. Collapsed to the system's
        // search button, it opens wider than the iPad's rail and is cut off.
        #if os(iOS)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search chats")
        #else
        .searchable(text: $query, prompt: "Search chats")
        #endif
        .refreshable { await model.refreshSnapshot() }
        .sheet(item: $scheduleChat) { CompanionOpenedSchedule(model: model, owner: $0) }
        .onChange(of: model.selectedChatID) { _, chat in
            if let owner = scheduleChat, owner.id != chat { scheduleChat = nil }
        }
        .background(CompanionTheme.pane(.sidebar, surfaceStyle: surfaceStyle)).foregroundStyle(CompanionTheme.ink)
    }

    private func openSchedule(_ chat: RemoteChat) {
        if model.selectedChatID != chat.id { model.select(chat.id) }
        scheduleChat = chat
    }

    private func row(_ chat: RemoteChat, opensSchedule: Bool = false) -> some View {
        let selected = chat.id == model.selectedChatID
        let shape = RoundedRectangle(cornerRadius: CompanionTheme.rowRadius, style: .continuous)
        return HStack(spacing: 0) {
            Button {
                if opensSchedule && model.isConnected && model.scheduleAvailable { openSchedule(chat) }
                else { model.select(chat.id); chosen() }
            } label: {
                HStack(spacing: 10) {
                    CompanionProviderMark(presentation: CompanionBranding.presentation(route: chat.route ?? "", label: chat.displayModel, models: model.models), size: 16)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(chat.title).font(.subheadline.weight(.medium)).lineLimit(1)
                        // How the chat stands, its age and its banked messages never
                        // give way, as the Mac rail's do not: the model truncates first,
                        // and a chat that waits on the user says only that.
                        // The age keeps its own time, so an idle list does not show a stale one.
                        // It counts from the user's last message, the list's order.
                        HStack(spacing: 0) {
                            if !chat.waiting { Text(chat.displayModel).lineLimit(1) }
                            if let standing = chat.standing { Text((chat.waiting ? "" : " · ") + standing).fixedSize() }
                            if let listed = chat.listTime {
                                TimelineView(.everyMinute) { _ in Text(" · " + ChatRailTime.short(Date(timeIntervalSince1970: listed))).fixedSize() }
                            }
                        }.font(.caption).foregroundStyle(CompanionTheme.secondary)
                    }
                    Spacer(minLength: 0)
                    if chat.waiting {
                        Image(systemName: chat.pendingApproval ? "hand.raised.fill" : "questionmark.circle.fill").symbolRenderingMode(chat.pendingApproval ? .monochrome : .palette).font(.footnote).foregroundStyle(chat.pendingApproval ? CompanionTheme.manual : .white, CompanionTheme.manual)
                            .accessibilityLabel(chat.pendingApproval ? "Needs your approval" : "Has a question for you")
                    } else if chat.running {
                        ProgressView().controlSize(.small).tint(chat.providerAccent).accessibilityLabel("Working")
                    } else if chat.status == "error" {
                        Image(systemName: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(CompanionTheme.yolo).accessibilityLabel("Failed")
                    }
                }.padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(shape)
            }
            if (chat.scheduledCount ?? 0) > 0 {
                Button { openSchedule(chat) } label: {
                    CompanionScheduledMark(chat: chat).frame(minWidth: 44, minHeight: 44)
                }.disabled(!model.isConnected || !model.scheduleAvailable)
                    .accessibilityLabel("Manage scheduled messages in " + chat.title)
            }
        }.background(selected ? CompanionTheme.selection : .clear, in: shape)
            .overlay(alignment: .leading) {
                if selected { RoundedRectangle(cornerRadius: 1).fill(chat.providerAccent).frame(width: 2).padding(.vertical, 9) }
            }
            .buttonStyle(.plain).companionHover().accessibilityAddTraits(selected ? .isSelected : [])
    }
}
