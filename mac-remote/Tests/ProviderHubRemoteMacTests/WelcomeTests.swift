import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The welcome the centre pane shows, as the Mac's chat window writes it: the
/// New Thread greeting with its folder and roster, the pane with no chat open,
/// and the rule that decides which chat is still waiting for its first prompt.
final class WelcomeTests: RemoteTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func at(hour: Int) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: hour))!
    }

    func testGreetingFollowsTheHourAsTheMacWritesIt() {
        XCTAssertEqual(RemoteChat.newThreadGreeting(at: at(hour: 9), calendar: utc), "Good morning. Let’s work in ")
        XCTAssertEqual(RemoteChat.newThreadGreeting(at: at(hour: 13), calendar: utc), "Good afternoon. Let’s work in ")
        XCTAssertEqual(RemoteChat.newThreadGreeting(at: at(hour: 19), calendar: utc), "Good evening. Let’s work in ")
        XCTAssertEqual(RemoteChat.newThreadGreeting(at: at(hour: 23), calendar: utc), "Working late? Let’s work in ")
        XCTAssertEqual(RemoteChat.newThreadGreeting(at: at(hour: 3), calendar: utc), "Working late? Let’s work in ")
    }

    func testInvitationStillNamesTheFolderThroughTheSharedGreeting() {
        let chat = RemoteChat(id: "chat", title: "Chat", status: "Ready", busy: false, pendingApproval: false)
        XCTAssertEqual(chat.invitation(workspace: "/Users/x/BF2-Rework", team: false, at: at(hour: 9), calendar: utc),
                       "Good morning. Let’s work in BF2-Rework.")
    }

    func testNewThreadNamesTheFolderAndTheModelThatAnswers() {
        var chip = ComposerState.Chip()
        chip.brand = Presentation(.null, fallback: "Sol")
        chip.name = "Sol"
        let state = WelcomeState.newThread(workspace: "/Users/x/BF2-Rework", chip: chip, at: at(hour: 9), calendar: utc)
        XCTAssertEqual(state.kind, .newThread)
        XCTAssertEqual(state.greeting, "Good morning. Let’s work in ")
        XCTAssertEqual(state.folder, "BF2-Rework")
        XCTAssertEqual(state.marks.map(\.label), ["Sol"])
        XCTAssertTrue(state.namesMarks)
    }

    func testNoFolderGreetingDropsTheFolderPhrase() {
        let state = WelcomeState.newThread(workspace: RemoteWorkspaceChoice.noFolder, chip: ComposerState.Chip(),
                                           at: at(hour: 9), calendar: utc)
        XCTAssertEqual(state.greeting, "Good morning. ")
        XCTAssertEqual(state.folder, "Start from scratch")
        XCTAssertTrue(state.marks.isEmpty)
    }

    func testTeamsPastFiveMembersShowMarksWithoutNames() {
        var chip = ComposerState.Chip()
        chip.members = (1...6).map { Presentation(.null, fallback: "Member \($0)") }
        let state = WelcomeState.newThread(workspace: "/Users/x/Repo", chip: chip, at: at(hour: 9), calendar: utc)
        XCTAssertEqual(state.marks.count, 6)
        XCTAssertFalse(state.namesMarks)
    }

    func testRecentChatsAreNewestFirstAndCapped() {
        let chats = (0..<7).map { index -> RemoteChat in
            var chat = RemoteChat(id: "chat-\(index)", title: "Chat \(index)", status: "Ready", busy: false, pendingApproval: false)
            chat.updated = Double(1_000 + index * 10)
            return chat
        }
        let state = WelcomeState.chooseChat(chats: chats, canCreate: true, models: [], now: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(state.kind, .chooseChat)
        XCTAssertEqual(state.title, "Open a chat")
        XCTAssertEqual(state.recents.map(\.id), ["chat-6", "chat-5", "chat-4", "chat-3", "chat-2"])
        XCTAssertTrue(state.canCreate)
    }

    func testAnEmptyRemoteOffersToStartAChat() {
        let state = WelcomeState.chooseChat(chats: [], canCreate: false, models: [])
        XCTAssertEqual(state.kind, .chooseChat)
        XCTAssertEqual(state.title, "Start a chat")
        XCTAssertTrue(state.recents.isEmpty)
        XCTAssertFalse(state.canCreate)
    }

    func testOnlyAChatWithNothingSaidOrRunningIsFresh() {
        func fresh(entries: Int = 0, hasOlder: Bool = false, loadingOlder: Bool = false,
                   runIsOpen: Bool = false, opening: Bool = false, scheduled: Int = 0) -> Bool {
            WelcomeState.isFresh(entries: entries, hasOlder: hasOlder, loadingOlder: loadingOlder,
                                 runIsOpen: runIsOpen, opening: opening, scheduled: scheduled)
        }
        XCTAssertTrue(fresh())
        XCTAssertFalse(fresh(entries: 1))
        XCTAssertFalse(fresh(hasOlder: true))
        XCTAssertFalse(fresh(loadingOlder: true))
        XCTAssertFalse(fresh(runIsOpen: true))
        XCTAssertFalse(fresh(opening: true))
        XCTAssertFalse(fresh(scheduled: 1))
    }
}
