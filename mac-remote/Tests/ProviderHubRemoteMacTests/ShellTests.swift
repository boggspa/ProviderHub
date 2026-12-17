import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The rail, the header and the glass: the parts of the window around the transcript.
final class ShellTests: RemoteTestCase {
    /// Every other test draws the opaque surfaces, as before glass.
    override func tearDown() {
        Glass.forced = false
        super.tearDown()
    }

    private func chat(_ id: String, _ title: String, folder: String?, updated: Double, model: String = "GPT 6.1 Sol") -> RemoteChat {
        var chat = RemoteChat(id: id, title: title, status: "Ready", busy: false, pendingApproval: false)
        chat.workspace = folder
        chat.updated = updated
        chat.modelLabel = model
        return chat
    }

    // MARK: The rail

    func testTheRailListsRecentsThenEveryFolderNewestFirst() {
        let now = Date().timeIntervalSince1970
        var chats = (1...12).map { chat("c\($0)", "Chat \($0)", folder: "/Users/x/Developer/BF2-Rework", updated: now - Double($0) * 60) }
        chats.append(chat("p1", "Release", folder: "/Users/x/Developer/Provider Hub", updated: now - 30, model: "Claude Opus 5.5"))
        chats.append(chat("loose", "No folder", folder: nil, updated: now - 10))
        let items = Rail.items(chats, collapsed: [])
        // Recents: the ten that moved last, wherever they work.
        guard case .recents(open: true) = items[0] else { return XCTFail("Recents heads the rail") }
        let recents = items[1...10].compactMap { item -> String? in if case .chat(let id, _, let folder) = item, folder { return id }; return nil }
        XCTAssertEqual(recents, ["loose", "p1", "c1", "c2", "c3", "c4", "c5", "c6", "c7", "c8"])
        XCTAssertEqual(items[11], .section("Workspaces"))
        // Folders in the order their newest chat moved; chats with none last.
        let folders = items.compactMap { item -> String? in if case .workspace(_, let label, _, _) = item { return label }; return nil }
        XCTAssertEqual(folders, ["Provider Hub", "BF2-Rework", "Other chats"])
        // Under its folder a chat shows its model and age, not the folder again.
        XCTAssertTrue(items.contains(.chat(id: "c12", place: "workspace:/Users/x/Developer/BF2-Rework:c12", showsFolder: false)))
        XCTAssertEqual(Rail.detail(chats[12], showsFolder: true), "Provider Hub · Claude Opus 5.5")
        XCTAssertEqual(Rail.detail(chats[12], showsFolder: false), "Claude Opus 5.5")
        XCTAssertEqual(Rail.age(chats[0], now: Date(timeIntervalSince1970: now)), "1m")
    }

    func testTheRailFollowsTheUsersLastMessageNotLaterReplies() {
        let now = Date().timeIntervalSince1970
        // A reply landed in "busy" after "asked" got its message: newer
        // `updated`, older message. "old" comes from a Host before the field.
        var busy = chat("busy", "Long run", folder: "/x/app", updated: now)
        busy.lastUserMessage = now - 300
        var asked = chat("asked", "Question", folder: "/x/app", updated: now - 60)
        asked.lastUserMessage = now - 60
        let old = chat("old", "Older Mac", folder: "/x/app", updated: now - 120)
        func recents(_ chats: [RemoteChat]) -> [String] {
            Rail.items(chats, collapsed: []).compactMap { item -> String? in
                if case .chat(let id, let place, _) = item, place.hasPrefix("recent:") { return id }; return nil
            }
        }
        XCTAssertEqual(recents([busy, asked, old]), ["asked", "old", "busy"])
        XCTAssertEqual(RemoteChat.newestFirst([busy, asked, old]).map(\.id), ["asked", "old", "busy"])
        // Ages count from the same time, so they read in the rail's order.
        let clock = Date(timeIntervalSince1970: now)
        XCTAssertEqual([asked, old, busy].map { Rail.age($0, now: clock) }, ["1m", "2m", "5m"])
        XCTAssertEqual(WelcomeState.chooseChat(chats: [busy, asked, old], canCreate: true, models: [], now: clock).recents.map(\.detail),
                       ["app · 1m", "app · 2m", "app · 5m"])
        // A new message or a steer moves it up, in the rail and the welcome pane.
        busy.lastUserMessage = now + 5
        XCTAssertEqual(recents([busy, asked, old]), ["busy", "asked", "old"])
        XCTAssertEqual(WelcomeState.chooseChat(chats: [old, asked, busy], canCreate: true, models: []).recents.map(\.id), ["busy", "asked", "old"])
    }

