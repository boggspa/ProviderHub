import Foundation

// The pickers of ChatPickerRules.swift over the companion protocol: the Mac's
// catalogue rows, the roster read from its Team and configuration panels, and
// what a Team commit sends. The iOS companion and Provider Hub Remote both
// read and send these; the Mac app has its own model and does not compile
// this file.

/// A row of the Mac's model catalogue as the companion protocol sends it.
public struct CompanionPickerChoice: ChatPickerRow {
    public let row: RemoteValue
    public init(row: RemoteValue) { self.row = row }
    public var id: String { row["id"].text }
    public var label: String { row["label"].text }
    public var accountLabel: String { row["accountLabel"].text }
    public var context: Int? { row["context"].optionalInt }
    public var efforts: [String] { row["efforts"].rows.map(\.text).filter { !$0.isEmpty } }
    public var connectionID: String {
        let supplied = row["connectionPresentation"]["runtimeProvider"].text
        return supplied.isEmpty ? String(row["route"].text.split(separator: "/").first ?? "") : supplied
    }
    public var connectionLabel: String {
        let supplied = row["connectionPresentation"]["displayProvider"].text
        return supplied.isEmpty ? connectionID.capitalized : supplied
    }
    public var supportsTools: Bool { row["supportsTools"].flag }
    public var speedOptions: [ChatPickerSpeed] {
        row["speeds"].rows.compactMap { item in
            item["id"].text.isEmpty ? nil : ChatPickerSpeed(id: item["id"].text, label: item["label"].text, detail: item["detail"].text)
        }
    }
    public var routeKey: String {
        let route = row["route"].text
        if !route.isEmpty { return route }
        if let bar = id.firstIndex(of: "|"), bar > id.startIndex { return String(id[..<bar]) }
        return id
    }
    public var sourceLabel: String { ChatPickerList.sourceLabel(row["source"].text) }
}

public enum CompanionRoster {
    /// The roster as the picker starts from it, read from the Mac's Team and
    /// configuration panels. A member's pending edit is what the user last
    /// asked for, so a new commit starts from there; a member on its way out
    /// is already gone.
    public static func state(team: RemoteValue, configuration: RemoteValue, models: [RemoteValue], runIsOpen: Bool) -> ChatRosterState {
        let seats = team["members"].rows.filter { !$0["pendingChange"]["remove"].flag }.map { member -> ChatRosterSeat in
            let change = member["pendingChange"]
            func field(_ key: String) -> String { change[key] == .null ? member[key].text : change[key].text }
            let choice = field("choice"), name = field("name")
            return ChatRosterSeat(id: member["id"].text, member: member["id"].text, name: name, choice: choice,
                                  effort: field("effort"), speed: field("speed"), responsibility: field("responsibility"),
                                  defaultName: ChatRoster.isDefault(name, label: models.first { $0["id"].text == choice }?["label"].text ?? member["label"].text))
        }
        let on = team["enabled"].flag && !seats.isEmpty
        let pending = configuration["pendingChange"]
        let hasPending = !pending["choice"].text.isEmpty
        let choice = hasPending ? pending["choice"].text : configuration["choice"].text
        let soloEffort = hasPending ? pending["effort"].text : configuration["effort"].text
        let soloSpeed = hasPending ? pending["speed"].text : configuration["speed"].text
        let soloLabel = models.first { $0["id"].text == choice }?["label"].text ?? (hasPending ? pending["label"].text : "")
        let solo = ChatRosterSeat(name: soloLabel, choice: choice, effort: soloEffort, speed: soloSpeed)
        let execution = team["execution"]
        // A Team saved before run settings existed keeps one contribution each.
        var run = ChatRosterRun(mode: execution["mode"].text.isEmpty ? (team == .null ? "task" : "contribution") : execution["mode"].text,
                                minutes: execution["minutes"].optionalInt.map(String.init) ?? "",
                                tokens: execution["tokens"].optionalInt.map(String.init) ?? "")
        if let context = execution["contextTokens"].optionalInt { run.contextTokens = context }
        if let processes = execution["processes"].optionalInt { run.processes = processes }
        return ChatRosterState(seats: on ? seats : [solo], stored: on ? [] : seats, teamOn: on,
                               working: runIsOpen || (on && team["status"].text == "working"), run: run)
    }

    /// A Team commit's seats as `configure_team` takes them. A seat already
    /// on the Team keeps its member ID.
    public static func members(_ seats: [ChatRosterSeat]) -> [RemoteValue] {
        seats.map { seat in
            var row: [String: RemoteValue] = ["name": .string(seat.name), "choice": .string(seat.choice), "effort": .string(seat.effort),
                                              "speed": .string(seat.speed), "responsibility": .string(seat.responsibility)]
            if let id = seat.member { row["id"] = .string(id) }
            return .object(row)
        }
    }

    /// Run settings as `configure_team` takes them; a blank limit is no limit.
    public static func execution(_ run: ChatRosterRun) -> RemoteValue {
        .object(["mode": .string(run.mode), "contextTokens": .number(Double(run.contextTokens)), "processes": .number(Double(run.processes)),
                 "minutes": run.minuteLimit.map { .number(Double($0)) } ?? .null, "tokens": run.tokenLimit.map { .number(Double($0)) } ?? .null])
    }
}
