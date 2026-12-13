import SwiftUI

// A live activity strip under the transcript, on its reading column. One
// working speaker stays a single line in the transcript's own words ("Running
// swift build -c release", "Editing main.swift", "Thinking…"). Several speakers
// collapse to counts by state, with each member's provider icon on that
// count, and expand back to those same lines. A click on a line jumps to
// that member's current row. Nothing here is invented status.

private typealias Semantic = HubTheme.Semantic

extension ChatModel {
    /// Scroll the transcript to an entry's row (or the fold holding it).
    func jump(to entryID: String) {
        jumpRequest = ChatJumpRequest(id: entryID, token: (jumpRequest?.token ?? 0) + 1)
    }
}

/// What one speaker is doing right now, read from their newest row.
struct ChatActivity: Identifiable, Equatable {
    var id: String
    var name: String
    var route: String
    var verb: String
    var providerActivityLine: String?
    var subject = ""
    var code = false
    /// The row to jump to; nil while the speaker has no row of its own yet.
    var entryID: String?
    /// Shimmers while something is actually running; a wait sits still.
    var live = true

    init(id: String, name: String, route: String, verb: String, subject: String = "", code: Bool = false,
         entryID: String? = nil, live: Bool = true) {
        self.id = id; self.name = name; self.route = route; self.verb = verb
        self.subject = subject; self.code = code; self.entryID = entryID; self.live = live
    }

    /// A working speaker described by its newest row: a running tool reads
    /// as that tool's live phrasing, a streaming reply as "Replying…", and
    /// a model request in flight from its latest published activity, if available.
    init(id: String, name: String, route: String, entry: ChatEntry?, streaming: Bool) {
        self.id = id; self.name = name; self.route = route
        self.entryID = entry?.id
        if let entry, entry.kind == "tool", entry.detail == "Running…" {
            let display = ChatToolDisplay.describe(tool: entry.tool, summary: entry.summary ?? entry.text, live: true)
            verb = display.verb; subject = display.subject; code = display.code
        } else if let entry, entry.kind == "assistant", streaming, !ChatReplySources.isBlank(entry.text) {
            verb = "Replying…"
        } else if ChatProviderActivity.supports(route: route) {
            verb = "Working…"
            if streaming { providerActivityLine = entry?.providerActivityLine }
        } else {
            verb = "Thinking…"
        }
    }

    /// The strip's rows for the current state, in Team roster order; a solo
    /// chat has one row for its model. Empty while nothing runs. While Stop
    /// is in flight, `transition` is the turn's own status ("Stopping…"): the
    /// newest rows still show the work being cancelled, so each line says
    /// that instead. An update cancels nothing, so it has no transition.
    static func current(entries: [ChatEntry], team: ChatTeamSnapshot?, busy: Bool, liveEntryIDs: Set<String>,
                        transition: String? = nil, label: (String) -> String) -> [ChatActivity] {
        guard busy else { return [] }
        // Match the outline's presentation-only filter so every enabled jump
        // still names a visible row, including while a reaction is running.
        let rows = speakers(entries: entries, team: team, liveEntryIDs: liveEntryIDs, label: label)
        guard let transition, !transition.isEmpty else { return rows }
        return rows.map { row in
            var row = row
            row.verb = transition; row.providerActivityLine = nil; row.subject = ""; row.code = false; row.live = true
            return row
        }
    }

    private static func speakers(entries: [ChatEntry], team: ChatTeamSnapshot?, liveEntryIDs: Set<String>,
                                 label: (String) -> String) -> [ChatActivity] {
        if let team, team.enabled {
            let active = team.members.filter { ["working", "continuing", "waiting"].contains($0.status) }
            // Most history belongs to older runs. Index by contribution so a
            // member with no new row costs one shared scan at startup. Older
            // records can omit the run ID, so also match the member itself.
            let byRun = Dictionary(grouping: active.indices, by: { active[$0].contributionID })
            var latest = Array<ChatEntry?>(repeating: nil, count: active.count)
            var remaining = active.count
            for entry in entries.reversed() {
                if remaining == 0 { break }
                guard let members = byRun[entry.contributionID], let id = entry.memberID, !entry.isHiddenReaction else { continue }
                for index in members where latest[index] == nil && active[index].id == id {
                    latest[index] = entry
                    remaining -= 1
                }
            }
            return zip(active, latest).compactMap { member, latest in
                switch member.status {
                case "working":
                    if member.memberStoppedByUser == true {
                        return ChatActivity(id: member.id, name: member.name, route: member.route, verb: "Stopping…", entryID: latest?.id)
                    }
                    return ChatActivity(id: member.id, name: member.name, route: member.route, entry: latest,
                                        streaming: latest.map { liveEntryIDs.contains($0.id) } ?? false)
                case "continuing":
                    return ChatActivity(id: member.id, name: member.name, route: member.route, verb: "Continuing…", entryID: latest?.id)
                case "waiting":
                    let reason = member.waitReason?.isEmpty == false ? member.waitReason! : member.nextStep
                    return ChatActivity(id: member.id, name: member.name, route: member.route, verb: "Waiting",
                                        subject: reason, entryID: latest?.id, live: false)
                default:
                    return nil
                }
            }
        }
        let last = entries.last { !$0.isHiddenReaction }
        let route = last?.route ?? ""
        return [ChatActivity(id: "solo-" + route, name: label(route), route: route, entry: last,
                             streaming: last.map { liveEntryIDs.contains($0.id) } ?? false)]
    }
}