    func testScheduledRailOrdersNextDueBeforeFailedAndKeepsSearchUnique() {
        var soon = chat("soon", "Soon", folder: nil, updated: 1)
        var later = chat("later", "Later", folder: nil, updated: 3)
        var failed = chat("failed", "Failed", folder: nil, updated: 5)
        var waiting = chat("waiting", "Waiting", folder: nil, updated: 2)
        soon.scheduledCount = 2; soon.scheduledNext = 100
        later.scheduledCount = 1; later.scheduledNext = 200
        failed.scheduledCount = 1
        waiting.scheduledCount = 1; waiting.scheduledAfter = 1
        let chats = [failed, waiting, later, soon]
        let items = Rail.items(chats, collapsed: [Rail.recentsKey])
        XCTAssertEqual(Array(items.dropFirst(2)), [soon, later, waiting, failed].map { .chat(id: $0.id, place: "scheduled:" + $0.id, showsFolder: true) })
        XCTAssertEqual(Rail.items(chats, collapsed: [], search: "soon").count, 1)
        XCTAssertEqual(Rail.scheduledLabel(waiting), "1 scheduled, waiting on work")
        XCTAssertEqual(Rail.scheduledLabel(failed), "1 scheduled, failed")
        XCTAssertEqual(Rail.scheduledLabel(soon), "2 scheduled")
    }

    func testFoldingAndTwoFoldersWithOneName() {
        let now = Date().timeIntervalSince1970
        let chats = [chat("a", "One", folder: "/Users/x/work/app", updated: now), chat("b", "Two", folder: "/Users/x/play/app", updated: now - 5)]
        var items = Rail.items(chats, collapsed: [Rail.recentsKey, "/Users/x/work/app"])
        XCTAssertEqual(items.first, .recents(open: false))
        XCTAssertFalse(items.contains { if case .chat(_, let place, _) = $0 { return place.hasPrefix("recent:") }; return false })
        // Two folders called "app": each heading also gives its path.
        XCTAssertTrue(items.contains(.workspace(path: "/Users/x/work/app", label: "app", detail: "/Users/x/work/app", open: false)))
        XCTAssertTrue(items.contains(.workspace(path: "/Users/x/play/app", label: "app", detail: "/Users/x/play/app", open: true)))
        XCTAssertFalse(items.contains(.chat(id: "a", place: "workspace:/Users/x/work/app:a", showsFolder: false)), "a folded folder hides its chats")
        // A Mac that sends no folders gets Recents with every chat, and no Workspaces.
        let older = (1...14).map { chat("o\($0)", "Old \($0)", folder: nil, updated: now - Double($0)) }
        items = Rail.items(older, collapsed: [])
        XCTAssertEqual(items.count, 15)
        XCTAssertFalse(items.contains(.section("Workspaces")))
        XCTAssertEqual(Rail.items([], collapsed: [], connected: false), [.note("Your Mac’s chats appear here once it is reachable.")])
    }

