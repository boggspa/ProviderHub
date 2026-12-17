import Foundation

/// The context figures the selected chat's host has actually reported.
public struct CompanionContext: Equatable {
    public struct Usage: Equatable {
        public let used: Int?
        public let limit: Int?

        public var fraction: Double {
            guard let used, let limit, limit > 0 else { return 0 }
            return min(1, max(0, Double(used) / Double(limit)))
        }

        public var readout: String {
            if let limit { return (used.map(Self.count) ?? "—") + " / " + Self.count(limit) }
            return used.map { Self.count($0) + " used" } ?? "Awaiting usage"
        }

        private static func count(_ n: Int) -> String {
            let divisor: Double, suffix: String
            switch n {
            case 1_000_000...: (divisor, suffix) = (1_000_000, "M")
            case 1_000...: (divisor, suffix) = (1_000, "K")
            default: return String(n)
            }
            let value = String(format: "%.1f", Double(n) / divisor)
            return (value.hasSuffix(".0") ? String(value.dropLast(2)) : value) + suffix
        }
    }

    public struct Seat: Identifiable, Equatable {
        public let id: String
        public let name: String
        public let model: String
        public let route: String
        public let status: ChatRosterMark
        public var working: Bool { status == .working }
        public let usage: Usage
    }

    public let isTeam: Bool
    public let seats: [Seat]
    public var title: String { isTeam ? "Team context" : "Model context" }

    public init(chat: RemoteChat, configuration: RemoteValue, team: RemoteValue, models: [RemoteValue], running: Bool) {
        isTeam = team["enabled"].flag
        if isTeam {
            let active = Set((team["activeMemberIDs"].rows.map(\.text) + [team["activeMemberID"].text]).filter { !$0.isEmpty })
            seats = team["members"].rows.map { member in
                let route = member["route"].text
                return Seat(id: member["id"].text, name: member["name"].text, model: member["label"].text,
                            route: route.isEmpty ? String(member["choice"].text.prefix { $0 != "|" }) : route,
                            status: ChatRosterMark(status: member["status"].text, active: active.contains(member["id"].text)),
                            usage: Usage(used: member["usage"].optionalInt, limit: member["context"].optionalInt))
            }
        } else {
            let choice = configuration["choice"].text
            let route = choice.isEmpty ? chat.route ?? "" : String(choice.prefix { $0 != "|" })
            let row = models.first { $0["id"].text == choice }
            let name = row?["label"].text ?? chat.modelLabel ?? route
            seats = [Seat(id: chat.id, name: name.isEmpty ? "Model" : name, model: "", route: route,
                          status: ChatRosterMark(status: configuration["status"].text, active: running),
                          usage: Usage(used: configuration["usage"].optionalInt, limit: row?["context"].optionalInt))]
        }
    }

    public var total: Usage {
        // A Team may have members who haven't started. Sum reported counts,
        // but only present a capacity when every seat has a known window.
        func sum(_ values: [Int]) -> Int? {
            guard !values.isEmpty else { return nil }
            var total = 0
            for value in values {
                let (next, overflow) = total.addingReportingOverflow(value)
                guard !overflow, value >= 0 else { return nil }
                total = next
            }
            return total
        }
        let limits = seats.compactMap(\.usage.limit)
        return Usage(used: sum(seats.compactMap(\.usage.used)), limit: limits.count == seats.count ? sum(limits) : nil)
    }
}

public extension RemoteValue {
    /// Only the composer's mark changes tint. The picker catalogue and transcript keep their normal artwork.
    func composerLogo(route: String) -> Self {
        guard ChatRosterMark.accentSilhouette(String(route.prefix { $0 != "/" })) else { return self }
        return .object(object.merging(["template": .bool(true), "tint": .string("accent")]) { _, new in new })
    }
}

/// A read-only view of the selected workspace on the host.
public struct CompanionGitSummary: Equatable {
    public let branch: String
    public let files, added, deleted, ahead: Int
    public let behind: Int?
    public let upstream: String?

    public init?(_ value: RemoteValue) {
        guard case .object = value, !value["branch"].text.isEmpty else { return nil }
        branch = value["branch"].text
        files = value["files"].int
        added = value["added"].int
        deleted = value["deleted"].int
        ahead = value["ahead"].int
        behind = value["behind"].optionalInt
        upstream = value["upstream"].text.isEmpty ? nil : value["upstream"].text
    }

    public var explanation: String {
        branch + " · " + (upstream.map { "Ahead/behind cached " + $0 + "; tracked diff totals" }
                          ?? "↑ counts local commits; no upstream; tracked diff totals")
    }
}

public extension RemoteChat {
    /// The time a list shows for the chat and sorts it by: the user's last
    /// message, else `updated` from a Host before the field. A row's age
    /// uses it too, so the ages read in the list's order.
    var listTime: Double? { lastUserMessage ?? updated }

    /// The chat's place in lists (`listTime`; no time sorts last).
    var listOrder: Double { listTime ?? 0 }

    /// Newest message first, as the Mac lists them. Ties keep the Host's
    /// order, which it breaks finer than whole seconds, so rows never swap
    /// while only replies, helpers and Team members are working.
    static func newestFirst(_ chats: [Self]) -> [Self] {
        chats.enumerated().sorted { a, b in
            a.element.listOrder == b.element.listOrder ? a.offset < b.offset : a.element.listOrder > b.element.listOrder
        }.map(\.element)
    }

    /// Chats holding banked messages, as the Mac's rail ranks them: timed
    /// messages by their next time, then chats whose messages wait on work
    /// (a turn, a member or a task), then those that only failed.
    static func scheduled(in chats: [Self]) -> [Self] {
        func rank(_ chat: Self) -> (Int, Double) {
            if let next = chat.scheduledNext { return (0, next) }
            return ((chat.scheduledAfter ?? 0) > 0 ? 1 : 2, 0)
        }
        return chats.filter { ($0.scheduledCount ?? 0) > 0 }.sorted {
            let a = rank($0), b = rank($1)
            return (a.0, a.1, -$0.listOrder, $0.id) < (b.0, b.1, -$1.listOrder, $1.id)
        }
    }

    /// The New Thread greeting ahead of the folder's name, as the Mac writes it.
    static func newThreadGreeting(at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> String {
        switch calendar.component(.hour, from: date) {
        case 5..<12: "Good morning. Let’s work in "
        case 12..<17: "Good afternoon. Let’s work in "
        case 17..<22: "Good evening. Let’s work in "
        default: "Working late? Let’s work in "
        }
    }

    func invitation(workspace: String, team: Bool, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> String {
        let folder = workspace == RemoteWorkspaceChoice.noFolder ? "" : (workspace as NSString).lastPathComponent
        guard !folder.isEmpty else { return "Message " + (team ? "the Team" : modelLabel ?? "your model") + "." }
        return RemoteChat.newThreadGreeting(at: date, calendar: calendar) + folder + "."
    }
}