struct ChatActivityStrip: View {
    @ObservedObject var model: ChatModel
    @ObservedObject private var textUpdates: ChatModel.TranscriptTextUpdates
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    init(model: ChatModel) {
        self.model = model
        self.textUpdates = model.transcriptTextUpdates
    }

    var body: some View {
        let rows = ChatActivity.current(entries: model.entries, team: model.team, busy: model.busy,
                                        liveEntryIDs: model.streamingEntryIDs(),
                                        transition: transition, label: { model.label(for: $0) })
        // Reserve the summary button's height for the entire multi-member
        // turn. Switching between zero, one and several active members then
        // updates the line without moving the transcript above it.
        let teamTurn = model.busy && model.team?.enabled == true && (model.team?.members.count ?? 0) > 1
        if teamTurn || !rows.isEmpty {
            VStack(alignment: .leading, spacing: textStyle.scaled(3)) {
                if rows.count > 1 { summary(rows) }
                if rows.count == 1 || expanded {
                    ForEach(rows) { row in
                        activityRow(row)
                    }
                }
            }
            // No panel or rule of its own: the lines float on the reading
            // column, which the window sets, between the transcript and what
            // is docked under it.
            .frame(minHeight: teamTurn ? textStyle.scaled(28) : nil)
            .padding(.top, textStyle.scaled(4)).padding(.bottom, textStyle.scaled(10))
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Live activity")
            .accessibilityHidden(rows.isEmpty)
        }
    }

    /// The turn's status while Stop is in flight. A reconnect snapshot can
    /// carry a raw tool summary there, so it always reads "Stopping…".
    private var transition: String? {
        model.interrupting ? "Stopping…" : nil
    }

    private func summary(_ rows: [ChatActivity]) -> some View {
        let buckets = ChatActivityBuckets.group(rows.map {
            ChatActivityBuckets.Row(id: $0.id, name: $0.name, route: $0.route, verb: $0.verb, live: $0.live)
        })
        return ChatSharedActivitySummary(buckets: buckets, expanded: expanded, ink: Semantic.ink,
            secondary: Semantic.secondaryInk, scale: textStyle.scaled(1), accent: { model.accent(for: $0.route) },
            onToggle: toggleExpanded) { person in
                ChatProviderIcon(presentation: model.route(named: person.route)?.presentation, size: textStyle.scaled(13))
            }
    }

    private func toggleExpanded() {
        if reduceMotion { expanded.toggle() }
        else { withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() } }
    }

    private func activityRow(_ row: ChatActivity) -> some View {
        HStack(spacing: 8) {
            jumpButton(row)
            if let delegate = shelvableDelegate(row) {
                backgroundButton(delegate)
            }
        }
    }

    /// The helper behind this line, while it still works. The line reads its
    /// speaker's newest row, so a running helper is that row; a recorded row
    /// carries its result instead and no longer offers the action. A turn
    /// that is stopping or taking an update reads its own status instead:
    /// there is nothing to shelve then.
    private func shelvableDelegate(_ row: ChatActivity) -> ChatEntry? {
        guard transition == nil else { return nil }
        guard let entryID = row.entryID else { return nil }
        guard let entry = model.entries.first(where: { $0.id == entryID }) else { return nil }
        guard entry.kind == "tool", entry.tool == "delegate", entry.detail == "Running…" else { return nil }
        guard entry.recorded == false else { return nil }
        return entry
    }

    private func jumpButton(_ row: ChatActivity) -> some View {
        let activity = row.providerActivityLine.map(ChatMarkdownBlocks.inline)
        let spokenVerb = activity.map { String($0.characters) } ?? row.verb
        return Button {
            if let entryID = row.entryID { model.jump(to: entryID) }
        } label: {
            activityLabel(row, formattedVerb: activity)
        }
        .buttonStyle(.plain)
        .disabled(row.entryID == nil)
        .help(row.entryID == nil ? "" : "Show " + row.name + "’s current row")
        .accessibilityLabel(row.name + " " + spokenVerb + (row.subject.isEmpty ? "" : " " + row.subject))
    }

    /// Shelving the helper, beside the line that shows it working: the
    /// helper keeps running in the background and this chat carries on.
    private func backgroundButton(_ delegate: ChatEntry) -> some View {
        Button { model.backgroundDelegate(delegate) } label: {
            Text("Run in background").font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Semantic.secondaryInk)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(Semantic.raisedSurface))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Run the helper in the background")
        .help("Let this helper keep working in the background; this chat carries on without it")
    }

    private func activityLabel(_ row: ChatActivity, formattedVerb: AttributedString?) -> some View {
        ChatSharedActivityLabel(name: row.name, verb: row.verb,
            subject: row.subject, code: row.code, live: row.live,
            accent: model.accent(for: row.route), ink: Semantic.ink, secondary: Semantic.secondaryInk,
            scale: textStyle.scaled(1), truncatesVerb: formattedVerb != nil, formattedVerb: formattedVerb) {
                ChatProviderIcon(presentation: model.route(named: row.route)?.presentation, size: textStyle.scaled(13))
            }
    }
}
