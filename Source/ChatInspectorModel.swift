import AppKit
import SwiftUI

enum ChatInspectorTab: String, CaseIterable, Identifiable {
    case changes, agents, side, processes, browser, checks
    var id: String { rawValue }
    var title: String { switch self { case .changes: "File Changes"; case .agents: "Team"; case .side: "Side Chat"; case .processes: "Background Processes"; case .browser: "Browser"; case .checks: "Visual Checks and Local Jobs" } }
    var label: String { switch self { case .changes: "Changes"; case .agents: "Team"; case .side: "Side Chat"; case .processes: "Processes"; case .browser: "Browser"; case .checks: "Checks" } }
    var icon: String { switch self { case .changes: "filemenu.and.selection"; case .agents: "person.2"; case .side: "bubble.left.and.bubble.right"; case .processes: "terminal"; case .browser: "globe"; case .checks: "checkmark.shield" } }
}

/// Each lane's to-do list as the worker saved it (chat_todos.py): the chat's
/// own list when solo, every member's in roster order and the shared list in
/// a Team. Counts are the worker's, over the whole list.
struct ChatTodoSnapshot: Decodable, Equatable {
    struct Item: Decodable, Equatable {
        var id: String
        var content: String
        var status: String
        var ownerName: String?
    }
    struct Lane: Decodable, Equatable, Identifiable {
        var id: String
        var name: String
        var route: String?
        var choice: String?
        var items: [Item]
        var done: Int
        var total: Int
    }
    var team: Bool
    var lanes: [Lane]
    var shared: Lane?
    var all: [Lane] { lanes + (shared.map { [$0] } ?? []) }
    var isEmpty: Bool { all.allSatisfy { $0.items.isEmpty } }
}

struct ChatTeamTask: Decodable, Identifiable, Equatable {
    struct Actor: Decodable, Equatable { var id: String; var name: String }
    /// A link to context that already exists in the chat (chat_todos.py):
    /// a to-do (`lane:item`), a Blackboard post or file, or a transcript entry.
    struct Pin: Decodable, Equatable, Identifiable {
        var id: String; var kind: String; var ref: String; var label: String; var by: Actor; var at: String
    }
    /// A seat the task left, and that seat's newest transcript row.
    struct Handover: Decodable, Equatable {
        var owner: String; var name: String; var at: String; var by: Actor; var entry: String?
    }
    var id: String
    var title: String
    var owner: String
    var status: String
    var setBy: Actor?
    var updated: String?
    var completedAt: String?
    var pins: [Pin]?
    var history: [Handover]?
    /// A screenshot, file or link the user gave with a task from the Tasks
    /// board: `path` for files on this Mac, `url` for links.
    struct Reference: Decodable, Equatable, Identifiable {
        var id: String; var kind: String; var name: String
        var path: String?; var size: Int?; var url: String?
    }
    /// How a board task reaches the Team: held until the feeder posts it,
    /// then sent in the transcript entry `entry`.
    struct Delivery: Decodable, Equatable {
        var state: String; var request: String?; var entry: String?; var at: String?
    }
    /// The Tasks board's additions (chat_todos.py); absent on rows saved
    /// before it and on rows a member or the inspector made without them.
    var detail: String?
    var references: [Reference]?
    /// "user" or "member"; nil on rows saved before the board.
    var source: String?
    var delivery: Delivery?
    var created: String?
    var pinList: [Pin] { pins ?? [] }
    var handovers: [Handover] { history ?? [] }
    var referenceList: [Reference] { references ?? [] }
}

