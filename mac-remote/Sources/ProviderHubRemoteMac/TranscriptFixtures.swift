import Foundation
import ProviderHubRemoteCore

extension Fixtures {
    /// Snapshot scenarios for the transcript's rows and its history paging.
    /// Nil for any other name.
    ///
    /// - `rows`: the Mac reference's exchange in a Claude chat: replies under
    ///   one header, a route error with its triangle, a notice between
    ///   hairlines, and a command still running (its verb in the accent and
    ///   a spinner after the speaker's name).
    /// - `rows-team`: the Team chat with a member parked after repeated
    ///   failures (its line closed; TranscriptTests draws it open to the
    ///   attempts), and a checkpoint.
    /// - `history`: a chat far longer than one page, read at its latest rows.
    /// - `history-short`: a chat whose first rows are on screen while the Mac
    ///   has more: the quiet row at the top waits for the page before.
    static func transcriptScenario(_ name: String) -> [[String: Any]]? {
        switch name {
        case "rows":
            let claude = "claude/opus"
            let ask = "Run in \(workspace):\ncd \"/Users/x/Desktop/BF2-Rework\" && find . -type f | sed 's|/[^/]*$||' | sort | uniq -c | sort -rn | head -12"
            let rows: [[String: Any]] = [
                ["role": "user", "text": "hi"],
                ["role": "assistant", "text": "You've hit your weekly limit · resets Dec 5 at 8pm (Europe/London)"],
                ["role": "error", "isError": true,
                 "text": "Claude (Anthropic API) CLI route failed: claude reported success: You've hit your weekly limit · resets Dec 5 at 8pm (Europe/London)"],
                ["role": "notice",
                 "text": "Switched to Claude Opus 5.5. Earlier user messages carried over. Replies and tool results are available in chat history."],
                ["role": "user", "text": "hi"],
                ["role": "assistant", "text": "Hi Chris! I'm in the BF2-Rework workspace. What are you working on today? It could be more Bongo or Coruscant work, the Mandator/Venator interior, the next-package checklist, or something new."],
                ["role": "tool", "tool": "run_shell", "isError": true, "summary": "Run in \(workspace):\nswift test --filter ImporterTests",
                 "detail": "error: no tests found; call 'swift test --list-tests' to list them"],
                ["role": "user", "text": "Are there many files in the repo?"],
                ["role": "assistant", "text": ""],
                ["role": "tool", "tool": "run_shell", "summary": ask, "detail": "Running…"],
            ]
            return [selected(other, busy: true, rows: numberedRows(rows, prefix: "r", route: claude), hasMore: false)]
        case "rows-panel", "rows-fleet":
            let seats = trio + [("Scout", "sol", "Lighting"), ("Lin", "opus", "Tests")]
            let ranks = name == "rows-panel"
                ? ["boss", "member", "member", "captain", "member"]
                : ["boss", "member", "member", "member", "member"]
            var panel = teamPanel(seats, ranks: ranks, execution: ["structure": "panel", "mode": "task"])
            let tasks = ["Check the importer", "Review the notes", "Compare the lighting", "Run the tests"]
            let answers = ["The water plane now uses the level height. I’m checking the rotation next.", "The notes match the updated importer.", "Sun direction matches the reference.", "The importer tests passed."]
            var ledger: [[String: Any]] = []
            var rows: [[String: Any]] = [["role": "user", "text": "Check the importer changes before we ship."],
                                         ["role": "assistant", "memberID": "m1", "memberName": "Sol", "text": "I’ll split the checks across the Panel."]]
            for index in 0..<(name == "rows-panel" ? 2 : 4) {
                let id = "d\(index)", member = "m\(index + 2)"
                // rows-panel keeps lane cards: its two lanes come from two leads,
                // since two lanes from one lead gather into a Fleet. Scout is a
                // Captain and is not assigned to either lane, as Panel leads must be.
                let lead = name == "rows-panel" && index == 1 ? ("m4", seats[3].name) : ("m1", "Sol")
                ledger.append(["id": id, "from": lead.0, "fromName": lead.1, "to": member, "taskTitle": tasks[index], "status": index == 0 ? "working" : "done"])
                rows.append(["role": "assistant", "memberID": member, "memberName": seats[index + 1].name, "text": answers[index], "dispatchID": id, "route": ""])
            }
            panel["dispatches"] = ledger
            return [selected(team, busy: true, rows: numberedRows(rows, prefix: "lane", route: "codex/gpt-6.1-sol"), hasMore: false,
                             extra: ["team": panel, "options": ["version": CompanionRoster.panelVersion]])]
        case "rows-team":
            var rows = entries(team)
            let parked: [String: Any] = ["id": "t-failed", "role": "notice", "route": "mistral/mistral-medium", "memberID": "m3", "memberName": "Medium",
                                         "time": Date().timeIntervalSince1970 - 60,
                                         "text": "Team member stopped after 3 failed requests: Mistral returned HTTP 402.",
                                         "detail": "Attempt 1: HTTP 402 Payment Required\nAttempt 2: HTTP 402 Payment Required\nAttempt 3: HTTP 402 Payment Required"]
            rows.insert(parked, at: max(0, rows.count - 1))
            return [selected(team, busy: true, rows: rows, hasMore: false)]
        case "history":
            var rows: [[String: Any]] = []
            for turn in 1...160 {
                rows.append(["role": "user", "text": "Step \(turn): what changed in the importer?"])
                rows.append(["role": "assistant", "text": "Step \(turn) moved the water plane to the level's height and kept every platform's rotation."])
            }
            return [selected(solo, busy: false, rows: numberedRows(rows, prefix: "s", route: "codex/gpt-6.1-sol"), hasMore: true)]
        case "history-short":
            let rows: [[String: Any]] = [
                ["role": "user", "text": "Where did we leave the sun direction?"],
                ["role": "assistant", "text": "In the sky file. The importer still reads it from there; the level only stores the water height."],
            ]
            return [selected(solo, busy: false, rows: numberedRows(rows, prefix: "q", route: "codex/gpt-6.1-sol"), hasMore: true)]
        default: return nil
        }
    }

    /// The opening snapshot for `chat` with these rows as its latest page.
    private static func selected(_ chat: String, busy: Bool, rows: [[String: Any]], hasMore: Bool, extra: [String: Any] = [:]) -> [String: Any] {
        var message = snapshot(chat, busy: busy, extra: extra)
        var params = message["params"] as? [String: Any] ?? [:]
        var selected = params["selected"] as? [String: Any] ?? [:]
        selected["entries"] = rows
        selected["hasMore"] = hasMore
        params["selected"] = selected
        message["params"] = params
        return message
    }

    /// Ids, a route and a clock for each row, forty seconds apart, ending
    /// a minute ago.
    private static func numberedRows(_ rows: [[String: Any]], prefix: String, route: String) -> [[String: Any]] {
        let start = Date().timeIntervalSince1970 - 60 - Double(rows.count) * 40
        return rows.enumerated().map { index, row in
            var value: [String: Any] = ["id": "\(prefix)\(index + 1)", "route": route, "time": start + Double(index) * 40]
            for (key, item) in row { value[key] = item }
            return value
        }
    }
}
