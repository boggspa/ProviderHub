import XCTest
@testable import ProviderHubRemoteMac

/// ScheduleTime.swift restates ChatSharedTime.swift's ChatScheduleTime, which
/// lives where this app cannot import it. These tests keep the two the same:
/// a change to either fails here until the other has it too.
final class ScheduleTimeTests: XCTestCase {
    /// The repository, four folders above this file.
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// From the enum's documentation to its closing brace.
    private func block(_ path: String) throws -> String {
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        guard let start = text.range(of: "/// The composer's other picker, Send later"),
              let open = text.range(of: "enum ChatScheduleTime {", range: start.upperBound..<text.endIndex),
              let end = text.range(of: "\n}\n", range: open.upperBound..<text.endIndex) else {
            throw NSError(domain: "ScheduleTimeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "ChatScheduleTime not found in \(path)"])
        }
        return String(text[start.lowerBound..<end.upperBound])
    }

    func testTheMirrorIsTheSharedFilesOwn() throws {
        XCTAssertEqual(try block("mac-remote/Sources/ProviderHubRemoteMac/ScheduleTime.swift"),
                       try block("Packages/ProviderHubRemote/Sources/ProviderHubRemote/ChatSharedTime.swift"),
                       "ScheduleTime.swift must stay ChatSharedTime.swift's ChatScheduleTime, character for character")
    }

    func testTimesReadAsEveryShellWritesThem() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        calendar.locale = Locale(identifier: "en_GB")
        func at(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second))!
        }
        let now = at(1, 14, 5, 30)
        XCTAssertEqual(ChatScheduleTime.label(at(1, 17, 5), now: now, calendar: calendar), "17:05")
        XCTAssertEqual(ChatScheduleTime.label(at(2, 9, 0), now: now, calendar: calendar), "Tomorrow 09:00")
        let choices = ChatScheduleTime.choices(now: now, calendar: calendar)
        XCTAssertEqual(choices.map(\.title), ["In 30 minutes", "In 1 hour", "This evening", "Tomorrow morning"])
        XCTAssertEqual(choices.map(\.date), [at(1, 14, 35), at(1, 15, 5), at(1, 18, 0), at(2, 9, 0)])
        // Within the hour before six, the evening is no longer offered.
        XCTAssertEqual(ChatScheduleTime.choices(now: at(1, 17, 30), calendar: calendar).map(\.title), ["In 30 minutes", "In 1 hour", "Tomorrow morning"])
    }
}
