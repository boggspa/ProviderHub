import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// Scheduled messages from the remote: banking the draft (its files first),
/// the four actions on a banked message, and the times every shell writes.
final class ScheduleTests: RemoteTestCase {
    func testTheClockAndTheListComeFromExtensionSix() {
        let (model, _) = make("sched-three")
        XCTAssertTrue(model.scheduleAvailable)
        XCTAssertEqual(model.scheduled.map { $0["state"].text }, ["scheduled", "waiting", "failed"])
        let (older, _) = make("chat")
        older.receive(["method": "session.delta", "params": ["cursor": older.store.cursor + 1, "event": [
            "event": "control", "chat": Fixtures.solo, "panel": "extensionVersion", "value": 5, "notice": ""]]])
        XCTAssertFalse(older.scheduleAvailable, "a Mac before extension 6 has no bank")
    }

    func testSendLaterBanksTheDraftAndClearsItOnceTheMacHasIt() {
        let (model, transport) = make("sched-one")
        model.setDraft("Ship the capture at six")
        XCTAssertTrue(model.canSend)
        let due = Date().addingTimeInterval(3600)
        var answers: [String?] = []
        model.scheduleDraft(at: due) { answers.append($0) }
        let sent = control(transport, "remote_schedule")
        XCTAssertEqual(sent?.chat, Fixtures.solo)
        XCTAssertEqual(sent?.arguments?["text"], .string("Ship the capture at six"))
        XCTAssertEqual(sent?.arguments?["due"], .number(due.timeIntervalSince1970))
        XCTAssertNil(sent?.arguments?["uploads"])
        XCTAssertNil(sent?.arguments?["mentions"])
        XCTAssertFalse(model.canSend, "Send waits while the draft is on its way to the bank")
        XCTAssertEqual(model.uploadProgress, "Scheduling…")
        ack(model, sent)
        XCTAssertEqual(answers, [nil])
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(model.uploadProgress, "")
    }

    func testARefusedScheduleKeepsTheDraft() {
        let (model, transport) = make("sched-one")
        model.setDraft("Too soon")
        var answers: [String?] = []
        model.scheduleDraft(at: Date().addingTimeInterval(10)) { answers.append($0) }
        ack(model, control(transport, "remote_schedule"), ok: false, error: "Choose a time at least a minute from now.")
        XCTAssertEqual(answers, ["Choose a time at least a minute from now."])
        XCTAssertEqual(model.draft, "Too soon")
        XCTAssertTrue(model.canSend)
    }

    func testTagsGoWithTheBankedMessage() {
        let (model, transport) = make("team")
        model.setDraft("@Opus check the sun")
        model.scheduleDraft(at: Date().addingTimeInterval(600)) { _ in }
        let mentions = control(transport, "remote_schedule")?.arguments?["mentions"]?.rows ?? []
        XCTAssertEqual(mentions.map { $0["id"].text }, ["m2"])
        XCTAssertEqual(mentions.first?["start"], .number(0))
        XCTAssertEqual(mentions.first?["length"], .number(5))
    }

    func testFilesUploadBeforeTheMessageIsBanked() {
        let (model, transport) = make("sched-one")
        model.setDraft("With the capture")
        model.addAttachment(name: "capture.png", data: Data(repeating: 7, count: 20_000))
        let file = model.attachmentDrafts[Fixtures.solo]![0]
        model.scheduleDraft(at: Date().addingTimeInterval(600)) { _ in }
        let begin = control(transport, "remote_upload_begin")
        XCTAssertEqual(begin?.arguments?["upload"], .string(file.id))
        XCTAssertNil(control(transport, "remote_schedule"), "nothing is banked before its files are on the Mac")
        ack(model, begin, result: ["offset": 0])
        XCTAssertTrue(model.uploadProgress.hasPrefix("Uploading capture.png"))
        ack(model, control(transport, "remote_upload_chunk"), result: ["offset": 18 * 1024])
        ack(model, control(transport, "remote_upload_chunk"), result: ["offset": 20_000])
        ack(model, control(transport, "remote_upload_finish"))
        let bank = control(transport, "remote_schedule")
        XCTAssertEqual(bank?.arguments?["uploads"], .array([.string(file.id)]))
        ack(model, bank)
        XCTAssertTrue(model.attachmentDrafts[Fixtures.solo, default: []].isEmpty)
        XCTAssertNil(control(transport, "remote_upload_drop"), "the Mac let the upload go when it banked the copy")
        XCTAssertEqual(model.draft, "")
    }

    func testABankedMessagesActionsNameIt() {
        let (model, transport) = make("sched-three")
        let item = model.scheduled[0]
        let due = Date().addingTimeInterval(7200)
        var answers: [String?] = []
        model.scheduledAction("schedule_edit", item, due: due) { answers.append($0) }
        let edit = control(transport, "schedule_edit")
        XCTAssertEqual(edit?.arguments, ["scheduled": item["id"], "due": .number(due.timeIntervalSince1970)])
        ack(model, edit, ok: false, error: "That message has already been sent.")
        model.scheduledAction("schedule_send", item) { answers.append($0) }
        XCTAssertEqual(control(transport, "schedule_send")?.arguments, ["scheduled": item["id"]])
        ack(model, control(transport, "schedule_send"))
        model.scheduledAction("schedule_cancel", item) { answers.append($0) }
        XCTAssertEqual(control(transport, "schedule_cancel")?.arguments, ["scheduled": item["id"]])
        XCTAssertEqual(answers, ["That message has already been sent.", nil])
    }

    func testEditPutsAWholeMessageBackOnlyIntoAnEmptyComposer() {
        let (model, transport) = make("sched-three")
        let items = model.scheduled
        XCTAssertTrue(model.editable(items[0]))
        XCTAssertFalse(model.editable(items[2]), "its file stays on the Mac")
        var cut = items[0].object
        cut["truncated"] = .bool(true)
        XCTAssertFalse(model.editable(.object(cut)), "the panel cut it short")
        model.editScheduled(items[0]) { _ in }
        XCTAssertEqual(model.draft, items[0]["text"].text)
        let cancel = control(transport, "schedule_cancel")
        XCTAssertEqual(cancel?.arguments?["scheduled"], items[0]["id"])
        XCTAssertFalse(model.editable(items[1]), "the composer holds a draft now")
        ack(model, cancel, ok: false, error: "It was already sent.")
        XCTAssertEqual(model.draft, "", "still banked or already sent: the composer must not hold a second copy")
    }

    func testTheDockedLineAndThePanelShowWhatIsBanked() {
        let (model, transport) = make("sched-three")
        let controller = MainWindowController(model: model, preferences: defaults(), fixed: true)
        defer { controller.window?.close() }
        let panel = controller.schedule.detachedPanel()
        panel.view.layoutSubtreeIfNeeded()
        let labels = views(NSTextField.self, in: panel.view).map(\.stringValue)
        XCTAssertTrue(labels.contains("Scheduled"))
        XCTAssertTrue(labels.contains("Waiting for one of the 16 running chats to finish."))
        XCTAssertFalse(labels.contains("Send later"), "no draft, so only the list")
        // Cancel from the docked line asks the Mac by the message's id.
        let line = views(ScheduledLine.self, in: controller.window!.contentView!).first!
        XCTAssertFalse(line.isHidden)
        line.onCancel?(model.scheduled[0])
        XCTAssertEqual(control(transport, "schedule_cancel")?.arguments, ["scheduled": model.scheduled[0]["id"]])
    }
}