    func testSearchFindsChatsByTitleModelOrFolder() {
        let now = Date().timeIntervalSince1970
        let chats = [chat("a", "Fix Kamino's rotation", folder: "/x/BF2-Rework", updated: now),
                     chat("b", "Release checklist", folder: "/x/Provider Hub", updated: now - 5, model: "Claude Opus 5.5")]
        XCTAssertEqual(Rail.items(chats, collapsed: [], search: "kamino"), [.chat(id: "a", place: "search:a", showsFolder: true)])
        XCTAssertEqual(Rail.items(chats, collapsed: [], search: "opus provider"), [.chat(id: "b", place: "search:b", showsFolder: true)])
        XCTAssertEqual(Rail.items(chats, collapsed: [], search: "nothing like it"), [.note("No matches")])
    }

    func testTheRailOpensChatsFoldsAndStartsAChatInAFolder() {
        let (model, _) = make("chat")
        let sidebar = SidebarView()
        sidebar.frame = NSRect(x: 0, y: 0, width: 252, height: 700)
        var selected: [String] = [], started: [String?] = []
        sidebar.onSelect = { selected.append($0) }
        sidebar.onNewChat = { started.append($0) }
        sidebar.update(chats: model.store.chats, selected: Fixtures.solo, models: model.models, connection: ConnectionSummary(tone: .connected, title: "Connected"))
        XCTAssertEqual(sidebar.listed.first, "Recents")
        XCTAssertTrue(sidebar.listed.contains("Release checklist for build 135 | Provider Hub · Claude Opus 5.5"))
        guard let folder = sidebar.items.firstIndex(where: { if case .workspace(_, let label, _, _) = $0 { return label == "Provider Hub" }; return false }) else {
            return XCTFail("the Provider Hub folder is listed")
        }
        sidebar.click(row: folder, onPlus: true)
        XCTAssertEqual(started, [Fixtures.hubWorkspace])
        sidebar.click(row: folder)
        XCTAssertTrue(sidebar.listed.contains("> Provider Hub (folded)"))
        sidebar.click(row: 1)
        XCTAssertEqual(selected.count, 1)
        sidebar.search("water")
        XCTAssertEqual(sidebar.listed.count, 2, "two titles mention water")
        sidebar.search("water plane")
        XCTAssertEqual(sidebar.listed, ["Why is the water plane at zero? | BF2-Rework · Mistral Medium 3.5"])
    }

    // MARK: The header

    func testTheChatSplitLaysOutBothDirectionsAndClosesOnlyTheSecondPane() throws {
        let (model, transport) = make("chat")
        model.load([Fixtures.snapshot(Fixtures.solo, busy: false, extra: ["extensionVersion": 8])])
        let controller = MainWindowController(model: model, preferences: defaults(), fixed: true)
        defer { controller.window?.close() }
        let content = try XCTUnwrap(controller.window?.contentView)

        controller.showChatPane(Fixtures.team, sideBySide: true)
        let centers = views(CenterView.self, in: content)
        XCTAssertEqual(centers.count, 2)
        let left = try XCTUnwrap(centers.first)
        let second = try XCTUnwrap(centers.last)
        XCTAssertGreaterThan(left.frame.width, 200)
        XCTAssertGreaterThan(second.frame.width, 200)
        XCTAssertLessThanOrEqual(left.frame.maxX, second.frame.minX)
        let paneID = try XCTUnwrap(transport.sent.last { $0.chat == Fixtures.team }?.pane)

        controller.showChatPane(Fixtures.team, sideBySide: false)
        XCTAssertGreaterThan(left.frame.height, 250)
        XCTAssertGreaterThan(second.frame.height, 250)
        XCTAssertFalse(left.frame.intersects(second.frame))
        XCTAssertEqual(model.selectedChatID, Fixtures.solo)

        controller.closeChatPane(nil)
        XCTAssertEqual(views(CenterView.self, in: content).count, 1)
        XCTAssertEqual(transport.sent.last?.method, "pane.close")
        XCTAssertEqual(transport.sent.last?.pane, paneID)
        XCTAssertEqual(model.selectedChatID, Fixtures.solo)
    }

