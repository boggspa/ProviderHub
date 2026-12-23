import AppKit
import CryptoKit
import Foundation
import ProviderHubRemoteCore

/// Where a connection reports back. RemoteConnection has these already; the
/// demo host and the tests' transport provide the same five.
public protocol RemoteEvents: AnyObject {
    var onMessage: (([String: Any]) -> Void)? { get set }
    var onStatus: ((String, String?) -> Void)? { get set }
    var onState: ((String) -> Void)? { get set }
    var onAddress: ((String?) -> Void)? { get set }
    var onPairing: ((String) -> Void)? { get set }
}
extension RemoteConnection: RemoteEvents {}
public typealias RemoteTransport = CompanionTransport & RemoteEvents

private final class PaneTransport: RemoteTransport {
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    weak var connection: RemoteTransport?
    var onMessage: (([String: Any]) -> Void)?
    var onStatus: ((String, String?) -> Void)?
    var onState: ((String) -> Void)?
    var onAddress: ((String?) -> Void)?
    var onPairing: ((String) -> Void)?

    init(connection: RemoteTransport) { self.connection = connection }
    func connect(text: String) {}
    func disconnect() { send(RemoteCommand(method: "pane.close", requestId: UUID().uuidString)) }
    func snapshot() { send(RemoteCommand(method: "session.resume", requestId: UUID().uuidString)) }
    func send(_ command: RemoteCommand) {
        var command = command
        command.pane = id
        connection?.send(command)
    }
}

public struct RemoteFailure: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct DraftAttachment: Equatable {
    public var id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    public var name: String
    public var data: Data
}

/// The whole remote session, on the main thread: the connection to the Mac,
/// the store its events fill, which chat is selected and what is on its way.
/// It mirrors the iOS companion's CompanionModel rule for rule, with callbacks
/// where that uses async functions, because Big Sur has no concurrency runtime.
/// The Mac owns execution; nothing here runs a tool or holds a provider key.
public final class RemoteModel {
    public private(set) var store = CompanionStore()
    public private(set) var status = "Not paired"
    public private(set) var confirmCode: String?
    /// The connection's raw state ("preparing", "waiting(…)", "ready").
    public private(set) var linkState = ""
    /// The Mac address the connection reached; nil while it tries them all.
    public private(set) var address: String?
    /// When this attempt to reach the Mac began; nil once it is connected.
    public private(set) var connectingSince: Date?
    public private(set) var selectedChatID: String?
    public private(set) var composeNotice = ""
    private var queuedSettings: [String: [String: RemoteValue]] = [:]
    public private(set) var historyLoading = false
    public private(set) var attachmentDrafts: [String: [DraftAttachment]] = [:]
    public private(set) var attachmentSending = false
    public private(set) var uploadProgress = ""
    public private(set) var fullModelCatalogue: [RemoteValue] = []
    /// When the selected chat's open run began, for the turn clock.
    public private(set) var turnStartedAt: Date?
    /// The pairing in use; empty when this Mac is not paired.
    public private(set) var pairingText: String
    /// This pairing has reached its Mac at least once, so the code has been
    /// compared and approved and a later wait is only a reconnect.
    public private(set) var hasConnected: Bool
    /// Called after anything changes. The window coalesces these.
    public var onChange: (() -> Void)?

    private let transport: RemoteTransport
    private let preferences: UserDefaults
    private var panes: [String: RemoteModel] = [:]
    private var restorePanes = false
    private var paneAwaitingSnapshot = false
    private var drafts: [String: String] = [:]
    private var pendingDrafts: [String: (chat: String, text: String)] = [:]
    private var pendingControls: [String: (Result<RemoteValue, RemoteFailure>) -> Void] = [:]
    private var turnChatID: String?
    /// A pairing exists and the user has not disconnected.
    private var wantsConnection = false
    /// Held while a pairing is trying to reach its Mac. App Nap can stretch the
    /// redial timers of an app in the background to minutes, long enough to
    /// leave this Mac offline after Provider Hub on the other one is quit and
    /// opened again. The Mac may still go to sleep.
    private(set) var reconnecting: NSObjectProtocol?
    private var retryDelay: TimeInterval = 4
    private var retry: DispatchWorkItem?
    private var lastAttempt = Date.distantPast
    /// The Mac's workspaces and model catalogue are asked for once per connection.
    private var optionsRequested = false
    /// The Tasks board as the Mac last sent it (the global `tasks` panel). Kept
    /// here, since the store drops chat-less panels it does not know when
    /// another chat is selected.
    private(set) var tasksPanel: RemoteValue = .null

    static let pairingKey = "remote-bootstrap", connectedKey = "remote-reached"

    public init(transport: RemoteTransport? = nil, preferences: UserDefaults = .standard, deviceName: String? = nil) {
        self.preferences = preferences
        if let transport { self.transport = transport } else {
            let connection = RemoteConnection()
            connection.deviceRole = "mac-remote"
            connection.deviceNameOverride = deviceName
            self.transport = connection
        }
        pairingText = preferences.string(forKey: Self.pairingKey) ?? ""
        hasConnected = preferences.bool(forKey: Self.connectedKey)
        // The connection calls back on its own queue; everything here is main.
        self.transport.onStatus = { [weak self] status, code in
            DispatchQueue.main.async { self?.receive(status: status, code: code) }
        }
        self.transport.onMessage = { [weak self] message in
            DispatchQueue.main.async { self?.receive(message) }
        }
        self.transport.onState = { [weak self] state in
            DispatchQueue.main.async { self?.linkState = state; self?.changed() }
        }
        self.transport.onAddress = { [weak self] address in
            DispatchQueue.main.async { self?.address = address; self?.changed() }
        }
        self.transport.onPairing = { [weak self] text in
            DispatchQueue.main.async { self?.keep(pairing: text) }
        }
    }

