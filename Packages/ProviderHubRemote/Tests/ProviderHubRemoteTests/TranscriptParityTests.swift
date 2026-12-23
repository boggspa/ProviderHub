import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

final class TranscriptParityTests: XCTestCase {
    private typealias Segment = ChatTranscriptSegment<RemoteTranscriptItem>

    private func entry(_ id: String, _ role: String = "tool", member: String = "sol", text: String = "",
                       tool: String = "run_shell", live: Bool = false, detail: String = "Done") -> RemoteEntry {
        RemoteEntry.decode(["id": id, "role": role, "text": text, "tool": role == "tool" ? tool : "",
            "detail": role == "tool" ? detail : "", "route": "codex/" + member,
            "memberID": member, "memberName": member, "contributionID": "current", "isLive": live], fallback: id)
    }

    private func activity(_ entry: RemoteEntry) -> CompanionActivity {
        CompanionActivity(id: entry.memberID, name: entry.memberName, route: entry.route, entryID: entry.id,
            description: .describe(status: "working", kind: entry.role, tool: entry.tool,
                summary: entry.summary, runningTool: entry.detail == "Running…", streaming: entry.isLive))
    }

    private func outline(_ entries: [RemoteEntry], open: Bool = true, activities: [CompanionActivity] = []) -> [Segment] {
        let ids = CompanionTranscriptState.liveEntryIDs(entries: entries, runIsOpen: open, activities: activities)
        return Segment.outline(entries.map(RemoteTranscriptItem.init), open: open, isLive: { ids.contains($0.id) })
    }

    private func folds(_ segments: [Segment]) -> [[String]] {
        segments.compactMap { if case .fold(let items) = $0.content { return items.map(\.id) }; return nil }
    }

    func testPreviewDownloadRequiresContiguousChunksOfOneOriginal() throws {
        var download = RemoteFileDownload(id: "snapshot")
        let start: [String: RemoteValue] = ["id": .string("snapshot"), "revision": .string("a"), "offset": .number(0),
            "nextOffset": .number(2), "size": .number(3), "data": .string("AQI="), "done": .bool(false)]
        XCTAssertFalse(try download.append(.object(start)))
        XCTAssertEqual(download.arguments["offset"], .number(2))
        XCTAssertEqual(download.arguments["revision"], .string("a"))
        var end = start
        end["offset"] = .number(2); end["nextOffset"] = .number(3)
        end["data"] = .string("Aw=="); end["done"] = .bool(true)
        XCTAssertThrowsError(try download.append(.object(start)))
        XCTAssertThrowsError(try download.append(.object(end.merging(["revision": .string("b")]) { _, new in new })))
        XCTAssertTrue(try download.append(.object(end)))
        XCTAssertEqual(download.bytes, Data([1, 2, 3]))
    }

    private func message(_ id: String, _ text: String, _ role: String, member: String = "") -> RemoteEntry {
        RemoteEntry.decode(["id": id, "role": "assistant", "text": text, "presentationRole": role,
            "memberID": member, "memberName": member, "route": "codex/" + member, "contributionID": "current"], fallback: id)
    }

    func testFinishedWorkKeepsOriginalSequenceBehindOneDisclosure() {
        let start = message("start", "Checking the importer.", "progress")
        let verify = message("verify", "Running the tests.", "progress")
        let answer = message("answer", "Fixed the importer.", "answer")
        let read = entry("read", member: "", tool: "read_file")
        let run = entry("run", member: "")
        let records = [start, read, verify, run, answer]
        let active = outline(records)
        XCTAssertTrue(active.contains { $0.id == "verify" })
        XCTAssertEqual(folds(active), [["read"], ["run"]])
        let finished = outline(records, open: false)
        XCTAssertEqual(finished.map(\.id), ["speaker-start", "fold-start", "answer"])
        XCTAssertEqual(folds(finished), [["start", "read", "verify", "run"]])
        guard case .fold(let items) = finished[1].content else { return XCTFail("Missing work") }
        XCTAssertEqual(items.map(\.entry), Array(records.dropLast()))
        XCTAssertEqual(ChatToolFoldSummary.collect(items).activity, "2 updates, 1 read, 1 command")
        XCTAssertEqual(folds(outline([read, answer], open: false)), [["read"]])
        XCTAssertEqual(folds(outline(records + [entry("next", "user", member: "")])), folds(finished))
        var held = ChatTranscriptWindow()
        held.start = .segment("verify")
        XCTAssertEqual(held.range(in: finished).lowerBound, 1)
    }