    func testChatPanesSplitAgainUpToFourAndCloseBackToOne() throws {
        let (model, transport) = make("chat")
        model.load([Fixtures.snapshot(Fixtures.solo, busy: false, extra: ["extensionVersion": 8])])
        let controller = MainWindowController(model: model, preferences: defaults(), size: NSSize(width: 1600, height: 1000), fixed: true)
        defer { controller.window?.close() }
        let content = try XCTUnwrap(controller.window?.contentView)
        controller.toggleSidebar(nil)
        controller.toggleInspector(nil)

        // Right of the chat, then below that new pane, then below the chat:
        // a two by two grid, the Mac's limit of three chats beside the window's own.
        controller.showChatPane(Fixtures.team, sideBySide: true)
        controller.showChatPane(Fixtures.idle, sideBySide: false, splitting: 1)
        let three = views(CenterView.self, in: content)
        XCTAssertEqual(three.count, 3)
        let frames = three.map { $0.convert($0.bounds, to: content) }
        for (index, a) in frames.enumerated() {
            XCTAssertGreaterThan(a.width, 290)
            XCTAssertGreaterThan(a.height, 200)
            for b in frames[(index + 1)...] { XCTAssertFalse(a.insetBy(dx: 1, dy: 1).intersects(b), "panes overlap") }
        }
        let opened = transport.sent.filter { $0.method == "pane.open" || ($0.pane != nil && $0.chat != nil) }
        XCTAssertFalse(opened.isEmpty)
        XCTAssertEqual(Set(transport.sent.compactMap { $0.pane }).count, 2, "two more chats, each in a pane of its own")

        // A chat already in a pane is not opened twice.
        controller.showChatPane(Fixtures.idle, sideBySide: false)
        XCTAssertEqual(views(CenterView.self, in: content).count, 3)

        // Closing the middle pane gives its room back to the others.
        controller.closeChatPane(nil)
        XCTAssertEqual(views(CenterView.self, in: content).count, 2)
        controller.closeChatPane(nil)
        XCTAssertEqual(views(CenterView.self, in: content).count, 1)
        let only = try XCTUnwrap(views(CenterView.self, in: content).first)
        XCTAssertGreaterThan(only.frame.width, 1000, "the window's own chat fills the area again")
        XCTAssertEqual(model.selectedChatID, Fixtures.solo)
    }

