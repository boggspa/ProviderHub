import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// Scheduled messages: how a time reads on both shells, and the companion's
/// half of the wire (extension 6): the panel, banking a draft, a refusal that
/// keeps it, and Edit.
final class ScheduleTests: XCTestCase {
    private let london: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        calendar.locale = Locale(identifier: "en_GB")
        return calendar
    }()
    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    func testTimesReadShortInTheUsersLocaleAndZone() {
        let now = date("2026-12-01T17:22:30Z")
        func label(_ text: String) -> String { ChatScheduleTime.label(date(text), now: now, calendar: london) }
        XCTAssertEqual(label("2026-12-01T18:00:00Z"), "18:00")
        XCTAssertEqual(label("2026-12-02T09:00:00Z"), "Tomorrow 09:00")
        XCTAssertEqual(label("2026-11-30T09:00:00Z"), "Yesterday 09:00")
        XCTAssertEqual(label("2026-12-08T09:00:00Z"), "Tue 8 Dec 09:00")
        XCTAssertEqual(label("2027-07-06T09:00:00Z"), "Tue, 6 Jul 2027 10:00", "the year once it is half a year off, in summer time")
        var us = london; us.locale = Locale(identifier: "en_US")
        // Newer ICU puts a narrow no-break space before PM.
        XCTAssertEqual(ChatScheduleTime.label(date("2026-12-01T18:00:00Z"), now: now, calendar: us).replacingOccurrences(of: "\u{202F}", with: " "),
                       "6:00 PM", "the user's own clock")
    }

    func testQuickChoicesShowWhatTheyGive() {
        let late = ChatScheduleTime.choices(now: date("2026-12-01T17:22:30Z"), calendar: london)
        XCTAssertEqual(late.map(\.title), ["In 30 minutes", "In 1 hour", "Tomorrow morning"], "this evening is under an hour off")
        XCTAssertEqual(late.map(\.date), [date("2026-12-01T17:52:00Z"), date("2026-12-01T18:22:00Z"), date("2026-12-02T09:00:00Z")])
        let morning = ChatScheduleTime.choices(now: date("2026-12-01T09:10:00Z"), calendar: london)
        XCTAssertEqual(morning.map(\.title), ["In 30 minutes", "In 1 hour", "This evening", "Tomorrow morning"])
        XCTAssertEqual(morning[2].date, date("2026-12-01T18:00:00Z"))
    }

    func testDeliveredMetaSaysWhenItWentOnlyWhenLate() {
        let due = Date().timeIntervalSince1970
        let on = "Scheduled " + ChatScheduleTime.label(Date(timeIntervalSince1970: due))
        XCTAssertEqual(ChatScheduleTime.delivered(due, sent: due + 30), on)
        XCTAssertEqual(ChatScheduleTime.delivered(due, sent: nil), on)
        XCTAssertEqual(ChatScheduleTime.delivered(due - 7200, sent: due),
                       "Scheduled " + ChatScheduleTime.label(Date(timeIntervalSince1970: due - 7200)) + " · sent " + ChatScheduleTime.label(Date(timeIntervalSince1970: due)))
    }

    @MainActor
    func testCompanionBanksTheDraftAndKeepsItOnRefusal() async throws {
        final class Transport: CompanionTransport {
            var sent: [RemoteCommand] = []
            func connect(text: String) {}
            func disconnect() {}
            func snapshot() {}
            func send(_ command: RemoteCommand) { sent.append(command) }
        }
        let suite = "companion-schedule-test-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = Transport()
        let model = CompanionModel(preferences: preferences, transport: transport)
        model.status = "Connected"
        func snapshot(extension version: Int) {
            model.receiveRemote(["method": "session.snapshot", "params": ["cursor": 1,
                "chats": [["id": "a", "title": "Notes", "status": "Ready", "busy": false, "pendingApproval": false,
                           "updated": 1_796_139_480, "lastUserMessage": 1_796_139_400, "scheduledCount": 2, "scheduledNext": 1_796_150_000]],
                "selected": ["id": "a", "entries": [["id": "e1", "role": "user", "text": "Morning check", "time": 1_796_139_481.5, "scheduledFor": 1_796_139_480.0]]],
                "controls": ["version": 1, "extensionVersion": version]]])
        }
        /// The next control the model sends, answered as the Mac would.
        func answer(_ action: String, after sent: Int, ok: Bool = true, result: [String: Any] = [:], error: String? = nil) async throws -> RemoteCommand {
            for _ in 0..<50 where transport.sent.count == sent { await Task.yield() }
            let command = try XCTUnwrap(transport.sent.last)
            XCTAssertEqual(command.action, action)
            var params: [String: Any] = ["requestId": command.requestId, "ok": ok, "result": result]
            if let error { params["error"] = error }
            model.receiveRemote(["method": "session.ack", "params": params])
            return command
        }

        snapshot(extension: 5)
        XCTAssertFalse(model.scheduleAvailable, "hosts before extension 6 have no scheduler")
        snapshot(extension: 6)
        XCTAssertTrue(model.scheduleAvailable)
        let chat = try XCTUnwrap(model.store.chats.first)
        XCTAssertEqual(chat.updated, 1_796_139_480, "the companion's updated is a number")
        XCTAssertEqual(chat.lastUserMessage, 1_796_139_400, "the list's order key is a number too")
        XCTAssertEqual(chat.listOrder, 1_796_139_400)
        XCTAssertEqual(chat.listTime, 1_796_139_400, "the row's age counts from the last message, not `updated`")
        XCTAssertEqual(chat.scheduledCount, 2)
        XCTAssertEqual(model.store.visibleEntries.first?.scheduledFor, 1_796_139_480)

        model.receiveRemote(["method": "session.delta", "params": ["cursor": 2, "event": ["event": "control", "chat": "a", "panel": "scheduled", "value": [
            ["id": String(repeating: "a", count: 32), "text": "Run the capture", "attachments": [], "mentions": [], "due": 1_796_150_000,
             "created": 1_796_139_000, "state": "scheduled", "reason": "", "truncated": false],
            ["id": String(repeating: "b", count: 32), "text": "Post it", "attachments": [["id": "f", "name": "notes.md", "kind": "file", "size": 3]],
             "mentions": [], "due": 1_796_160_000, "created": 1_796_139_000, "state": "failed", "reason": "The model left the catalogue.", "truncated": false]]]]])
        XCTAssertEqual(model.scheduled.map { $0["text"].text }, ["Run the capture", "Post it"])

        let due = Date().addingTimeInterval(3600)
        model.draft = "Check the overnight capture"
        var sent = transport.sent.count
        let banked = Task { await model.scheduleDraft(at: due) }
        let schedule = try await answer("remote_schedule", after: sent, result: ["scheduled": String(repeating: "c", count: 32)])
        XCTAssertEqual(schedule.arguments?["text"], .string("Check the overnight capture"))
        XCTAssertEqual(schedule.arguments?["due"], .number(due.timeIntervalSince1970))
        XCTAssertNil(schedule.arguments?["uploads"], "no files, no upload handles")
        let refusal = await banked.value
        XCTAssertNil(refusal)
        XCTAssertEqual(model.draft, "", "a banked draft leaves the composer, as a send does")

        model.draft = "Too late"
        sent = transport.sent.count
        let refused = Task { await model.scheduleDraft(at: due) }
        _ = try await answer("remote_schedule", after: sent, ok: false, error: "Choose a time in the future, at most 366 days ahead.")
        let reason = await refused.value
        XCTAssertEqual(reason, "Choose a time in the future, at most 366 days ahead.")
        XCTAssertEqual(model.draft, "Too late", "a refusal keeps the draft")

        XCTAssertFalse(model.editable(model.scheduled[0]), "Edit needs an empty composer")
        model.draft = ""
        XCTAssertTrue(model.editable(model.scheduled[0]))
        XCTAssertFalse(model.editable(model.scheduled[1]), "its files stay on the Mac")
        sent = transport.sent.count
        let edited = Task { await model.editScheduled(model.scheduled[0]) }
        let cancel = try await answer("schedule_cancel", after: sent)
        XCTAssertEqual(cancel.arguments?["scheduled"], .string(String(repeating: "a", count: 32)))
        let editRefusal = await edited.value
        XCTAssertNil(editRefusal)
        XCTAssertEqual(model.draft, "Run the capture", "Edit puts it back in the composer")

        model.draft = ""
        sent = transport.sent.count
        let gone = Task { await model.editScheduled(model.scheduled[0]) }
        _ = try await answer("schedule_cancel", after: sent, ok: false, error: "This scheduled message was already sent or cancelled.")
        let goneReason = await gone.value
        XCTAssertEqual(goneReason, "This scheduled message was already sent or cancelled.")
        XCTAssertEqual(model.draft, "", "a message that could not be cancelled is not also left in the composer")
    }
}
