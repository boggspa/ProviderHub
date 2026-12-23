import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// The quicker ways from a message to what the transcript draws give what the
/// slower ones gave.
final class MessageReadingTests: XCTestCase {
    private static let chat: [String: Any] = ["id": "a", "title": "A", "status": "working", "busy": true, "pendingApproval": false]

    /// A message is parsed once and its parts taken as they are; the answer
    /// is what writing it out and decoding it again gave.
    func testPartsOfAMessageReadAsTheDecoderReadsThem() throws {
        let source = Data(#"""
        {"text": "Grüße 👩‍👩‍👧 \u0000\n", "empty": "", "one": 1, "zero": 0, "half": 0.5, "big": 9007199254740993, "less": -3e-7,
         "yes": true, "no": false, "nothing": null, "rows": [1, "1", true, null, [], {}, {"deep": [{"deeper": false}]}], "": "no name"}
        """#.utf8)
        let parsed = try JSONSerialization.jsonObject(with: source)
        let value = RemoteValue(json: parsed)
        XCTAssertEqual(value, try JSONDecoder().decode(RemoteValue.self, from: source))
        XCTAssertEqual(value["one"], .number(1)); XCTAssertEqual(value["yes"], .bool(true)); XCTAssertEqual(value["nothing"], .null)
        XCTAssertEqual(RemoteValue(json: "text"), .string("text")); XCTAssertEqual(RemoteValue(json: NSNull()), .null)
    }

    func testTheListOfChatsReadsAsTheDecoderReadsIt() throws {
        let full: [String: Any] = ["id": "b", "title": "Grüße", "status": "ready", "busy": false, "pendingApproval": true, "modelLabel": "Opus", "providerLabel": "Claude",
            "accent": "#AA5500", "approvalMode": "yolo", "route": "claude/x", "workspace": "/tmp", "active": true, "updated": 12.5, "lastUserMessage": 11,
            "scheduledCount": 2, "scheduledAfter": 1, "scheduledNext": 99.25, "unknown": ["ignored"]]
        let rows = [Self.chat, full]
        let data = try JSONSerialization.data(withJSONObject: rows)
        let parsed = try JSONSerialization.jsonObject(with: data)
        XCTAssertEqual(try RemoteChat.list(json: parsed), try JSONDecoder().decode([RemoteChat].self, from: data))
        XCTAssertEqual(try RemoteChat.list(json: nil), [])
        for key in ["id", "title", "status", "busy", "pendingApproval"] {
            var row = full; row[key] = nil
            XCTAssertThrowsError(try RemoteChat.list(json: [row]), key)
        }
        XCTAssertThrowsError(try RemoteChat.list(json: ["not a list"]))
        XCTAssertThrowsError(try RemoteChat.list(json: ["chats": 1] as [String: Any]))
    }

    /// The companion's outline is the shared one, built in one go.
    func testTheOutlineIsTheSharedOne() throws {
        typealias Segment = ChatTranscriptSegment<RemoteTranscriptItem>
        var entries: [RemoteEntry] = []
        for turn in 0..<30 {
            entries.append(.decode(["id": "u\(turn)", "role": "user", "text": "Question \(turn)"], fallback: ""))
            for member in ["one", "two"] {
                for tool in 0..<3 {
                    entries.append(.decode(["id": "t\(turn)-\(member)-\(tool)", "role": "tool", "tool": "read_file", "memberID": member, "memberName": member,
                                            "contributionID": "c\(turn)", "changedFiles": tool == 0 ? ["a.swift"] : []], fallback: ""))
                }
                entries.append(.decode(["id": "a\(turn)-\(member)", "role": "assistant", "text": "Answer", "memberID": member, "memberName": member,
                                        "contributionID": "c\(turn)"], fallback: ""))
            }
        }
        let items = entries.map(RemoteTranscriptItem.init), live: Set = ["a29-two"], window = ChatTranscriptWindow()
        let whole = Segment.outline(items, open: true) { live.contains($0.id) }
        let visible = window.visible(whole, liveEntryIDs: live)
        let outline = CompanionOutline(entries, open: true, live: live, leads: [:], window: window)
        XCTAssertEqual(outline.segments.map(\.id), whole.map(\.id))
        XCTAssertEqual(outline.segments.map(\.spacing), whole.map(\.spacing))
        XCTAssertEqual(outline.shown.map(\.id), visible.segments.map(\.id))
        XCTAssertEqual(outline.hasEarlier, visible.hasEarlier); XCTAssertEqual(outline.hasLater, visible.hasLater)
        XCTAssertEqual(outline.borrowed, visible.borrowed)
        XCTAssertEqual(outline.repeatedModels, Segment.repeatedModels(in: visible.segments))
        let written = try XCTUnwrap(whole.firstIndex { if case .entry(let item) = $0.content { return live.contains(item.id) }; return false })
        XCTAssertEqual(outline.liveSpeakers, [try XCTUnwrap(whole[..<written].last(where: \.isSpeaker)).id], "The header over the row being written")
    }
}