    /// The View menu validates Hide Sidebar along the responder chain, and
    /// NSSplitView answers for `toggleSidebar:` by asking its delegate. A split
    /// that is its own delegate asks itself for ever (a crash on Big Sur).
    func testNoSplitIsItsOwnDelegateSoTheViewMenuCanValidate() throws {
        let (model, _) = make("chat")
        model.load([Fixtures.snapshot(Fixtures.solo, busy: false, extra: ["extensionVersion": 8])])
        let controller = MainWindowController(model: model, preferences: defaults(), size: NSSize(width: 1600, height: 1000), fixed: true)
        defer { controller.window?.close() }
        let content = try XCTUnwrap(controller.window?.contentView)
        controller.showChatPane(Fixtures.team, sideBySide: true)
        controller.showChatPane(Fixtures.idle, sideBySide: false, splitting: 1)

        let splits = views(NSSplitView.self, in: content)
        XCTAssertGreaterThanOrEqual(splits.count, 3, "the window's split and one for each split chat")
        for split in splits {
            XCTAssertNotNil(split.delegate)
            XCTAssertFalse(split.delegate === split, "\(type(of: split)) is its own delegate")
            // Only safe to ask once the delegate is known to be another object.
            if split.delegate !== split { _ = split.responds(to: #selector(MainWindowController.toggleSidebar(_:))) }
        }
        let item = NSMenuItem(title: "Hide Sidebar", action: #selector(MainWindowController.toggleSidebar(_:)), keyEquivalent: "")
        XCTAssertTrue(controller.validateMenuItem(item))
    }

    func testWorkspaceFooterAndComposerShowTheSelectedChat() {
        let (model, transport) = make("context")
        let controller = MainWindowController(model: model, preferences: defaults(), fixed: true)
        defer { controller.window?.close() }
        let window = try? XCTUnwrap(controller.window)
        XCTAssertEqual(window?.titleVisibility, .hidden)
        XCTAssertNil(window?.toolbar, "the header carries the window's buttons now")
        XCTAssertTrue(window?.styleMask.contains(.fullSizeContentView) ?? false)
        let header = views(HeaderView.self, in: controller.window!.contentView!).first
        let footer = views(WorkspaceFooter.self, in: controller.window!.contentView!).first
        let ring = views(ContextButton.self, in: controller.window!.contentView!).first
        XCTAssertEqual(footer?.folder, Fixtures.workspace)
        XCTAssertEqual(footer?.git?.branch, "main")
        XCTAssertEqual(footer?.git?.files, 3)
        XCTAssertEqual(ring?.context?.total.used, 172_900)
        XCTAssertEqual(ring?.context?.total.limit, 950_000)
        XCTAssertEqual(header?.shown.buttons, ["Hide saved chats", "Hide inspector"])
        XCTAssertNil(header?.shown.zoom)
        // A Mac that answers git_status for a remote is asked when the chat opens.
        XCTAssertNil(control(transport, "git_status"), "this fixture's Mac is an older one (options version 2)")
        // Hiding the rail brings New chat into the header, as on the Mac.
        controller.toggleSidebar(nil)
        XCTAssertEqual(header?.shown.buttons, ["Show saved chats", "New chat (⌘N)", "Hide inspector"])
        controller.zoomIn(nil)
        XCTAssertEqual(header?.shown.zoom, "115%")
    }

    func testWorkingTeamContextRetainsMemberReadingsAndUnknownWindows() {
        let (model, _) = make("team")
        let controller = MainWindowController(model: model, preferences: defaults(), fixed: true)
        defer { controller.window?.close() }
        let context = views(ContextButton.self, in: controller.window!.contentView!).first?.context
        XCTAssertEqual(context?.isTeam, true)
        XCTAssertEqual(context?.seats.map(\.name), ["Sol", "Opus", "Medium"])
        XCTAssertEqual(context?.seats.map(\.usage.used), [172_900, 812_000, nil])
        XCTAssertEqual(context?.seats.first { $0.working }?.name, "Opus")
        XCTAssertEqual(context?.total.used, 984_900)
        XCTAssertNil(context?.total.limit, "the third member's window is unknown")
    }

    func testAMacThatAnswersGitIsAskedWhenAChatOpens() {
        let (model, transport) = make("chat")
        deliver(model, ["event": "control", "chat": NSNull(), "panel": "options", "value": ["version": 4, "workspaces": []]])
        XCTAssertTrue(model.gitAvailable)
        model.refreshGit()
        XCTAssertNotNil(control(transport, "git_status"))
        XCTAssertEqual(CompanionGitSummary(.object(["branch": .string("main"), "files": .number(1), "added": .number(2), "deleted": .number(0),
                                           "ahead": .number(0), "behind": .null, "upstream": .null]))?.explanation,
                       "main · ↑ counts local commits; no upstream; tracked diff totals")
        XCTAssertNil(CompanionGitSummary(.null), "outside a repository there is no Git line")
    }

    // MARK: Glass

    func testGlassClearsThePanesAndKeepsThePaperOpaque() {
        let probe = FillView()
        probe.appearance = NSAppearance(named: .darkAqua)
        Glass.forced = false
        var posts = 0
        let token = NotificationCenter.default.addObserver(forName: Glass.changed, object: nil, queue: nil) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        XCTAssertTrue(Theme.pane.isOpaque(in: probe))
        XCTAssertTrue(probe.isOpaque)
        Glass.forced = true
        XCTAssertTrue(Glass.isOn)
        XCTAssertFalse(Theme.pane.isOpaque(in: probe), "on glass the panes are clear over their backdrop")
        XCTAssertFalse(probe.isOpaque)
        XCTAssertTrue(Theme.paper.isOpaque(in: probe), "the transcript stays opaque paper")
        XCTAssertTrue(Theme.raised.isOpaque(in: probe), "tints on the paper stay composited")
        XCTAssertFalse(Theme.Pane.raised.isOpaque(in: probe), "tints on glass show through")
        var paper: CGFloat = 0
        probe.effectiveAppearance.performAsCurrentDrawingAppearance { paper = Theme.paper.usingColorSpace(.sRGB)?.redComponent ?? 0 }
        XCTAssertEqual(paper * 255, 18, accuracy: 0.6, "the Mac's #121212 paper")
        let scroll = PaneScrollView()
        XCTAssertFalse(scroll.drawsBackground)
        Glass.forced = false
        XCTAssertTrue(scroll.drawsBackground)
        XCTAssertEqual(posts, 2)
    }

    /// The glass is drawn once and again only when its size changes: a reply
    /// streaming into the transcript beside it never makes it draw.
    func testAStreamedReplyNeverRedrawsTheGlass() {
        Glass.render = .flat
        Glass.forced = true
        defer { Glass.render = .live }
        let (model, _) = make("chat")
        let controller = MainWindowController(model: model, preferences: defaults(), fixed: true)
        defer { controller.window?.close() }
        guard let window = controller.window else { return XCTFail("the controller makes its window") }
        // On screen, off to the side, as RosterTests anchors its popovers: a
        // window never ordered in draws nothing.
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        let before = GlassBackdrop.sheenDraws
        window.orderFrontRegardless()
        // The first drawing happens as the run loop turns; wait until it has
        // settled, the count unchanged for a few turns.
        var drawn = before, quiet = 0
        let deadline = Date().addingTimeInterval(5)
        while quiet < 4, Date() < deadline {
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            quiet = GlassBackdrop.sheenDraws == drawn ? quiet + 1 : 0
            drawn = GlassBackdrop.sheenDraws
        }
        XCTAssertGreaterThanOrEqual(drawn - before, 3, "the rail, the header and the inspector each draw their glass once shown")
        var said = ""
        for step in 0..<20 {
            let words = "and \(step) more words "
            deliver(model, ["event": "delta", "chat": Fixtures.solo, "id": "glass-live", "offset": said.unicodeScalars.count, "text": words])
            said += words
            RunLoop.main.run(until: Date().addingTimeInterval(0.09))
            window.displayIfNeeded()
        }
        let transcript = views(TranscriptView.self, in: window.contentView!).first
        XCTAssertTrue(transcript?.textView.string.contains("and 19 more words") ?? false, "the reply reached the transcript")
        XCTAssertEqual(GlassBackdrop.sheenDraws, drawn, "a streamed reply never redraws the glass")
        window.setContentSize(NSSize(width: window.frame.width + 40, height: window.frame.height))
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertGreaterThan(GlassBackdrop.sheenDraws, drawn, "a new size draws it again")
    }

    func testGlassFollowsThePreferenceAndTheMenu() {
        let preferences = defaults()
        Glass.start(preferences: preferences)
        Glass.forced = nil
        XCTAssertTrue(Glass.preferred, "on until turned off")
        XCTAssertEqual(Glass.isOn, !Glass.reducedTransparency)
        let (model, _) = make("chat")
        let controller = MainWindowController(model: model, preferences: preferences, fixed: true)
        defer { controller.window?.close() }
        let item = NSMenuItem(title: "Glass Effects", action: #selector(MainWindowController.toggleGlass(_:)), keyEquivalent: "")
        XCTAssertEqual(controller.validateMenuItem(item), !Glass.reducedTransparency)
        XCTAssertEqual(item.state, Glass.isOn ? .on : .off)
        controller.toggleGlass(nil)
        XCTAssertFalse(Glass.preferred)
        XCTAssertFalse(Glass.isOn)
        XCTAssertEqual(preferences.object(forKey: Glass.preferenceKey) as? Bool, false)
        controller.toggleGlass(nil)
        XCTAssertTrue(Glass.preferred)
        Glass.start(preferences: .standard)
    }
}