    private func changed() {
        let trying = wantsConnection && !isConnected
        if trying, reconnecting == nil {
            reconnecting = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                 reason: "Reconnecting to Provider Hub on your Mac")
        } else if !trying, let activity = reconnecting {
            ProcessInfo.processInfo.endActivity(activity)
            reconnecting = nil
        }
        onChange?()
    }

    // MARK: Reading the session

    public var selectedChat: RemoteChat? { store.chatForCode(selectedChatID) }
    public var isConnected: Bool { status == "Connected" }
    public var isPaired: Bool { !pairingText.isEmpty }
    /// The Mac is showing the code and waiting for the user to approve it.
    public var awaitingApproval: Bool { status.hasPrefix("Compare code") }
    /// Whether the Mac's per-chat state is for the chat selected here yet.
    public var selectionBound: Bool { !paneAwaitingSnapshot && selectedChatID != nil && store.selectedID == selectedChatID }
    /// The chat's own run state once the Mac has bound it to this client;
    /// until then (just after a click) the recent-list summary for that chat.
    public var runIsOpen: Bool {
        selectionBound ? store.selectedBusy ?? selectedChat?.busy ?? false : selectedChat?.busy ?? false
    }
    public var configuration: RemoteValue { store.controls["configuration"] ?? .null }
    public var team: RemoteValue { store.controls["team"] ?? .null }
    public var members: [RemoteValue] { team["members"].rows }
    public var models: [RemoteValue] { fullModelCatalogue.isEmpty ? store.controls["models"]?.rows ?? [] : fullModelCatalogue }
    public var workspaces: [RemoteValue] { store.controls["options"]?["workspaces"].rows ?? [] }
    var extensionVersion: Int { store.controls["extensionVersion"]?.int ?? 0 }
    var canSplitChats: Bool { isConnected && extensionVersion >= 8 && !(transport is PaneTransport) }
    /// Rename and delete from the rail's menu reach any chat; the Mac needs extension 9 for them.
    var canChangeChatsFromRail: Bool { isConnected && extensionVersion >= 9 }

    /// Renames a chat from the rail's menu; `done` gets the Mac's refusal, if any.
    func renameChat(_ chat: String, title: String, done: @escaping (String?) -> Void = { _ in }) {
        guard canChangeChatsFromRail else { done("Update Provider Hub on your Mac to rename chats from here."); return }
        perform(RemoteChatRailCommand.rename(chat: chat, title: title)) { result in
            if case .failure(let error) = result { done(error.message) } else { done(nil) }
        }
    }

    /// Deletes a chat from the rail's menu, after the user confirms; `done` gets the Mac's refusal, if any.
    func deleteChat(_ chat: String, done: @escaping (String?) -> Void = { _ in }) {
        guard canChangeChatsFromRail else { done("Update Provider Hub on your Mac to delete chats from here."); return }
        perform(RemoteChatRailCommand.delete(chat: chat)) { result in
            if case .failure(let error) = result { done(error.message) } else { done(nil) }
        }
    }

    func openPane(chat: String) -> RemoteModel? {
        guard canSplitChats, panes.count < 3, store.chatForCode(chat) != nil else { return nil }
        let link = PaneTransport(connection: transport)
        let pane = RemoteModel(transport: link, preferences: preferences)
        pane.pairingText = pairingText
        pane.hasConnected = hasConnected
        pane.paneAwaitingSnapshot = true
        pane.receive(status: status, code: nil)
        panes[link.id] = pane
        pane.select(chat)
        return pane
    }

    func closePane(_ pane: RemoteModel) {
        guard let link = pane.transport as? PaneTransport, panes[link.id] === pane else { return }
        panes.removeValue(forKey: link.id)
        pane.disconnect()
        pane.receive(status: "Disconnected", code: nil)
    }

    func ownsPane(_ pane: RemoteModel) -> Bool { panes.values.contains { $0 === pane } }
    public var controlSurfaceAvailable: Bool { (store.controls["version"]?.int ?? 0) >= 1 }
    /// Older messages, attachments, new chats and the Blackboard.
    public var extendedControlsAvailable: Bool { extensionVersion >= 2 }
    /// Hosts before extension 4 ignore mention chips.
    public var mentionsAvailable: Bool { extensionVersion >= 4 }
    /// A draft typed during a run is an update that steers it, as the Mac's
    /// composer sends it. Hosts before extension 5 take sends between turns only.
    public var steeringAvailable: Bool { extensionVersion >= 5 }

    public var draft: String { selectedChatID.flatMap { drafts[$0] } ?? "" }
    /// Text or files in the composer.
    public var hasDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(attachmentDrafts[selectedChatID ?? ""] ?? []).isEmpty
    }
    /// Something to send that is not already on its way to the Mac.
    private var draftReady: Bool {
        hasDraft && !attachmentSending && !pendingDrafts.values.contains { $0.chat == selectedChatID && $0.text == draft }
    }
    public var canSend: Bool { isConnected && !paneAwaitingSnapshot && selectedChat != nil && !runIsOpen && draftReady }
    public var canSteer: Bool {
        isConnected && selectedChat != nil && runIsOpen && steeringAvailable && selectionBound && !store.selectedInterrupting && draftReady
    }

    /// "Connecting" or "Offline" while the Mac is out of reach; nil when it is
    /// connected or was never paired.
    public var connectionPhase: String? {
        if isConnected || status == "Not paired" { return nil }
        return status.contains("onnecting") || awaitingApproval ? "Connecting" : "Offline"
    }

    /// The selected chat's approval mode: the Mac's configuration first, the
    /// recent-list summary (which may lag it) as a fallback.
    public var approvalMode: String {
        let configured = selectionBound ? configuration["approvalMode"].text : ""
        return configured.isEmpty ? selectedChat?.approvalMode ?? "manual" : configured
    }
    /// Model, effort and approval mode change only between turns, as on the Mac.
    public var configurable: Bool {
        canChooseSettings && !runIsOpen && !configuration["busy"].flag
    }
    var canChooseSettings: Bool {
        isConnected && controlSurfaceAvailable && selectionBound && !store.needsSnapshot
    }

    var liveActivities: [Activity] {
        let transition = store.selectedInterrupting
            ? (["Stopping…", "Interrupting for your update…"].contains(store.selectedStatus) ? store.selectedStatus : "Stopping…") : nil
        return Activity.current(entries: store.visibleEntries, members: members, teamEnabled: team["enabled"].flag,
            busy: runIsOpen, transition: transition, authoritative: store.controls["activity"] ?? .null,
            soloName: selectedChat?.displayModel ?? "Assistant", soloRoute: selectedChat?.route ?? "")
    }

    /// Questions waiting on the user in the selected chat, oldest first.
    public var pendingQuestions: [RemoteQuestion] {
        guard selectionBound else { return [] }
        return store.visibleEntries.compactMap { $0.role == "question" ? $0.question : nil }.filter { $0.status == "pending" }
    }

    /// The newest thing worth telling the user: a local failure first, then
    /// what the Mac said.
    public var notice: String? {
        if !composeNotice.isEmpty { return composeNotice }
        if let chat = selectedChatID, queuedSettings[chat] != nil { return "Settings will apply when this chat is idle." }
        if store.needsSnapshot { return "Refreshing after a missed update…" }
        return isConnected ? store.notices.last : nil
    }

    var mentionTargets: [MentionTarget] {
        guard mentionsAvailable, team["enabled"].flag else { return [] }
        return members.compactMap { row in
            let id = row["id"].text, name = row["name"].text
            guard !id.isEmpty, !name.isEmpty else { return nil }
            let route = row["route"].text
            let brand = Branding.presentation(route: route, label: row["label"].text, models: models)
            return MentionTarget(id: id, name: name, route: route, label: brand.label, accentHex: brand.accentHex)
        }
    }

    func mentionChips(in text: String) -> [CompanionMentionChip] {
        guard mentionsAvailable else { return [] }
        return Mentions.resolve(text, members: mentionTargets).map(\.wire)
    }

    // MARK: Pairing and the connection

    /// Pairs with the Mac the text names. Returns what is wrong with the text, if anything.
    @discardableResult
    public func connect(text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        do { _ = try RemoteBootstrap.decodePairingText(text) }
        catch { return error.localizedDescription }
        if text != pairingText {
            reset()
            hasConnected = false
            preferences.set(false, forKey: Self.connectedKey)
        }
        pairingText = text
        preferences.set(text, forKey: Self.pairingKey)
        if preferences === UserDefaults.standard, let pairing = try? RemoteBootstrap.decodePairingText(text),
           !SavedComputers.shared.computers.contains(where: { $0.pairing.macIdentityPubKey == pairing.macIdentityPubKey }) {
            _ = try? SavedComputers.shared.add(name: pairing.host, pairingText: text)
        }
        begin()
        return nil
    }

    /// Saves what the connection learned about the paired Mac: the address
    /// that reached it, tried first next time, and the addresses it listens
    /// on now. Only over a pairing with that same Mac.
    func keep(pairing text: String) {
        guard let old = try? RemoteBootstrap.decodePairingText(pairingText),
              let new = try? RemoteBootstrap.decodePairingText(text), new.isSameMac(as: old) else { return }
        pairingText = text
        preferences.set(text, forKey: Self.pairingKey)
        changed()
    }

    /// Resume the pinned Mac. The Keychain identity and the Mac's allowlist
    /// decide trust as before; nothing here re-pairs.
    public func resume() {
        guard isPaired, !isConnected, !awaitingApproval, Date().timeIntervalSince(lastAttempt) > 5 else { return }
        begin()
    }

    /// The Mac slept: the socket is gone whether or not it has noticed.
    public func wake() {
        guard isPaired, !awaitingApproval else { return }
        begin()
    }

    private func begin() {
        wantsConnection = true
        retryDelay = 4
        retry?.cancel(); retry = nil
        if connectingSince == nil { connectingSince = Date() }
        attempt()
        // The pairing view explains itself once the wait has gone on a while.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.5) { [weak self] in self?.changed() }
        changed()
    }

    private func attempt() {
        lastAttempt = Date()
        transport.connect(text: pairingText)
        scheduleRetry()
    }

    /// The connection retries a dropped socket itself after three seconds, and
    /// addresses that refuse or cannot be reached up to every 30 seconds. It
    /// does not retry a handshake the Mac refused, so this does, and starts
    /// the whole race over: doubling from four seconds to a minute, for as
    /// long as a pairing exists. It never interrupts a pairing the user is
    /// approving, because a new attempt would show a new code.
    private func scheduleRetry() {
        guard wantsConnection, retry == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retry = nil
            guard self.wantsConnection, !self.isConnected, !self.awaitingApproval else { return }
            self.retryDelay = min(self.retryDelay * 2, 60)
            self.attempt()
        }
        retry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: item)
    }

    public func disconnect() {
        queuedSettings.removeAll()
        wantsConnection = false
        retry?.cancel(); retry = nil
        connectingSince = nil
        transport.disconnect()
        changed()
    }

    /// Forget this Mac: drop the pairing and everything shown from it.
    public func forget() {
        disconnect()
        preferences.removeObject(forKey: Self.pairingKey)
        preferences.removeObject(forKey: Self.connectedKey)
        pairingText = ""; hasConnected = false
        reset()
        status = "Not paired"; confirmCode = nil; address = nil
        changed()
    }

    private func reset() {
        for pane in panes.values { pane.onChange = nil; pane.disconnect() }
        panes.removeAll()
        restorePanes = false
        store = CompanionStore()
        selectedChatID = nil
        drafts = [:]; pendingDrafts = [:]; attachmentDrafts = [:]
        fullModelCatalogue = []; optionsRequested = false
        composeNotice = ""; turnStartedAt = nil; turnChatID = nil
        failPendingControls("Disconnected; reconnect and inspect before retrying.")
    }

    private func failPendingControls(_ message: String) {
        let pending = pendingControls
        pendingControls.removeAll()
        for completion in pending.values { completion(.failure(RemoteFailure(message))) }
    }

    func receive(status next: String, code: String?) {
        guard isPaired else { return }
        status = next; confirmCode = code
        if transport is PaneTransport, !isConnected { paneAwaitingSnapshot = true }
        for pane in panes.values {
            pane.receive(status: next, code: code)
        }
        if !panes.isEmpty && !isConnected { restorePanes = true }
        if next.hasPrefix("Disconnected") || next.hasPrefix("Command failed") {
            pendingDrafts.removeAll()
            attachmentSending = false; uploadProgress = ""; historyLoading = false
            failPendingControls("Disconnected; reconnect and inspect before retrying. Your draft is retained.")
        }
        if isConnected {
            connectingSince = nil
            retryDelay = 4
            retry?.cancel(); retry = nil
            if !hasConnected {
                hasConnected = true
                preferences.set(true, forKey: Self.connectedKey)
            }
        } else if wantsConnection {
            optionsRequested = false
            if connectingSince == nil { connectingSince = Date() }
            scheduleRetry()
        }
        changed()
    }

    // MARK: Events from the Mac

    public func receive(_ message: [String: Any]) {
        if var params = message["params"] as? [String: Any], let pane = params.removeValue(forKey: "pane") as? String {
            var message = message
            message["params"] = params
            panes[pane]?.receive(message)
            return
        }
        do {
            try store.receive(message)
            if let tasks = store.controls["tasks"], tasks != .null, tasks != tasksPanel { tasksPanel = tasks }
            let method = message["method"] as? String
            let params = message["params"] as? [String: Any]
            if method == "session.ack", let params, let id = params["requestId"] as? String {
                if let completion = pendingControls.removeValue(forKey: id) {
                    if params["ok"] as? Bool == true {
                        let data = try? JSONSerialization.data(withJSONObject: params["result"] ?? [String: Any](), options: [.fragmentsAllowed])
                        let value = data.flatMap { try? JSONDecoder().decode(RemoteValue.self, from: $0) }
                        completion(value.map { .success($0) } ?? .failure(RemoteFailure("The Mac sent a reply this version cannot read")))
                    } else {
                        completion(.failure(RemoteFailure(params["error"] as? String ?? "The Mac rejected this action")))
                    }
                }
                // A draft clears only when the Mac has accepted it, and only if
                // it has not been edited since.
                if let sent = pendingDrafts.removeValue(forKey: id), params["ok"] as? Bool == true, drafts[sent.chat] == sent.text {
                    drafts[sent.chat] = ""
                }
            }
            if method == "session.snapshot" {
                let saved = selectedChat?.id
                let next = saved ?? store.selectedID ?? store.chats.first?.id
                selectedChatID = next
                // A full snapshot restores presentation, not the server's
                // subscription. Rebind even when both ids match so controls
                // and live activity are admitted after a reconnect.
                if let next, !(transport is PaneTransport) { select(next) }
                if !optionsRequested, isConnected, extendedControlsAvailable {
                    optionsRequested = true
                    refreshOptions()
                }
                // The board is global: asked for once a session, then kept current by the Mac.
                if tasksAvailable { refreshTasks() }
                if restorePanes, isConnected {
                    restorePanes = false
                    if canSplitChats {
                        for pane in panes.values {
                            if let chat = pane.selectedChatID { pane.select(chat) }
                        }
                    } else {
                        panes.removeAll()
                    }
                }
            } else if method == "session.delta", let event = params?["event"] as? [String: Any],
                      ["selected", "snapshot"].contains(event["event"] as? String ?? ""), let next = store.selectedID {
                if selectedChat == nil { selectedChatID = next }
                if next == selectedChatID && !store.needsSnapshot {
                    paneAwaitingSnapshot = false
                    requestControls(next)
                }
            }
            if method == "session.snapshot", transport is PaneTransport,
               let chat = selectedChatID, store.selectedID == chat {
                let wasAwaitingSnapshot = paneAwaitingSnapshot
                paneAwaitingSnapshot = false
                if wasAwaitingSnapshot { requestControls(chat) }
            }
            // The store saw a hole in the event sequence and will not guess.
            if store.takeSnapshotRequest() { transport.snapshot() }
            if selectedChatID != nil, selectedChat == nil,
               let replacement = store.selectedID, store.chats.contains(where: { $0.id == replacement }) {
                selectedChatID = replacement
                requestControls(replacement)
            }
            let event = (params?["event"] as? [String: Any])?["event"] as? String
            updateTurnClock(resumed: method == "session.snapshot" || ["selected", "snapshot"].contains(event ?? ""))
            applyQueuedSettings()
        } catch { status = "Invalid server event" }
        changed()
    }

    /// Use the host's clock even if it arrives after an older-host estimate.
    private func updateTurnClock(resumed: Bool) {
        guard runIsOpen, let chat = selectedChatID, store.selectedID == chat else {
            turnStartedAt = nil; turnChatID = nil
            return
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

    // MARK: Commands

    public func select(_ id: String) {
        if id != selectedChatID { store.clearNotices(); composeNotice = "" }
        selectedChatID = id
        if !selectionBound { updateTurnClock(resumed: false) }
        transport.send(RemoteCommand(method: "chat.select", requestId: UUID().uuidString, chat: id))
        changed()
    }

    /// Next (+1) or previous (-1) chat in the list, wrapping.
    public func selectNeighbour(_ step: Int) {
        guard !store.chats.isEmpty else { return }
        let index = store.chats.firstIndex { $0.id == selectedChatID } ?? (step > 0 ? -1 : 0)
        select(store.chats[(index + step + store.chats.count) % store.chats.count].id)
    }

    private func requestControls(_ id: String) {
        guard controlSurfaceAvailable else { return }
        var command = RemoteCommand(method: "chat.control", requestId: UUID().uuidString, chat: id)
        command.action = "remote_inspect"; command.arguments = [:]
        transport.send(command)
    }

    public func setDraft(_ text: String) {
        guard let chat = selectedChatID else { return }
        drafts[chat] = text
    }

    /// Sends between turns; during a run, steers it with the draft instead.
    public func sendDraft() {
        let steer = runIsOpen
        guard steer ? canSteer : canSend, let chat = selectedChatID else { return }
        if !(attachmentDrafts[chat] ?? []).isEmpty { sendWithAttachments(steer: steer); return }
        let written = draft
        let text = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let id = UUID().uuidString
        pendingDrafts[id] = (chat, written)
        store.clearNotices(); composeNotice = ""
        var command = RemoteCommand(method: steer ? "chat.steer" : "chat.send", requestId: id, chat: chat, text: text)
        // No chips means the message addresses the whole Team.
        let chips = mentionChips(in: text)
        if !chips.isEmpty { command.mentions = chips }
        transport.send(command)
        changed()
    }

    /// A Mac whose `remote_create` takes the sent chat's setup (extension 10).
    var canStartFresh: Bool { isConnected && extensionVersion >= companionBoardEditsExtension }

    /// ⌘Return, as on the Mac (ChatModel.send(thenStartFresh:)): sends the
    /// draft, leaves that chat's turn running on the Mac, and moves this pane
    /// to a new chat with the same model, reasoning, speed, approval mode,
    /// folder and Team. During a run it steers, as Return does; a Mac without
    /// extension 10 only sends.
    public func sendDraftThenStartFresh() {
        guard !runIsOpen, canStartFresh, canSend, let chat = selectedChatID, let setup = freshSetup() else { sendDraft(); return }
        if !(attachmentDrafts[chat] ?? []).isEmpty {
            // The files go up for this chat first: the Mac takes them only while it is selected.
            sendWithAttachments(steer: false) { [weak self] in self?.startFresh(setup) }
            return
        }
        sendDraft()
        startFresh(setup)
    }

    /// The chat's setup as `remote_create` takes it, read from the Mac's own
    /// panels: nil until the chat is bound and the Mac has said its model and folder.
    func freshSetup() -> [String: RemoteValue]? {
        guard selectionBound else { return nil }
        let config = configuration
        let choice = config["choice"].text, workspace = config["workspace"].text
        guard !choice.isEmpty, !workspace.isEmpty else { return nil }
        var setup: [String: RemoteValue] = ["choice": .string(choice), "workspace": .string(workspace),
                                            "effort": .string(config["effort"].text), "approvalMode": .string(approvalMode)]
        if !config["speed"].text.isEmpty { setup["speed"] = .string(config["speed"].text) }
        if team["enabled"].flag, !members.isEmpty {
            setup["team"] = .object(["enabled": .bool(true), "members": .array(members.map { member in
                var spec: [String: RemoteValue] = ["choice": .string(member["choice"].text), "name": .string(member["name"].text),
                                                   "effort": .string(member["effort"].text),
                                                   "responsibility": .string(member["responsibility"].text)]
                if !member["speed"].text.isEmpty { spec["speed"] = .string(member["speed"].text) }
                return .object(spec)
            })])
        }
        return setup
    }

    /// The new chat the Mac made selects itself here; a Team it could not
    /// make is said in the new chat, which starts without it.
    private func startFresh(_ setup: [String: RemoteValue]) {
        performControl("remote_create", setup) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error): self.composeNotice = error.message; self.changed()
            case .success(let value):
                let id = value["chat"].text
                guard !id.isEmpty else { self.composeNotice = "The Mac did not return a new chat"; self.changed(); return }
                self.store.clearNotices()
                self.select(id)
                if !value["notice"].text.isEmpty { self.composeNotice = value["notice"].text; self.changed() }
            }
        }
    }

    public func stop() {
        guard let chat = selectedChatID else { return }
        transport.send(RemoteCommand(method: "chat.stop", requestId: UUID().uuidString, chat: chat))
    }

    public func decide(_ allow: Bool) {
        guard isConnected, let approval = store.approval, let chat = approval.chat else { return }
        transport.send(RemoteCommand(method: "chat.approve", requestId: UUID().uuidString, chat: chat, approvalId: approval.id, allow: allow))
    }

    public func answer(_ question: RemoteQuestion, answers: [String: [String]], dismiss: Bool) {
        guard isConnected, let chat = selectedChatID else { return }
        var command = RemoteCommand(method: "chat.answer_question", requestId: UUID().uuidString, chat: chat)
        command.questionId = question.id; command.answers = answers; command.dismiss = dismiss
        transport.send(command)
    }

    public func clearNotices() {
        store.clearNotices(); composeNotice = ""
        changed()
    }

    // MARK: Controls

    /// A control the Mac may answer with events rather than a result.
    @discardableResult
    public func control(_ action: String, _ arguments: [String: RemoteValue] = [:]) -> String? {
        guard isConnected, let chat = selectedChatID, store.selectedID == chat else { return nil }
        var command = RemoteCommand(method: "chat.control", requestId: UUID().uuidString, chat: chat)
        command.action = action; command.arguments = arguments
        transport.send(command)
        return command.requestId
    }

    /// A control whose acknowledgement matters. `completion` runs once, on the
    /// main thread: with the Mac's result, its refusal, or after thirty
    /// seconds of silence.
    /// `global` sends no chat, for the Tasks board's controls (PLAN.md §15.7).
    public func performControl(_ action: String, _ arguments: [String: RemoteValue] = [:], chat: String? = nil, global: Bool = false,
                               completion: @escaping (Result<RemoteValue, RemoteFailure>) -> Void) {
        var command = RemoteCommand(method: "chat.control", requestId: UUID().uuidString, chat: global ? nil : chat ?? selectedChatID)
        command.action = action; command.arguments = arguments
        perform(command, completion: completion)
    }

    /// Sends a command built elsewhere (Core's `RemoteTasksCommand`) and runs
    /// `completion` once, with the Mac's acknowledgement or a timeout.
    func perform(_ command: RemoteCommand, completion: @escaping (Result<RemoteValue, RemoteFailure>) -> Void) {
        guard isConnected else { completion(.failure(RemoteFailure("Reconnect to your Mac first"))); return }
        let id = command.requestId
        pendingControls[id] = completion
        transport.send(command)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.pendingControls.removeValue(forKey: id)?(.failure(RemoteFailure("The Mac did not acknowledge this action. Reconnect and inspect before retrying.")))
        }
    }

    private var previewRequest: UUID?

    func openTranscriptImage(_ file: RemoteAttachment, chat: String) {
        openAttachment(id: file.id, name: file.name, kind: file.kind, chat: chat)
    }

    /// Fetches an attachment the chat owns from the Mac and opens it: an
    /// image in the viewer, any other file as a private temporary copy in the
    /// app that opens its kind. A newer request supersedes an older one.
    func openAttachment(id: String, name: String, kind: String, chat: String) {
        let request = UUID()
        previewRequest = request
        var download = RemoteFileDownload(id: id)
        func next() {
            performControl("remote_attachment_read", download.arguments, chat: chat) { [weak self] result in
                guard let self, self.previewRequest == request, self.selectedChatID == chat else { return }
                do {
                    if try download.append(result.get()) {
                        if kind == "image" {
                            guard let image = NSImage(data: download.bytes) else { throw CocoaError(.fileReadCorruptFile) }
                            DispatchQueue.main.async { ChatImageViewer.shared.show(image, named: name) }
                        } else {
                            let url = try Self.temporaryCopy(download.bytes, named: name, id: id)
                            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
                        }
                    } else { next() }
                } catch { self.fail(error.localizedDescription) }
            }
        }
        next()
    }

    /// A copy under the app's own temporary folder, kept under the file's
    /// own name (its last path component only) so the right app opens it.
    private static func temporaryCopy(_ bytes: Data, named name: String, id: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderHubRemote/" + id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let leaf = (name as NSString).lastPathComponent
        let url = folder.appendingPathComponent(leaf.isEmpty || leaf == "." || leaf == ".." ? "attachment" : leaf)
        try bytes.write(to: url, options: .atomic)
        return url
    }

    public func refreshInspector(_ tab: RemoteInspectorTab) {
        switch tab {
        case .changes: control("inspect_git")
        case .processes: control("processes")
        case .browser: break
        default: control("remote_inspect")
        }
    }

    /// Keeps the current turn on its original settings and applies edits once idle.
    public func configure(_ values: [String: RemoteValue]) {
        guard canChooseSettings, let owner = selectedChatID else { return }
        guard !configuration["workspace"].text.isEmpty else { fail("Refresh this chat’s Mac connection before changing settings."); return }
        let arguments = values.merging(["expectedWorkspace": configuration["workspace"]]) { _, new in new }
        if !configurable {
            let prior = queuedSettings[owner] ?? [:]
            queuedSettings[owner] = prior["expectedWorkspace"] == arguments["expectedWorkspace"]
                ? prior.merging(arguments) { _, new in new } : arguments
            composeNotice = ""
            changed()
            return
        }
        applySettings(arguments, chat: owner)
    }

    private func applyQueuedSettings() {
        guard configurable, let owner = selectedChatID,
              !configuration["workspace"].text.isEmpty,
              let arguments = queuedSettings.removeValue(forKey: owner) else { return }
        applySettings(arguments, chat: owner)
    }

    private func applySettings(_ arguments: [String: RemoteValue], chat owner: String) {
        performControl("configure", arguments, chat: owner) { [weak self] result in
            guard let self, self.selectedChatID == owner else { return }
            if case .failure(let error) = result { self.fail(error.message); return }
            self.performControl("remote_inspect", chat: owner) { [weak self] result in
                guard let self else { return }
                if case .failure(let error) = result { self.fail(error.message) } else { self.composeNotice = ""; self.changed() }
            }
        }
    }

    private func fail(_ message: String) {
        composeNotice = message
        changed()
    }

    /// The Mac's workspaces and, from options version 3, its whole model
    /// catalogue a page at a time.
    public func refreshOptions() {
        guard extendedControlsAvailable else { return }
        performControl("remote_options") { [weak self] result in
            guard let self, case .success(let options) = result, options["version"].int >= 3 else { return }
            var rows: [RemoteValue] = []
            func page(_ offset: Int) {
                self.performControl("remote_models", ["offset": .number(Double(offset))]) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .failure(let error): self.fail(error.message)
                    case .success(let value):
                        rows += value["models"].rows
                        guard value["nextOffset"] != .null else { self.fullModelCatalogue = rows; self.changed(); return }
                        guard value["nextOffset"].int > offset else { self.fail("Model catalogue changed; refresh again"); return }
                        page(value["nextOffset"].int)
                    }
                }
            }
            page(0)
        }
    }

    public func createChat(choice: String, workspace: String, effort: String, completion: @escaping (String?) -> Void) {
        performControl("remote_create", ["choice": .string(choice), "workspace": .string(workspace), "effort": .string(effort)]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error): completion(error.message)
            case .success(let value):
                let id = value["chat"].text
                guard !id.isEmpty else { completion("The Mac did not return a new chat"); return }
                self.store.clearNotices()
                self.select(id)
                completion(nil)
            }
        }
    }

    /// Asks for the page before the first row held without a gap. The Mac's
    /// acknowledgement can come before the page, so loading lasts until the
    /// rows land: a page on its way never reads as one that failed.
    public func loadOlder() {
        guard !historyLoading, store.hasOlder, let first = store.firstInOrder else { return }
        historyLoading = true
        changed()
        performControl("remote_history", ["before": .string(first.id)]) { [weak self] result in
            guard let self else { return }
            guard case .failure(let error) = result else { return self.waitForPage(before: first.id, until: Date().addingTimeInterval(5)) }
            self.composeNotice = error.message
            self.historyLoading = false
            self.changed()
        }
    }

    private func waitForPage(before id: String, until deadline: Date) {
        guard historyLoading else { return }
        if isConnected, store.hasOlder, store.firstInOrder?.id == id, Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.waitForPage(before: id, until: deadline) }
            return
        }
        historyLoading = false
        changed()
    }

    // MARK: Attachments

    public func addAttachment(name: String, data: Data) {
        guard let chat = selectedChatID else { fail("Choose a chat first"); return }
        let current = attachmentDrafts[chat] ?? []
        guard !data.isEmpty, data.count <= 8 * 1024 * 1024, current.count < 8,
              current.reduce(data.count, { $0 + $1.data.count }) <= 20 * 1024 * 1024 else {
            fail("Attach up to eight files, 8 MiB each and 20 MiB total"); return
        }
        attachmentDrafts[chat] = current + [DraftAttachment(name: name, data: data)]
        changed()
    }

    public func addAttachments(_ urls: [URL]) {
        for url in urls {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { fail("Could not read \(url.lastPathComponent)"); continue }
            addAttachment(name: url.lastPathComponent, data: data)
        }
    }

    public func removeAttachment(_ id: String) {
        guard let chat = selectedChatID else { return }
        attachmentDrafts[chat]?.removeAll { $0.id == id }
        if isConnected, selectionBound { performControl("remote_upload_drop", ["upload": .string(id)], chat: chat) { _ in } }
        changed()
    }

    /// The companion's upload protocol: announce the file with its size and
    /// SHA-256, send it in 18 KiB chunks from wherever the Mac says it has
    /// got to, then finish. The Mac verifies the digest.
    /// `chat` nil with the `task_upload` prefix stages a file for a task
    /// instead of a chat's message, with the same chunks.
    func upload(_ file: DraftAttachment, chat: String?, prefix: String = "remote_upload", completion: @escaping (Result<String, RemoteFailure>) -> Void) {
        let global = chat == nil
        let digest = SHA256.hash(data: file.data).map { String(format: "%02x", $0) }.joined()
        func chunk(_ offset: Int) {
            guard offset < file.data.count else {
                performControl(prefix + "_finish", ["upload": .string(file.id)], chat: chat, global: global) { result in
                    completion(result.map { _ in file.id })
                }
                return
            }
            let end = min(file.data.count, offset + 18 * 1024)
            uploadProgress = "Uploading \(file.name) · \(offset * 100 / file.data.count)%"
            changed()
            performControl(prefix + "_chunk", ["upload": .string(file.id), "offset": .number(Double(offset)),
                "data": .string(file.data.subdata(in: offset..<end).base64EncodedString())], chat: chat, global: global) { result in
                switch result {
                case .failure(let error): completion(.failure(error))
                case .success(let reply):
                    guard reply["offset"].int == end else { completion(.failure(RemoteFailure("The Mac rejected an attachment chunk"))); return }
                    chunk(end)
                }
            }
        }
        performControl(prefix + "_begin", ["upload": .string(file.id), "name": .string(file.name),
            "size": .number(Double(file.data.count)), "sha256": .string(digest)], chat: chat, global: global) { result in
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let begin):
                let offset = begin["offset"].int
                guard offset >= 0, offset <= file.data.count else { completion(.failure(RemoteFailure("Invalid upload offset"))); return }
                chunk(offset)
            }
        }
    }

    /// Mention chips as the companion's controls carry them.
    private static func wire(_ chips: [CompanionMentionChip]) -> RemoteValue {
        .array(chips.map { chip in
            .object(["id": .string(chip.id), "name": .string(chip.name), "route": .string(chip.route),
                     "start": .number(Double(chip.start)), "length": .number(Double(chip.length))])
        })
    }

    /// `then` runs once the Mac has the message, for Send and Start Fresh.
    private func sendWithAttachments(steer: Bool, then: (() -> Void)? = nil) {
        guard !attachmentSending, let chat = selectedChatID else { return }
        let files = attachmentDrafts[chat] ?? []
        guard !files.isEmpty else { return }
        let text = draft
        // Resolve the chips against the roster addressed when Send was
        // pressed. Uploads can outlast a Team rename; chips resolved after
        // them could come back empty and widen the send to the whole Team.
        let chips = mentionChips(in: text)
        attachmentSending = true; composeNotice = ""
        store.clearNotices()
        changed()
        var tokens: [RemoteValue] = []
        func finish(_ error: String?) {
            attachmentSending = false; uploadProgress = ""
            if let error { composeNotice = error }
            changed()
        }
        func next(_ index: Int) {
            guard index < files.count else {
                var arguments: [String: RemoteValue] = ["uploads": .array(tokens), "text": .string(text)]
                if steer { arguments["steer"] = .bool(true) }
                if !chips.isEmpty { arguments["mentions"] = Self.wire(chips) }
                performControl("remote_send", arguments, chat: chat) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .failure(let error): finish(error.message)
                    case .success:
                        let sent = Set(files.map(\.id))
                        self.attachmentDrafts[chat]?.removeAll { sent.contains($0.id) }
                        if self.drafts[chat] == text { self.drafts[chat] = "" }
                        finish(nil)
                        if self.selectedChatID == chat { then?() }
                    }
                }
                return
            }
            upload(files[index], chat: chat) { result in
                switch result {
                case .failure(let error): finish(error.message)
                case .success(let token): tokens.append(.string(token)); next(index + 1)
                }
            }
        }
        next(0)
    }

    // MARK: Scheduled messages

    /// Banks the draft (text, tags and files) to go at `due` exactly as Send
    /// would send it then, and clears the composer once the Mac has it. Its
    /// files upload first and hold Send meanwhile, as a send's do. A refusal
    /// keeps the draft and comes back to show where it was asked.
    func scheduleDraft(at due: Date, completion: @escaping (String?) -> Void) {
        guard let chat = selectedChatID, !attachmentSending, hasDraft else { completion(nil); return }
        let text = draft, files = attachmentDrafts[chat] ?? []
        // Tags resolve against the roster the person addressed, as Send's do.
        let chips = mentionChips(in: text)
        attachmentSending = true
        changed()
        var tokens: [RemoteValue] = []
        func finish(_ refusal: String?) {
            attachmentSending = false; uploadProgress = ""
            changed()
            completion(refusal)
        }
        func next(_ index: Int) {
            guard index < files.count else {
                var arguments: [String: RemoteValue] = ["text": .string(text), "due": .number(due.timeIntervalSince1970)]
                if !tokens.isEmpty { arguments["uploads"] = .array(tokens) }
                if !chips.isEmpty { arguments["mentions"] = Self.wire(chips) }
                uploadProgress = "Scheduling…"
                changed()
                performControl("remote_schedule", arguments, chat: chat) { [weak self] result in
                    guard let self else { return }
                    if case .failure(let error) = result { finish(error.message); return }
                    // The Mac copied the files into the banked message and let
                    // their uploads go, so they leave the composer here alone.
                    let banked = Set(files.map(\.id))
                    self.attachmentDrafts[chat]?.removeAll { banked.contains($0.id) }
                    if self.drafts[chat] == text { self.drafts[chat] = "" }
                    finish(nil)
                }
                return
            }
            upload(files[index], chat: chat) { result in
                switch result {
                case .failure(let error): finish(error.message)
                case .success(let token): tokens.append(.string(token)); next(index + 1)
                }
            }
        }
        next(0)
    }

    // MARK: Fixtures

    /// Fills the model from recorded events, as if a Mac had sent them.
    func load(_ messages: [[String: Any]], connected: Bool = true) {
        if pairingText.isEmpty { pairingText = Fixtures.pairing }
        if connected {
            status = "Connected"; connectingSince = nil; hasConnected = true
            // A live connection names the address that answered; the first one did.
            address = (try? RemoteBootstrap.decodePairingText(pairingText))?.addresses.first
        }
        for message in messages { receive(message) }
    }

    /// Puts the model in a named connection state, for the pairing view's snapshots.
    func stage(status: String, code: String?, linkState: String, pairing: String, address: String?, since: Date?) {
        pairingText = pairing
        self.status = status; confirmCode = code; self.linkState = linkState; self.address = address; connectingSince = since
    }
}