struct ChatChange: Decodable, Identifiable {
    var path: String
    var oldPath: String?
    var status: String
    var added: Int
    var deleted: Int
    var binary: Bool
    var diff: String
    var id: String { path }
}
struct ChatCommitFile: Decodable, Identifiable {
    var path: String
    var oldPath: String?
    var status: String
    var added: Int
    var deleted: Int
    var binary: Bool
    var diff: String
    var id: String { path }
}
struct ChatCommit: Decodable, Identifiable {
    var hash: String
    var subject: String
    var author: String
    var time: String
    var files: [ChatCommitFile]
    var truncated: Bool
    var id: String { hash }
}
struct ChatChanges: Decodable {
    var files: [ChatChange]
    var truncated: Bool
    var commits: [ChatCommit]
    private enum CodingKeys: String, CodingKey { case files, truncated, commits }
    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        files = try row.decode([ChatChange].self, forKey: .files)
        truncated = try row.decode(Bool.self, forKey: .truncated)
        commits = try row.decodeIfPresent([ChatCommit].self, forKey: .commits) ?? []
    }
}
struct ChatFileAuthor: Equatable {
    var memberID: String
    var name: String
    var route: String
}
final class ChangesLiveClock {
    static let interval: TimeInterval = 2.5
    var dirty = false
    var notBefore: TimeInterval = 0
    var signature = ""
    var seenTools = false
    func reset() {
        dirty = false; notBefore = 0; signature = ""; seenTools = false
    }
}
struct ChatBranch: Decodable, Identifiable {
    var name: String; var current: Bool; var worktree: String?
    var nameBytes: String?
    var id: String { nameBytes ?? name }
}
struct ChatWorktree: Decodable, Identifiable {
    var path: String; var branch: String?; var current: Bool; var locked: Bool?; var prunable: Bool?
    var pathBytes: String?
    var selectable: Bool?
    var id: String { pathBytes ?? path }
}
struct ChatBranchesSnapshot: Decodable {
    var root: String; var current: String?; var branches: [ChatBranch]; var worktrees: [ChatWorktree]
}
struct ChatAgent: Decodable, Identifiable {
    var id: String; var route: String; var account: String; var label: String; var task: String; var status: String
    var entries: [ChatEntry]; var usage: Int?; var changedFiles: [String]
    var workspace: String?
    var truncated: Bool?
    var readOnly: Bool?
    /// The Team member that sent for it; nil in a solo chat.
    var memberID: String?
    var busy: Bool { ["working", "running", "approval"].contains(status) }
}
struct ChatSide: Decodable, Identifiable {
    var id: String; var route: String; var account: String; var label: String; var effort: String
    var status: String; var busy: Bool; var entries: [ChatEntry]; var usage: Int?; var notice: String?
    var interrupting: Bool?
    var workspace: String?
    var truncated: Bool?
}
/// A shell command an agent left running in the background. The worker owns
/// the process; this is its latest published snapshot.
struct ChatProcess: Decodable, Identifiable, Equatable {
    var id: String; var pid: Int; var command: String; var workspace: String; var owner: String; var route: String
    var account: String?; var memberID: String?
    var status: String; var code: Int?; var started: Double; var ended: Double?
    var output: String; var truncated: Bool; var stoppedBy: String?
    private enum CodingKeys: String, CodingKey {
        case id, pid, command, workspace, owner, route, account, memberID, status, code, started, ended, output, truncated, stoppedBy
    }
    init(id: String, pid: Int = 0, command: String, workspace: String = "", owner: String = "", route: String = "", account: String? = nil,
         memberID: String? = nil, status: String, code: Int? = nil, started: Double = 0, ended: Double? = nil,
         output: String = "", truncated: Bool = false, stoppedBy: String? = nil) {
        self.id = id; self.pid = pid; self.command = command; self.workspace = workspace; self.owner = owner; self.route = route
        self.account = account; self.memberID = memberID; self.status = status; self.code = code; self.started = started
        self.ended = ended; self.output = output; self.truncated = truncated; self.stoppedBy = stoppedBy
    }
    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        id = try row.decode(String.self, forKey: .id); command = try row.decode(String.self, forKey: .command)
        status = try row.decode(String.self, forKey: .status)
        pid = try row.decodeIfPresent(Int.self, forKey: .pid) ?? 0
        workspace = try row.decodeIfPresent(String.self, forKey: .workspace) ?? ""
        owner = try row.decodeIfPresent(String.self, forKey: .owner) ?? ""
        route = try row.decodeIfPresent(String.self, forKey: .route) ?? ""
        account = try? row.decodeIfPresent(String.self, forKey: .account)
        memberID = try? row.decodeIfPresent(String.self, forKey: .memberID)
        code = try? row.decodeIfPresent(Int.self, forKey: .code)
        started = try row.decodeIfPresent(Double.self, forKey: .started) ?? 0
        ended = try? row.decodeIfPresent(Double.self, forKey: .ended)
        output = try row.decodeIfPresent(String.self, forKey: .output) ?? ""
        truncated = try row.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        stoppedBy = try? row.decodeIfPresent(String.self, forKey: .stoppedBy)
    }
    /// "stopping" is still alive: SIGTERM has been sent but the process has not exited.
    var running: Bool { status == "running" || status == "stopping" }
    var failed: Bool { status == "exited" && (code ?? 0) != 0 }
    func elapsed(now: Date = Date()) -> String {
        let end = ended ?? (running ? now.timeIntervalSince1970 : started)
        let seconds = Int(max(0, min(end - started, Double(Int.max / 2))))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \((seconds / 60) % 60)m"
    }
    func statusText(now: Date = Date()) -> String {
        switch status {
        case "running": "Running · " + elapsed(now: now)
        case "stopping": "Stopping…"
        case "stopped": "Stopped · " + elapsed(now: now)
        // A negative code is the signal that ended it outside Provider Hub.
        case "exited" where (code ?? 0) < 0: "Failed (signal \(-(code ?? 0))) · " + elapsed(now: now)
        case "exited" where failed: "Failed (exit \(code ?? 0)) · " + elapsed(now: now)
        case "exited": "Completed · " + elapsed(now: now)
        default: status.capitalized
        }
    }
}

