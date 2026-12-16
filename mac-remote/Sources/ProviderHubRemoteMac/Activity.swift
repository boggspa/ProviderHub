import Foundation
import ProviderHubRemoteCore

// What each lane is doing right now, in the desktop's own words. These rules
// are the iOS companion's (ChatSharedActivity.swift and CompanionActivity.swift),
// which live in a SwiftUI package this app cannot import. They are restated
// here unchanged; they belong in ProviderHubRemoteCore.

/// The desktop's live wording, driven only by the newest row in the current
/// contribution. Historical tool calls never keep a member looking active.
struct ActivityDescription: Equatable {
    var verb: String
    var subject = ""
    var code = false
    var live = true

    static func describe(status: String, kind: String = "", tool: String? = nil, summary: String? = nil,
                         runningTool: Bool = false, streaming: Bool = false, reason: String = "",
                         stopping: Bool = false, transition: String? = nil) -> Self {
        if let transition, !transition.isEmpty { return Self(verb: transition) }
        if stopping { return Self(verb: "Stopping…") }
        if status == "waiting" { return Self(verb: "Waiting", subject: reason, live: false) }
        if status == "continuing" { return Self(verb: "Continuing…") }
        if kind == "tool", runningTool {
            let display = ChatToolDisplay.describe(tool: tool, summary: summary, live: true)
            return Self(verb: display.verb, subject: display.subject, code: display.code)
        }
        if kind == "assistant", streaming { return Self(verb: "Replying…") }
        return Self(verb: "Thinking…")
    }
}

struct Activity: Identifiable, Equatable {
    var id: String
    var name: String
    var route: String
    var entryID: String
    var description: ActivityDescription

    static func current(entries: [RemoteEntry], members: [RemoteValue], teamEnabled: Bool,
                        busy: Bool, transition: String? = nil, authoritative: RemoteValue = .null,
                        soloName: String = "Assistant", soloRoute: String = "") -> [Self] {
        guard busy else { return [] }
        if case .array(let rows) = authoritative["rows"] {
            return rows.map { row in
                Self(id: row["id"].text, name: row["name"].text, route: row["route"].text, entryID: row["entryID"].text,
                     description: .describe(status: row["status"].text, kind: row["kind"].text,
                        tool: row["tool"].text, summary: row["summary"].text, runningTool: row["runningTool"].flag,
                        streaming: row["streaming"].flag, reason: row["reason"].text, stopping: row["stopping"].flag,
                        transition: transition))
            }
        }
        // Older hosts already send enough of the newest tool row for useful
        // fallback activity. New hosts supply rows even outside the tail.
        if teamEnabled {
            return members.compactMap { member in
                let status = member["status"].text
                guard ["working", "continuing", "waiting"].contains(status) else { return nil }
                let contribution = member["contributionID"].text
                let entry = entries.last {
                    $0.memberID == member["id"].text && (contribution.isEmpty || $0.contributionID == contribution) &&
                    !($0.tool == "react_to_message" && !$0.isError)
                }
                let reason = member["waitReason"].text.isEmpty ? member["nextStep"].text : member["waitReason"].text
                return Self(id: member["id"].text, name: member["name"].text, route: member["route"].text,
                    entryID: entry?.id ?? "", description: .describe(status: status, kind: entry?.role ?? "",
                        tool: entry?.tool, summary: entry?.summary.isEmpty == false ? entry?.summary : entry?.text,
                        runningTool: entry?.detail == "Running…", streaming: entry?.isLive == true && entry?.text.isEmpty == false,
                        reason: reason, stopping: member["memberStoppedByUser"].flag, transition: transition))
            }
        }
        let entry = entries.last { !($0.tool == "react_to_message" && !$0.isError) }
        return [Self(id: "solo-" + soloRoute, name: soloName, route: soloRoute, entryID: entry?.id ?? "",
            description: .describe(status: "working", kind: entry?.role ?? "", tool: entry?.tool,
                summary: entry?.summary.isEmpty == false ? entry?.summary : entry?.text,
                runningTool: entry?.detail == "Running…", streaming: entry?.isLive == true && entry?.text.isEmpty == false,
                transition: transition))]
    }