    func testUnresolvedUpdatesAndAttentionStayVisible() {
        let progress = message("p", "Checking.", "progress")
        let answer = message("a", "Done.", "answer")
        var image = progress
        image.attachments = [.init(id: "image", name: "Result", kind: "image", size: 12)]
        var failure = entry("failed", member: "")
        failure.isError = true
        for history in [[progress], [progress, entry("old", "assistant", member: "", text: "Legacy reply")],
                        [progress, entry("steer", "user", member: ""), answer], [image, answer],
                        [progress, entry("question", "question", member: ""), answer], [progress, failure, answer],
                        [message("p", "Continue?", "progress"), answer], [message("p", "Warning! Files changed.", "progress"), answer],
                        [message("p", "An older answer", "unknown"), answer]] {
            XCTAssertTrue(outline(history, open: false).contains { $0.id == "p" }, "Lost update in \(history)")
        }
        let failed = outline([entry("before", member: ""), failure, entry("after", member: ""), answer], open: false)
        XCTAssertTrue(failed.contains { $0.id == "failed" })
    }

    func testEachTeamContributionRequiresItsOwnAnswer() {
        let update = message("p", "Inspecting.", "progress", member: "sol")
        let peer = message("peer", "Independent review.", "answer", member: "luna")
        var answer = message("a", "Done.", "answer", member: "sol")
        let records = [update, entry("read"), peer, answer]
        let done = outline(records, open: false)
        XCTAssertEqual(folds(done), [["p", "read"]])
        XCTAssertEqual(done.compactMap { if case .entry(let row) = $0.content { return row.id }; return nil }, ["peer", "a"])
        answer.contributionID = "other"
        XCTAssertTrue(outline([update, peer, answer], open: false).contains { $0.id == "p" })
    }

    func testRepeatedModelLabelsResetAtPageAndRouteChanges() {
        let first = entry("first", "assistant", text: "One")
        let peer = entry("peer", "assistant", member: "luna", text: "Two")
        let repeated = entry("repeat", "assistant", text: "Three")
        var switched = entry("switch", "assistant", text: "Four")
        switched.route = "claude/other"
        let rows = outline([first, peer, repeated, switched], open: false)
        XCTAssertEqual(Segment.repeatedModels(in: rows), ["speaker-repeat"])
        XCTAssertTrue(Segment.repeatedModels(in: Array(rows.suffix(4))).isEmpty)
    }

    func testCompletedImageOnlyReplyKeepsItsMemberSection() {
        let image = RemoteEntry.decode(["id": "photo", "role": "assistant", "text": "",
            "memberID": "sol", "memberName": "Sol", "route": "codex/sol",
            "attachments": [["id": "image-id", "name": "Mockup.png", "kind": "image", "size": 321]]], fallback: "missing")
        let rows = outline([entry("first", "assistant", text: "One moment"), entry("work"), image], open: false)
        XCTAssertEqual(rows.filter(\.isSpeaker).map(\.id), ["speaker-first", "speaker-photo"])
        XCTAssertTrue(rows.contains { $0.id == "photo" })
    }

    func testOldStreamingPlaceholdersDoNotSplitAnActiveMembersToolRun() {
        let reply = entry("reply", "assistant", text: "Restoring the existing controls.")
        let tools = [entry("edit", tool: "apply_patch"), entry("run1"), entry("run2", detail: "Running…")]
        let entries = [reply, tools[0], entry("gap1", "assistant", live: true), tools[1],
            entry("gap2", "assistant", live: true), tools[2]]
        let rows = outline(entries, activities: [activity(tools[2])])
        XCTAssertEqual(folds(rows), [["edit", "run1", "run2"]])
        XCTAssertEqual(rows.filter(\.isSpeaker).map(\.id), ["speaker-reply"])
        XCTAssertFalse(rows.contains { $0.id == "gap1" || $0.id == "gap2" })
        let live = CompanionTranscriptState.liveEntryIDs(entries: entries, runIsOpen: true, activities: [activity(tools[2])])
        XCTAssertEqual(live, ["run2"])
    }

    func testOnlyCurrentThinkingPlaceholderRemainsAndCompletedRunHasNone() {
        let entries = [entry("t1"), entry("old", "assistant", live: true), entry("t2"), entry("t3"),
            entry("current", "assistant", live: true)]
        let active = outline(entries, activities: [activity(entries.last!)])
        XCTAssertEqual(folds(active), [["t1", "t2", "t3"]])
        XCTAssertEqual(active.compactMap { row -> String? in
            guard case .entry(let item) = row.content, item.kind == "assistant" else { return nil }
            return item.id
        }, ["current"])
        XCTAssertEqual(folds(outline(entries, open: false)), [["t1", "t2", "t3"]])
        XCTAssertFalse(outline(entries, open: false).contains { $0.id == "old" || $0.id == "current" })
    }