struct ChatTeamMember: Decodable, Identifiable, Equatable {
    var id: String; var name: String; var label: String; var choice: String; var route: String
    var account: String; var effort: String; var speed: String?; var responsibility: String; var status: String
    var nextStep: String; var contributions: Int; var contributionID: String?; var usage: Int?; var context: Int?
    var failureReason: String?
    var waitReason: String?; var modelContext: Int?; var checkpoints: Int?
    /// An edit accepted while this member works; it lands at the member's next safe boundary.
    var pendingChange: ChatTeamPendingChange?
    var memberStoppedByUser: Bool?
    /// Its place in a Panel ("boss", "captain", "member"); nil from an older Host.
    var rank: String?
    var statusLabel: String {
        if let pendingChange { return pendingChange.remove ? "Removing…" : "Applying…" }
        if status == "working", memberStoppedByUser == true { return "Stopping…" }
        let text = status.replacingOccurrences(of: "_", with: " ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}
extension ChatTeamMember {
    private enum CodingKeys: String, CodingKey {
        case id, name, label, choice, route, account, effort, speed, responsibility, status, nextStep, contributions
        case contributionID, usage, context, failureReason, waitReason, modelContext, checkpoints, pendingChange
        case memberStoppedByUser, rank
    }
    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        id = try row.decode(String.self, forKey: .id); name = try row.decode(String.self, forKey: .name)
        label = try row.decode(String.self, forKey: .label); choice = try row.decode(String.self, forKey: .choice)
        route = try row.decode(String.self, forKey: .route); account = try row.decode(String.self, forKey: .account)
        effort = try row.decode(String.self, forKey: .effort); responsibility = try row.decode(String.self, forKey: .responsibility)
        status = try row.decode(String.self, forKey: .status); nextStep = try row.decode(String.self, forKey: .nextStep)
        contributions = try row.decode(Int.self, forKey: .contributions)
        // Optional diagnostics must not hide an otherwise valid roster/status update.
        // Speed is the member's own request tier ("" is Standard); the roster
        // picker sends it back with every edit.
        speed = try? row.decodeIfPresent(String.self, forKey: .speed)
        contributionID = try? row.decodeIfPresent(String.self, forKey: .contributionID)
        usage = try? row.decodeIfPresent(Int.self, forKey: .usage)
        context = try? row.decodeIfPresent(Int.self, forKey: .context)
        failureReason = try? row.decodeIfPresent(String.self, forKey: .failureReason)
        waitReason = try? row.decodeIfPresent(String.self, forKey: .waitReason)
        modelContext = try? row.decodeIfPresent(Int.self, forKey: .modelContext)
        checkpoints = try? row.decodeIfPresent(Int.self, forKey: .checkpoints)
        pendingChange = try? row.decodeIfPresent(ChatTeamPendingChange.self, forKey: .pendingChange)
        memberStoppedByUser = try? row.decodeIfPresent(Bool.self, forKey: .memberStoppedByUser)
        rank = try? row.decodeIfPresent(String.self, forKey: .rank)
    }
}
/// The target of a Team edit still waiting for its member's boundary.
struct ChatTeamPendingChange: Decodable, Equatable {
    var remove = false
    var name: String?; var label: String?; var choice: String?; var effort: String?; var speed: String?; var responsibility: String?
    private enum CodingKeys: String, CodingKey { case remove, name, label, choice, effort, speed, responsibility }
    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        remove = (try? row.decodeIfPresent(Bool.self, forKey: .remove)) ?? false
        name = try? row.decodeIfPresent(String.self, forKey: .name)
        label = try? row.decodeIfPresent(String.self, forKey: .label)
        choice = try? row.decodeIfPresent(String.self, forKey: .choice)
        effort = try? row.decodeIfPresent(String.self, forKey: .effort)
        speed = try? row.decodeIfPresent(String.self, forKey: .speed)
        responsibility = try? row.decodeIfPresent(String.self, forKey: .responsibility)
    }
}
struct ChatTeamExecution: Decodable, Equatable {
    /// The runtime's MAX_PROCESSES (chat_execution.py).
    static let maxProcesses = 16
    var mode: String = "task"
    var contextTokens: Int = 200_000
    var processes: Int = Self.maxProcesses
    var minutes: Int?
    var tokens: Int?
    /// "team" or "panel" (docs/chat-panel.md); nil keeps the saved choice.
    var structure: String?
    /// Whether members resume when a usage limit resets; nil keeps the saved choice.
    var resumeAtReset: Bool?
    var panel: Bool { structure == "panel" }
    var isValid: Bool {
        (structure.map { ["team", "panel"].contains($0) } ?? true) &&
        ["task", "contribution"].contains(mode) && (16_000...2_000_000).contains(contextTokens) &&
        (1...Self.maxProcesses).contains(processes) && (minutes.map { (1...10_080).contains($0) } ?? true) &&
        (tokens.map { (1...2_000_000_000).contains($0) } ?? true)
    }
    var wire: [String: Any] {
        var wire: [String: Any] = ["mode": mode, "contextTokens": contextTokens, "processes": processes,
                                   "minutes": minutes.map { $0 as Any } ?? NSNull(), "tokens": tokens.map { $0 as Any } ?? NSNull()]
        if let structure { wire["structure"] = structure }
        if let resumeAtReset { wire["resumeAtReset"] = resumeAtReset }
        return wire
    }
}
/// One task a Panel lead dispatched to a member (chat_team ledger, newest last).
/// Read leniently: a field the Host drops or renames never hides the Team.
struct ChatPanelDispatch: Decodable, Equatable, Identifiable {
    var id: String
    var from: String; var fromName: String; var to: String; var toName: String
    var task: String; var taskTitle: String; var brief: String; var status: String
    var time: Double?; var ended: Double?; var evidence: Bool?
    private enum CodingKeys: String, CodingKey { case id, from, fromName, to, toName, task, taskTitle, brief, status, time, ended, evidence }
    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String { ((try? row.decodeIfPresent(String.self, forKey: key)) ?? nil) ?? "" }
        id = text(.id); from = text(.from); fromName = text(.fromName); to = text(.to); toName = text(.toName)
        task = text(.task); taskTitle = text(.taskTitle); brief = text(.brief); status = text(.status)
        time = (try? row.decodeIfPresent(Double.self, forKey: .time)) ?? nil
        ended = (try? row.decodeIfPresent(Double.self, forKey: .ended)) ?? nil
        evidence = (try? row.decodeIfPresent(Bool.self, forKey: .evidence)) ?? nil
    }
    /// Still running: queued for its member or in its member's hands.
    var running: Bool { status == "queued" || status == "working" }
    var statusLabel: String {
        switch status {
        case "queued": return "Starting"
        case "working": return "Working"
        case "done": return "Done"
        case "error": return "Failed"
        case "stopped": return "Stopped"
        case "limit_reached": return "Limit reached"
        case "superseded": return "Set aside"
        case "removed": return "Removed"
        case "interrupted": return "Interrupted"
        default: return status.isEmpty ? "Dispatched" : status.prefix(1).uppercased() + status.dropFirst()
        }
    }
}
struct ChatTeamRunUsage: Decodable, Equatable {
    var started: Double?; var ended: Double?; var tokens: Int?; var requests: Int?; var usageComplete: Bool?
}
struct ChatTeamSnapshot: Decodable, Equatable {
    /// The runtime's MAX_MEMBERS (chat_team.py), including the chat's own model.
    static let maxMembers = 12
    var enabled: Bool; var status: String; var activeMemberID: String?; var members: [ChatTeamMember]
    var activeMemberIDs: [String]?
    var execution: ChatTeamExecution?; var runUsage: ChatTeamRunUsage?; var limitReason: String?
    /// A Panel's dispatch ledger; absent for a Team.
    var dispatches: [ChatPanelDispatch]?
    var taskMode: Bool { execution?.mode == "task" }
    var panel: Bool { execution?.panel == true }
    var limitAdvice: String? {
        guard status == "limit_reached", let limitReason else { return nil }
        return limitReason + (["Time limit reached", "Token limit reached"].contains(limitReason)
                             ? ". Resume starts a new allowance."
                             : ". Clear the token limit in Run settings to continue.")
    }
    var active: ChatTeamMember? { members.first { $0.id == activeMemberID } }
    var needsInput: Bool { members.contains { $0.status == "needs_input" } }
    /// A member standing by (ready) after a message tagged others has nothing to resume.
    var canResume: Bool { enabled && !needsInput && ["stopped", "interrupted", "error", "limit_reached"].contains(status) && members.contains { !["done", "ready"].contains($0.status) } }
}