    /// A recorded streaming flag describes the row's transport state, not
    /// whether that model round is still active. Match the desktop's
    /// current-entry selection so empty placeholders from previous rounds
    /// cannot split a tool fold.
    static func liveEntryIDs(entries: [RemoteEntry], runIsOpen: Bool, activities: [Activity]) -> Set<String> {
        guard runIsOpen else { return [] }
        if !activities.isEmpty {
            return Set(activities.filter { $0.description.live && !$0.entryID.isEmpty }.map(\.entryID))
        }
        // Solo hosts without activity metadata can still identify their last
        // row. Team liveness requires the member's current contribution.
        guard let last = entries.last, last.memberID.isEmpty, last.memberName.isEmpty else { return [] }
        return [last.id]
    }

    /// One line for the activity strip: who, doing what, on what.
    var line: String {
        [name, description.verb, description.subject].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// The collapsed strip's counts: rows that share a state, in roster order.
/// A shell is "Running a command"; every other tool keeps its own live verb.
/// ChatActivityBuckets in ChatSharedActivity.swift, restated.
struct ActivityBucket: Equatable {
    var title: String
    var people: [Activity]
    var live: Bool

    static func group(_ rows: [Activity]) -> [ActivityBucket] {
        var buckets: [ActivityBucket] = []
        for row in rows {
            let title = Self.title(for: row.description.verb)
            if let index = buckets.firstIndex(where: { $0.title == title }) {
                buckets[index].people.append(row)
                buckets[index].live = buckets[index].live || row.description.live
            } else {
                buckets.append(ActivityBucket(title: title, people: [row], live: row.description.live))
            }
        }
        return buckets
    }

    static func title(for verb: String) -> String {
        switch verb {
        case "Running", "Ran", "Running a command", "Ran a command": return "Running a command"
        case "Interrupting for your update…": return "Interrupting for your update"
        default: return verb.hasSuffix("…") ? String(verb.dropLast()) : verb
        }
    }

    static func overview(_ buckets: [ActivityBucket]) -> String {
        overviewGroups(buckets).map { "\($0.people.count) \($0.title)" }.joined(separator: " · ")
    }

    /// The overview's states with who is in each, in roster order, so the
    /// strip can draw each member's mark beside its count.
    static func overviewGroups(_ buckets: [ActivityBucket]) -> [ActivityBucket] {
        let order = ["working", "waiting", "stopping", "interrupting for your update"]
        var groups: [String: ActivityBucket] = [:]
        for bucket in buckets {
            let title: String
            switch bucket.title {
            case "Waiting": title = "waiting"
            case "Stopping": title = "stopping"
            case "Interrupting for your update": title = "interrupting for your update"
            default: title = "working"
            }
            var group = groups[title] ?? ActivityBucket(title: title, people: [], live: false)
            group.people += bucket.people
            group.live = group.live || bucket.live
            groups[title] = group
        }
        return order.compactMap { groups[$0] }
    }
}

/// The Mac's to-do snapshot (its "todos" control panel) as lanes: the chat's
/// own list when solo, every member's and the shared list in a Team.
struct TodoLists: Equatable {
    struct Lane: Equatable {
        var id: String
        var name: String
        var route: String
        var items: [ChatTodoItem]
        var done: Int
        var total: Int
    }
    var team: Bool
    var lanes: [Lane]
    var shared: Lane?
    var all: [Lane] { lanes + (shared.map { [$0] } ?? []) }
    var isEmpty: Bool { all.allSatisfy { $0.items.isEmpty } }

    init?(_ value: RemoteValue?) {
        guard let value, case .object = value else { return nil }
        team = value["team"].flag
        lanes = value["lanes"].rows.map(Self.lane)
        shared = value["shared"].object.isEmpty ? nil : Self.lane(value["shared"])
    }

    static func lane(_ row: RemoteValue) -> Lane {
        let items = row["items"].rows.compactMap { item -> ChatTodoItem? in
            guard let status = ChatTodoItem.Status(rawValue: item["status"].text), !item["content"].text.isEmpty else { return nil }
            return ChatTodoItem(id: item["id"].text, content: item["content"].text, status: status, owner: item["ownerName"].text)
        }
        // The host's counts cover the whole list; a long one may arrive shortened.
        let counted = ChatTodoChecklist.progress(items)
        return Lane(id: row["id"].text.isEmpty ? "shared" : row["id"].text, name: row["name"].text, route: row["route"].text,
                    items: items, done: row["done"].optionalInt ?? counted.done, total: max(row["total"].optionalInt ?? 0, counted.total))
    }
}