    func testInterleavedMembersKeepDesktopSectionOrderAndSeparateFolds() {
        let sol = entry("sol-reply", "assistant", text: "Working on controls")
        let luna = entry("luna-reply", "assistant", member: "luna", text: "Checking the UI")
        let entries = [sol, entry("s1"), luna, entry("l1", member: "luna"),
            entry("gap-s", "assistant", live: true), entry("s2"), entry("l2", member: "luna"),
            entry("gap-l", "assistant", member: "luna", live: true), entry("s3"), entry("l3", member: "luna")]
        let activities = [activity(entries[8]), activity(entries[9])]
        let rows = outline(entries, activities: activities)
        XCTAssertEqual(folds(rows), [["s1", "s2", "s3"], ["l1", "l2", "l3"]])
        XCTAssertEqual(rows.filter(\.isSpeaker).map(\.id), ["speaker-sol-reply", "speaker-luna-reply"])
    }

    func testSteeringAndVisibleRepliesKeepDistinctFoldsWithStableIDsAsTheyGrow() {
        var entries = [entry("t1"), entry("gap", "assistant", live: true), entry("t2"), entry("t3")]
        let initial = outline(entries, activities: [activity(entries.last!)])
        let initialID = initial.first { if case .fold = $0.content { return true }; return false }?.id
        entries.append(entry("t4"))
        XCTAssertEqual(outline(entries, activities: [activity(entries.last!)]).first {
            if case .fold = $0.content { return true }; return false
        }?.id, initialID, "New events must update the existing disclosure, preserving user expansion")
        entries += [entry("steer", "user", member: "", text: "Also check the HUD"), entry("t5"), entry("t6"), entry("t7"),
            entry("reply", "assistant", text: "The checks passed"), entry("t8"), entry("t9"), entry("t10")]
        XCTAssertEqual(folds(outline(entries, activities: [activity(entries.last!)])),
            [["t1", "t2", "t3", "t4"], ["t5", "t6", "t7"], ["t8", "t9", "t10"]])
    }

    func testSoloOlderHostUsesOnlyItsNewestRowAndOutsideTailActivityDoesNotReviveHistory() {
        let solo = [entry("old", "assistant", member: "", live: true), entry("t1", member: ""),
            entry("t2", member: ""), entry("t3", member: "")]
        XCTAssertEqual(CompanionTranscriptState.liveEntryIDs(entries: solo, runIsOpen: true, activities: []), ["t3"])
        XCTAssertEqual(folds(outline(solo)), [["t1", "t2", "t3"]])
        let outside = activity(entry("outside-tail"))
        XCTAssertEqual(CompanionTranscriptState.liveEntryIDs(entries: solo, runIsOpen: true, activities: [outside]), ["outside-tail"])
        XCTAssertFalse(outline(solo, activities: [outside]).contains { $0.id == "old" })
        XCTAssertTrue(CompanionTranscriptState.liveEntryIDs(entries: solo, runIsOpen: false, activities: [outside]).isEmpty)
    }

    func testJumpFarBackShowsABoundedWindowNotTheWholeTail() {
        let entries = (0..<2400).map { entry("r\($0)", "assistant", member: $0 % 2 == 0 ? "sol" : "luna", text: "Reply \($0)") }
        let rows = outline(entries, open: false)
        let target = rows.firstIndex { $0.id == "r3" }!
        let window = ChatTranscriptWindow().around(target, in: rows).visible(rows)
        XCTAssertLessThanOrEqual(window.segments.count, ChatTranscriptWindow.page + 2)
        XCTAssertTrue(window.segments.contains { $0.id == "r3" })
        XCTAssertTrue(window.hasLater)
        XCTAssertEqual(window.hasEarlier, target > ChatTranscriptWindow.page / 2)
        XCTAssertEqual(Set(window.segments.map(\.id)).count, window.segments.count)
        // Near the bottom, the window is the paged tail it would grow into.
        let near = rows.count - 10
        let bottom = ChatTranscriptWindow().around(near, in: rows).visible(rows)
        XCTAssertFalse(bottom.hasLater)
        XCTAssertEqual(bottom.segments.map(\.id), Segment.visibleTail(rows, limit: ChatTranscriptWindow.page).map(\.id))
        XCTAssertTrue(ChatTranscriptWindow().around(0, in: [Segment]()).visible([Segment]()).segments.isEmpty)
    }

