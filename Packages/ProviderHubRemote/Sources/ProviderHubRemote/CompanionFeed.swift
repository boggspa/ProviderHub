import Foundation
import Observation

/// What the Mac last said, as the views read it. Each part is observed on its
/// own: a piece of a reply changes `visibleEntries` and nothing else, so the
/// transcript redraws and the header, the chat list and the composer stand as
/// they are. A part that comes again unchanged changes nothing.
///
/// Read the narrowest part that will do. `controls` changes with every panel;
/// `panel("team")` only with the Team's.
@Observable public final class CompanionFeed {
    @ObservationIgnored private var current = CompanionStore()

    public private(set) var chats: [RemoteChat] = []
    public private(set) var hasChats = false
    public private(set) var approval: RemoteApproval?
    public private(set) var selectedID: String?
    public private(set) var notices: [String] = []
    public private(set) var needsSnapshot = false
    public private(set) var acks: [String: Bool] = [:]
    /// Every panel. A view that shows one reads it with `panel`.
    public private(set) var controls: [String: RemoteValue] = [:]
    public private(set) var controlRequests: [String: String] = [:]
    public private(set) var controlNotices: [String: String] = [:]
    public private(set) var turnSummaries: [RemoteValue] = []
    public private(set) var hasOlder = false
    public private(set) var selectedBusy: Bool?
    public private(set) var selectedInterrupting = false
    public private(set) var selectedStatus = ""
    public private(set) var selectedTurnStartedAt: Date?
    /// A Team with members has the chat: what most views need of its panel,
    /// which changes with every step any member takes.
    public private(set) var hasTeam = false
    /// The Tasks board, read from its panel once for each change of it.
    public private(set) var tasksBoard: RemoteTasksBoard?

    /// The selected chat's rows, oldest first.
    public var visibleEntries: [RemoteEntry] { access(keyPath: \.visibleEntries); return current.visibleEntries }
    /// The last change to them that was told: the store counts these, since
    /// comparing hundreds of rows to find one out would cost more than most
    /// of what is done with them.
    @ObservationIgnored private var rowChanges = 0
    @ObservationIgnored private var changed = false

    /// Moves on with every message that changed any part, for something read
    /// from most of them at once. A view that reads it draws with each one.
    public private(set) var revision = 0

    /// These two change with nearly every message, and no view shows them.
    public var cursor: Int { current.cursor }
    public var lastAcknowledged: String? { current.lastAcknowledged }
    /// Where the next older page goes (CompanionStore).
    var firstInOrder: RemoteEntry? { current.firstInOrder }

    @Observable final class Panel {
        fileprivate(set) var value: RemoteValue
        init(_ value: RemoteValue) { self.value = value }
    }
    @ObservationIgnored private var panels: [String: Panel] = [:]

    /// One panel, `.null` until the Mac sends it.
    public func panel(_ name: String) -> RemoteValue {
        if let panel = panels[name] { return panel.value }
        let panel = Panel(current.controls[name] ?? .null)
        panels[name] = panel
        return panel.value
    }

    public init() {}

    func receive(_ message: [String: Any]) throws {
        // What a message changed before it proved unreadable has changed.
        defer { publish() }
        try current.receive(message)
    }
    func apply(method: String, snapshot: RemoteSnapshot?, delta: RemoteDelta?, requestId: String?, ok: Bool?) {
        current.apply(method: method, snapshot: snapshot, delta: delta, requestId: requestId, ok: ok)
        publish()
    }
    func takeSnapshotRequest() -> Bool { current.takeSnapshotRequest() }
    func clearNotices() { current.clearNotices(); publish() }

    private func publish() {
        changed = false
        defer { if changed { revision &+= 1 } }
        update(\.chats, current.chats)
        update(\.hasChats, !current.chats.isEmpty)
        update(\.approval, current.approval)
        update(\.selectedID, current.selectedID)
        update(\.notices, current.notices)
        update(\.needsSnapshot, current.needsSnapshot)
        update(\.acks, current.acks)
        update(\.controlRequests, current.controlRequests)
        update(\.controlNotices, current.controlNotices)
        update(\.turnSummaries, current.turnSummaries)
        update(\.hasOlder, current.hasOlder)
        update(\.selectedBusy, current.selectedBusy)
        update(\.selectedInterrupting, current.selectedInterrupting)
        update(\.selectedStatus, current.selectedStatus)
        update(\.selectedTurnStartedAt, current.selectedTurnStartedAt)
        if rowChanges != current.rowChanges {
            rowChanges = current.rowChanges
            withMutation(keyPath: \.visibleEntries) {}
            changed = true
        }
        guard controls != current.controls else { return }
        changed = true
        let board = controls["tasks"]
        controls = current.controls
        for (name, panel) in panels where panel.value != controls[name] ?? .null { panel.value = controls[name] ?? .null }
        if board != controls["tasks"] { tasksBoard = current.tasksBoard }
        let team = controls["team"] ?? .null
        update(\.hasTeam, team["enabled"].flag && !team["members"].rows.isEmpty)
    }

    /// Equal values usually share their storage, so this is quick.
    private func update<Value: Equatable>(_ part: ReferenceWritableKeyPath<CompanionFeed, Value>, _ value: Value) {
        guard self[keyPath: part] != value else { return }
        self[keyPath: part] = value
        changed = true
    }
}

extension CompanionFeed {
    /// The Mac serves the Tasks board (extension 7 or later).
    public var tasksAvailable: Bool { panel("extensionVersion").int >= companionTasksExtension }
    /// The selected chat's Team task board; nil for a chat without a Team or before `remote_inspect`.
    public var teamTasks: RemoteTeamTasks? { RemoteTeamTasks(panel("teamTasks")) }
    /// A chat by id: from the recent list, or a Team the board shows that the
    /// list had no room for.
    func chat(_ id: String?) -> RemoteChat? { current.chatForCode(id) }
}