@MainActor extension ChatModel {
    var canConfigureTeam: Bool { connected && selectedID != nil && !busy && !branchBusy && teamRequest == nil }
    /// A working Team can be edited too; each member changes at its next safe boundary.
    var canEditTeam: Bool {
        canConfigureTeam || connected && selectedID != nil && busy && !interrupting && !branchBusy && teamRequest == nil && team?.enabled == true
    }
    /// The composer's roster picker stays open mid-turn for both Teams and solo chats.
    var canEditRoster: Bool {
        connected && selectedID != nil && !interrupting && !branchBusy && teamRequest == nil
    }
    /// Members an `@Name` tag can address, with their accents; none outside a Team.
    var mentionTargets: [ChatMentionTarget] {
        guard let team, team.enabled else { return [] }
        return team.members.map { ChatMentionTarget(id: $0.id, name: $0.name, route: $0.route, accent: NSColor(accent(for: $0.route))) }
    }
    func configureTeam(enabled: Bool, members: [[String: Any]], execution: ChatTeamExecution? = nil) {
        guard canEditTeam, let selectedID = stateChatID else { return }
        if busy, !enabled { teamNotice = "Stop the Team before turning it off."; return }
        guard (1...ChatTeamSnapshot.maxMembers).contains(members.count), members.allSatisfy({ member in
            guard let choice = member["choice"] as? String, let name = member["name"] as? String else { return false }
            return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && models.contains { $0.id == choice && $0.supportsTools }
        }) else { teamNotice = "Choose one to \(ChatTeamSnapshot.maxMembers) named members with enabled models."; return }
        let names = members.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .caseInsensitive, locale: nil) }
        guard Set(names).count == names.count else { teamNotice = "Give each member a different name, so an @name tag reaches one member."; return }
        if let execution, !execution.isValid { teamNotice = "Check the Team run settings."; return }
        let request = UUID().uuidString
        teamRequest = request; teamNotice = ""
        var command: [String: Any] = ["command": "configure_team", "id": selectedID, "request": request,
                                      "enabled": enabled, "members": members]
        if let execution { command["execution"] = execution.wire }
        if !inspectorCommand(command) {
            teamRequest = nil; teamNotice = "Chat is disconnected."
        }
    }
    func resumeTeam(member: String? = nil) {
        guard canConfigureTeam, team?.canResume == true, let selectedID = stateChatID else { return }
        let request = UUID().uuidString; teamRequest = request; teamNotice = ""
        var command: [String: Any] = ["command": "team_resume", "id": selectedID, "request": request]
        if let member { command["member"] = member }
        if !inspectorCommand(command) { teamRequest = nil; teamNotice = "Chat is disconnected." }
    }
    func isStreaming(_ entry: ChatEntry, fallback: Bool) -> Bool {
        guard let memberID = entry.memberID else { return fallback }
        guard busy, team?.enabled == true,
              let member = team?.members.first(where: { $0.id == memberID && $0.status == "working" }),
              let contribution = member.contributionID, contribution == entry.contributionID else { return false }
        return entries.last(where: { $0.memberID == memberID && $0.contributionID == contribution })?.id == entry.id
    }
    /// One reverse pass per render, rather than one history scan per row.
    /// Only the latest row in each working member's current contribution lives.
    func streamingEntryIDs() -> Set<String> {
        guard busy else { return [] }
        var result: Set<String> = []
        if let last = entries.last, last.memberID == nil { result.insert(last.id) }
        guard team?.enabled == true else { return result }
        var pending: [String: String] = [:]
        for member in team?.members ?? [] where member.status == "working" {
            if let contribution = member.contributionID { pending[member.id] = contribution }
        }
        for entry in entries.reversed() {
            if pending.isEmpty { break }
            if let member = entry.memberID, let contribution = pending[member], contribution == entry.contributionID {
                result.insert(entry.id); pending.removeValue(forKey: member)
            }
        }
        return result
    }
    var canChangeBranch: Bool { connected && selectedID != nil && !busy && !branchBusy && sideChat?.busy != true && !sideOpening }
    var canSendSide: Bool {
        connected && sideChat != nil && !branchBusy && !sideOpening && pendingSideText == nil && sideChat?.interrupting != true
            && !sideDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// Which chat a hand-opened check report belongs to.
    var checkReportKey: String? { selected.map { $0.id + "|" + $0.workspace } }
    /// Open a check report beside the chat on screen (File › Open Check Report…).
    func openCheckReport(_ url: URL) {
        guard let key = checkReportKey else { return }
        checkReports[key] = url; showInspector(.checks)
    }
    func showInspector(_ tab: ChatInspectorTab) {
        inspectorTab = tab; inspectorVisible = true
    }
    func refreshChanges() {
        guard connected, let selectedID = stateChatID else { return }
        if gitChangesLoading { changesRefreshPending = true; return }
        let request = UUID().uuidString; changesRequest = request; changesRefreshPending = false
        gitChangesLoading = true; inspectorNotice = ""
        if !inspectorCommand(["command": "inspect_git", "id": selectedID, "request": request]) { gitChangesLoading = false; changesRequest = nil }
    }
    func refreshChanges(now: TimeInterval) {
        refreshChanges()
        stampChangesRefresh(now)
    }
    /// Completed patch and shell rows in the selected transcript. Reads and in-flight calls stay out.
    var fileToolFingerprint: String {
        entries.compactMap { entry in
            guard entry.kind == "tool", entry.detail != "Running\u{2026}" else { return nil }
            let edited = !entry.changedFiles.isEmpty
            let mutation = entry.tool == "apply_patch" || entry.tool == "run_shell"
            guard edited || mutation else { return nil }
            return entry.id + "\t" + (entry.tool ?? "") + "\t" + entry.changedFiles.joined(separator: "\t")
        }.joined(separator: "\n")
    }
    func primeChangesActivity() {
        let clock = changesActivity
        clock.signature = fileToolFingerprint
        clock.seenTools = true
    }
    func noteCompletedFileTools(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let clock = changesActivity
        let signature = fileToolFingerprint
        let changed = clock.seenTools && signature != clock.signature
        clock.signature = signature
        clock.seenTools = true
        if changed { scheduleChangesRefresh(now: now) }
    }
    /// Coalesce file-editing tool completions. Manual refresh stays immediate.
    func scheduleChangesRefresh(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard connected, stateChatID != nil else { return }
        let clock = changesActivity
        // A slow live read should still reach the pane. Only explicit requests
        // supersede an in-flight result. The next visible tick flushes edits.
        if gitChangesLoading || now < clock.notBefore {
            clock.dirty = true
            return
        }
        clock.dirty = false
        refreshChanges(now: now)
    }
    func flushScheduledChanges(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard connected else { changesActivity.dirty = false; return }
        guard changesActivity.dirty else { return }
        scheduleChangesRefresh(now: now)
    }
    /// One tick of the visible pane's lifecycle task. It remains alive for the
    /// run even when a sample finds no edits, so the next completion is seen.
    @discardableResult
    func pollChangesActivity(chat: String, workspace: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard connected, inspectorVisible, inspectorTab == .changes, busy,
              selectedID == chat, stateChatID == chat, selected?.workspace == workspace else { return false }
        noteCompletedFileTools(now: now)
        flushScheduledChanges(now: now)
        return true
    }
    var changesActivityDirty: Bool { changesActivity.dirty }
    private func stampChangesRefresh(_ now: TimeInterval) {
        let clock = changesActivity
        clock.notBefore = now + ChangesLiveClock.interval
        clock.dirty = false
    }
    func presentation(for author: ChatFileAuthor) -> ProviderPresentation? {
        if let member = team?.members.first(where: { $0.id == author.memberID }) {
            return models.first { $0.route == member.route && $0.account == member.account }?.presentation
        }
        return models.first { $0.route == author.route }?.presentation
    }
    func fileAuthors() -> [String: ChatFileAuthor] {
        var authors: [String: ChatFileAuthor] = [:]
        for entry in entries where entry.kind == "tool" && entry.detail != "Running\u{2026}" {
            guard let memberID = entry.memberID, !memberID.isEmpty else { continue }
            let author = ChatFileAuthor(memberID: memberID, name: entry.memberName ?? "", route: entry.route)
            for path in entry.changedFiles where !path.isEmpty { authors[path] = author }
        }
        return authors
    }
    var runningProcessCount: Int { processes.filter(\.running).count }
    /// The pane's poll leaves a notice in place; the refresh button clears it.
    func refreshProcesses(userInitiated: Bool = false) {
        guard connected, let selectedID = stateChatID else { return }
        if userInitiated { processesNotice = "" }
        inspectorCommand(["command": "processes", "id": selectedID])
    }
    func stopProcess(_ id: String) {
        guard connected, let selectedID = stateChatID, let index = processes.firstIndex(where: { $0.id == id && $0.status == "running" }) else { return }
        processesNotice = ""
        if inspectorCommand(["command": "stop_process", "id": selectedID, "process": id]) { processes[index].status = "stopping" }
        else { processesNotice = "Chat is disconnected." }
    }
    func clearFinishedProcesses() {
        guard connected, let selectedID = stateChatID, processes.contains(where: { !$0.running }) else { return }
        processesNotice = ""
        if !inspectorCommand(["command": "clear_processes", "id": selectedID]) { processesNotice = "Chat is disconnected." }
    }
    func refreshBranches() {
        guard connected, let selectedID = stateChatID, !branchBusy else { return }
        if branchesLoading { branchesRefreshPending = true; return }
        let request = UUID().uuidString; branchesRequest = request; branchesRefreshPending = false
        branchesLoading = true; branchNotice = ""
        if !inspectorCommand(["command": "branches", "id": selectedID, "request": request]) { branchesLoading = false; branchesRequest = nil }
    }
    func branchAction(_ action: String, branch: String? = nil, path: String? = nil, branchBytes: String? = nil) {
        guard canChangeBranch, let selectedID = stateChatID else { return }
        var command: [String: Any] = ["command": "branch_action", "id": selectedID, "action": action]
        if let branch { command["branch"] = branch }
        if let path { command["path"] = path }
        if let branchBytes { command["branchBytes"] = branchBytes }
        let request = UUID().uuidString; command["request"] = request
        branchRequest = request; branchesRequest = request; branchesRefreshPending = false; branchesLoading = false
        branchBusy = true; branchNotice = ""
        if !inspectorCommand(command) { branchBusy = false; branchRequest = nil; branchesRequest = nil; branchNotice = "Chat is disconnected." }
    }
    func openSideChat(choice: String, effort: String) {
        guard connected, let selectedID = stateChatID, !branchBusy, !sideOpening, sideChat == nil else { return }
        sideOpening = true; sideNotice = ""
        let request = UUID().uuidString
        sideRequests[selectedID] = request
        if !inspectorCommand(["command": "open_side", "id": selectedID, "choice": choice, "effort": effort, "request": request]) {
            sideOpening = false; sideNotice = "Chat is disconnected."
        }
    }
    func setSideModel(choice: String, effort: String) {
        guard let selectedID = stateChatID, let side = sideChat, !side.busy, !branchBusy, pendingSideText == nil else { return }
        inspectorCommand(["command": "side_model", "id": selectedID, "side": side.id, "choice": choice, "effort": effort])
    }
    func sendSide() {
        guard canSendSide, let selectedID = stateChatID, let side = sideChat else { return }
        pendingSideText = sideDraft; sideNotice = ""
        if !inspectorCommand(["command": "side_send", "id": selectedID, "side": side.id, "text": sideDraft]) {
            pendingSideText = nil; sideNotice = "Chat is disconnected."
        }
    }
    func stopSide() {
        guard let selectedID = stateChatID, let side = sideChat, side.busy else { return }
        inspectorCommand(["command": "side_stop", "id": selectedID, "side": side.id])
    }
    func closeSideChat() {
        if let selectedID = stateChatID {
            var command: [String: Any] = ["command": "close_side", "id": selectedID]
            if let side = sideChat { command["side"] = side.id }
            if let request = sideRequests[selectedID] { command["request"] = request }
            inspectorCommand(command)
            sideRequests[selectedID] = nil
        }
        sideChat = nil; sideDraft = ""; sideNotice = "Temporary conversation discarded."; sideOpening = false; pendingSideText = nil
    }
    func resetInspector(clearSessions: Bool = false) {
        if clearSessions, let stateChatID { sideRequests[stateChatID] = nil }
        changesActivity.reset()
        gitOverview = ChatGitOverviewState()
        gitChanges = nil; gitChangesLoading = false; branches = nil; branchesLoading = false; branchBusy = false
        changesRequest = nil; changesRefreshPending = false; branchesRequest = nil; branchesRefreshPending = false; branchRequest = nil
        inspectorNotice = ""; branchNotice = ""; agents = []; inspectedAgentID = nil
        team = nil; teamNotice = ""; teamRequest = nil
        sideChat = nil; sideNotice = ""; sideOpening = false; pendingSideText = nil
        processes = []; processesNotice = ""
        if let stateChatID { blackboard.reset(stateChatID) }
    }
    func consumeInspector(_ event: [String: Any], changes: ChatChanges?) {
        guard let chat = event["chat"] as? String, chat == stateChatID else { return }
        func decoded<T: Decodable>(_ value: Any?, as type: T.Type) -> T? {
            guard let value, JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }
        switch event["event"] as? String {
        case "team":
            if let request = event["request"] as? String {
                guard request == teamRequest else { return }
                teamRequest = nil
            }
            var notice = event["notice"] as? String ?? ""
            // An older Host kept for its pending work refuses fields this build
            // sends (a Panel's ranks): say why, not only what it refused.
            if hostBuildMismatch, !notice.isEmpty {
                let label = hostBuild.map { build in build.build.map { "\(build.version) build \($0)" } ?? build.version } ?? "an older build"
                notice += "\nThe Chat Host is still \(label), kept for a chat's pending work or question. Finish or stop it, then quit and reopen Provider Hub."
            }
            func rejectTeamUpdate(_ reason: String) {
                let message = "Team could not refresh. Reopen the chat to reload it."
                let visibleNotice = notice.isEmpty ? message : notice + "\n" + message
                // Repeated invalid status polls should not flood the log.
                if teamNotice != visibleNotice { NSLog("Provider Hub: Team update rejected for %@: %@", chat, reason) }
                teamNotice = visibleNotice
            }
            guard let value = event["team"] else { rejectTeamUpdate("missing team field"); return }
            if !(value is NSNull) {
                guard JSONSerialization.isValidJSONObject(value) else { rejectTeamUpdate("invalid snapshot JSON"); return }
                do {
                    // From the worker's bytes: member names must arrive exactly as it compares them.
                    guard let snapshot = try payload(ChatTeamSnapshot.self, "team") else { rejectTeamUpdate("missing team field"); return }
                    guard (1...ChatTeamSnapshot.maxMembers).contains(snapshot.members.count) else {
                        rejectTeamUpdate("expected 1...\(ChatTeamSnapshot.maxMembers) members, received \(snapshot.members.count)"); return
                    }
                    guard Set(snapshot.members.map(\.id)).count == snapshot.members.count,
                          snapshot.members.allSatisfy({ !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                        rejectTeamUpdate("missing or duplicate member IDs"); return
                    }
                    // A poll that found nothing new must not redraw the Team's cards.
                    if snapshot != team { team = snapshot }
                } catch { rejectTeamUpdate(String(describing: error)); return }
            } else if team != nil { team = nil }
            if teamNotice != notice { teamNotice = notice }
        case "git_changes":
            if let workspace = event["workspace"] as? String, workspace != selected?.workspace { return }
            guard event["request"] as? String == changesRequest else { return }
            if changesRefreshPending { gitChangesLoading = false; refreshChanges(now: ProcessInfo.processInfo.systemUptime); return }
            gitChanges = changes; gitChangesLoading = false
            changesRequest = nil
            inspectorNotice = event["notice"] as? String ?? ""
        case "branches":
            if let workspace = event["workspace"] as? String, workspace != selected?.workspace { return }
            guard event["request"] as? String == branchesRequest else { return }
            if branchesRefreshPending && !branchBusy { branchesLoading = false; refreshBranches(); return }
            branches = decoded(event["branches"], as: ChatBranchesSnapshot.self); branchesLoading = false
            branchesRequest = nil; branchesRefreshPending = false
            if let notice = event["notice"] as? String { branchNotice = notice }
        case "branch_state":
            guard event["request"] as? String == branchRequest else { return }
            branchBusy = event["busy"] as? Bool ?? false
            branchNotice = event["notice"] as? String ?? ""
            if !branchBusy { branchRequest = nil; refreshGitStatus(); if inspectorVisible && inspectorTab == .changes { refreshChanges() } }
        case "agents":
            agents = decoded(event["agents"], as: [ChatAgent].self) ?? []
        case "agent_entry":
            guard isObserved(chat), let id = event["agent"] as? String, let index = agents.firstIndex(where: { $0.id == id }),
                  let entry = decoded(event["entry"], as: ChatEntry.self) else { return }
            if let row = agents[index].entries.firstIndex(where: { $0.id == entry.id }) { agents[index].entries[row] = entry }
            else { agents[index].entries.append(entry) }
        case "agent_delta":
            guard isObserved(chat), let id = event["agent"] as? String, let index = agents.firstIndex(where: { $0.id == id }),
                  let entryID = event["id"] as? String, let row = agents[index].entries.firstIndex(where: { $0.id == entryID }) else { return }
            agents[index].entries[row].text = streamedText(agents[index].entries[row].text, event: event, baseOffset: agents[index].entries[row].textOffset ?? 0)
        case "side":
            guard let request = event["request"] as? String, request == sideRequests[chat] else { return }
            let previousUserIDs = Set(sideChat?.entries.filter { $0.kind == "user" }.map(\.id) ?? [])
            guard let incoming = decoded(event["side"], as: ChatSide.self) else {
                sideChat = nil; sideOpening = false; pendingSideText = nil
                sideNotice = event["notice"] as? String ?? ""; return
            }
            // Only the request owned by this parent can open/restore its side.
            sideChat = incoming; sideOpening = false; sideNotice = incoming.notice ?? ""
            if let pending = pendingSideText, incoming.entries.contains(where: { $0.kind == "user" && $0.text == pending && !previousUserIDs.contains($0.id) }) {
                if sideDraft == pending { sideDraft = "" }; pendingSideText = nil
            }
            if !sideNotice.isEmpty { pendingSideText = nil }
        case "side_delta":
            guard isObserved(chat), let request = event["request"] as? String, request == sideRequests[chat] else { return }
            guard let id = event["side"] as? String, sideChat?.id == id, let entryID = event["id"] as? String,
                  let index = sideChat?.entries.firstIndex(where: { $0.id == entryID }) else { return }
            if let text = sideChat?.entries[index].text { sideChat?.entries[index].text = streamedText(text, event: event, baseOffset: sideChat?.entries[index].textOffset ?? 0) }
        case "side_accepted":
            guard let request = event["request"] as? String, request == sideRequests[chat],
                  event["side"] as? String == sideChat?.id else { return }
            if let pending = pendingSideText, sideDraft == pending { sideDraft = "" }
            pendingSideText = nil
        case "side_error", "side_rejected":
            guard sideOpening || (event["side"] as? String) == sideChat?.id else { return }
            sideNotice = event["message"] as? String ?? "Side Chat could not complete the request."
            sideOpening = false; pendingSideText = nil
        case "processes":
            // Decode row by row so one malformed process cannot hide the rest.
            let rows = (event["processes"] as? [Any] ?? []).compactMap { decoded($0, as: ChatProcess.self) }
            // An unchanged poll must not republish the whole Chat window.
            if rows != processes { processes = rows }
            // A snapshot without a notice keeps the last one, so a poll cannot
            // wipe a Stop result before it is read. Actions in the tab clear it.
            if let notice = event["notice"] as? String { processesNotice = notice }
        case "blackboard":
            blackboard.consume(chat: chat, event: event) { try? payload(ChatBlackboardSnapshot.self, "blackboard") }
        case "todos":
            let snapshot = decoded(event["todos"], as: ChatTodoSnapshot.self)
            if snapshot != todos { todos = snapshot }
            todosNotice = event["notice"] as? String ?? ""
        case "team_tasks":
            // An unchanged poll must not redraw the chips and close what is open on them.
            let tasks = decoded(event["tasks"], as: [ChatTeamTask].self) ?? []
            if tasks != teamTasks { teamTasks = tasks }
            let tasksNotice = event["notice"] as? String ?? ""
            if tasksNotice != teamTasksNotice { teamTasksNotice = tasksNotice }
            if !isOnBoard(chat) { settleTask(refused: !tasksNotice.isEmpty) }
        default: break
        }
    }
}