    func testWindowStartingInsideASectionKeepsItsAuthorHeader() throws {
        let entries = [entry("reply", "assistant", text: "Working on it.")] + (0..<30).map { entry("t\($0)", tool: "apply_patch") }
            + (0..<30).map { entry("later\($0)", "assistant", member: "luna", text: "Later \($0)") }
        let rows = outline(entries, open: false)
        let target = try XCTUnwrap(rows.indices.first { index in
            guard index > 0, !rows[index - 1].isSpeaker, rows[index].previousSpeaker != nil else { return false }
            if case .fold = rows[index].content { return true }
            return false
        })
        var held = ChatTranscriptWindow()
        held.start = .segment(rows[target].id)
        let window = held.visible(rows)
        let speaker = try XCTUnwrap(rows[target].previousSpeaker)
        XCTAssertEqual(window.segments.first?.id, "speaker-" + speaker.id)
        XCTAssertEqual(window.segments.dropFirst().first?.id, rows[target].id)
        // Drawn above where it belongs, so it never holds the reader.
        XCTAssertEqual(window.borrowed, ["speaker-" + speaker.id])
    }

    func testSharedFoldSummaryIncludesOrderedGlyphsFileCountsPatchTotalsAndFailures() {
        let patch = "--- a/Controls.swift\n+++ b/Controls.swift\n@@ -1 +1,2 @@\n-old\n+new\n+extra"
        var edit = entry("edit", tool: "apply_patch", detail: patch)
        edit.changedFiles = ["Controls.swift"]
        var second = entry("edit2", tool: "apply_patch", detail: patch)
        second.changedFiles = ["Controls.swift", "HUD.swift"]
        var failed = entry("shell", detail: "Running…")
        failed.summary = "Run in /workspace:\nswift test"
        failed.isError = true
        let rows = [edit, second, entry("read", tool: "read_file"), entry("search", tool: "web_search"), failed]
        let summary = ChatToolFoldSummary.collect(rows.map(RemoteTranscriptItem.init))
        XCTAssertEqual(summary.steps, rows.count, "A narrow header counts the same records it expands")
        XCTAssertEqual(summary.glyphs, ["apply_patch", "read_file", "web_search"].map { ChatToolDisplay.glyph($0) })
        XCTAssertEqual(summary.files, 2)
        XCTAssertEqual(summary.stats, ChatPatchStats(added: 4, removed: 2))
        XCTAssertTrue(summary.failed)
        XCTAssertTrue(summary.activity.contains("2 edits"))
        XCTAssertTrue(summary.latest.contains("Running"))
        XCTAssertTrue(summary.latest.contains("swift test"))
        let shellDiff = ChatToolFoldSummary.collect([RemoteTranscriptItem(entry: entry("shell-diff", detail: patch))])
        XCTAssertNil(shellDiff.stats, "Shell output resembling a diff is not a recorded patch")
    }

    /// A working member's panel changes with every step; who they are does not.
    func testRowsAreDrawnAgainForANewMemberAndNotForANewStatus() throws {
        let chat = try RemoteChat.list(json: [["id": "a", "title": "A", "status": "working", "busy": true, "pendingApproval": false]])[0]
        func member(_ status: String, route: String = "claude/claude-opus-5") -> RemoteValue {
            .object(["id": .string("m"), "name": .string("Sol"), "status": .string(status), "route": .string(route), "label": .string("Opus")])
        }
        var entry = RemoteEntry.decode(["id": "r", "role": "assistant", "text": "Hi", "memberID": "m", "memberName": "Sol"], fallback: "r")
        let cast = CompanionCast()
        let first = cast.follow([member("working")], chat: chat, fallbackRoute: "", models: [])
        let brand = cast.presentation(of: RemoteTranscriptItem(entry: entry))
        XCTAssertEqual(brand.label, "Opus")
        XCTAssertEqual(cast.follow([member("idle")], chat: chat, fallbackRoute: "", models: []), first)
        XCTAssertNotEqual(cast.follow([member("idle", route: "codex/gpt-6")], chat: chat, fallbackRoute: "", models: []), first)
        XCTAssertNotEqual(cast.presentation(of: RemoteTranscriptItem(entry: entry)), brand)
        // A row that names its own route keeps it whoever the member is now.
        entry.route = "claude/claude-opus-5"
        XCTAssertEqual(cast.presentation(of: RemoteTranscriptItem(entry: entry)).provider, brand.provider)
    }
}
