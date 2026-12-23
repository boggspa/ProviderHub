import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The transcript is one attributed string that a stream edits in place. What
/// an edit leaves must be exactly what drawing it all again gives.
final class TranscriptTests: XCTestCase {
    private func model(_ scenario: String) -> RemoteModel {
        let suite = "ProviderHubRemoteMacTests.transcript." + UUID().uuidString
        let model = RemoteModel(transport: NullTransport(), preferences: UserDefaults(suiteName: suite)!)
        model.load(Fixtures.session(scenario))
        UserDefaults.standard.removePersistentDomain(forName: suite)
        return model
    }

    private func keys(_ model: RemoteModel, _ expansion: TranscriptExpansion = TranscriptExpansion()) -> [SegmentKey] {
        TranscriptBuilder.keys(model.transcript!, expansion: expansion, style: TranscriptStyle())
    }

    private func text(_ model: RemoteModel) -> String {
        TranscriptDocument.attributed(keys(model), fonts: TranscriptFonts.at(1)).text.string
    }

    func testStreamedDeltasEditInPlaceAndMatchAFullRebuild() {
        for (scenario, chat) in [("chat", Fixtures.solo), ("team", Fixtures.team)] {
            let model = model(scenario)
            let document = TranscriptDocument()
            var expansion = TranscriptExpansion()
            document.rebuild(keys(model), zoom: 1)
            let reply = Array((Fixtures.streamed + "\n\n" + Fixtures.reply).unicodeScalars)
            var cursor = model.store.cursor, sizes: [Int] = []
            let steps = 120
            for step in 0..<steps {
                let from = step * reply.count / steps, to = (step + 1) * reply.count / steps
                cursor += 1
                model.receive(["method": "session.delta", "params": ["cursor": cursor, "event": [
                    "event": "delta", "chat": chat, "id": "test-live", "offset": from,
                    "text": String(String.UnicodeScalarView(reply[from..<to]))]]])
                // Opening a fold and a tool row mid-stream is a structural change beside the delta.
                if step == 40, let fold = document.keys.first(where: { $0.kind == .fold }) { expansion.folds[fold.id] = true }
                if step == 70, let tool = model.store.visibleEntries.first(where: { $0.role == "tool" }) { expansion.tools.insert(tool.id) }
                if step == 90 { expansion = TranscriptExpansion() }
                if let edit = document.apply(keys(model, expansion)), ![40, 70, 90].contains(step) { sizes.append(edit.removed + edit.inserted) }
                let fresh = TranscriptDocument.attributed(keys(model, expansion), fonts: document.fonts).text
                XCTAssertTrue(document.storage.isEqual(to: fresh), "\(scenario): step \(step) differs from a full rebuild")
            }
            // A delta replaces about what it added, not its whole reply.
            XCTAssertLessThan(sizes.sorted()[sizes.count / 2], 120, scenario)
        }
    }

    func testTheUserLabelIsForTeamsOnly() {
        XCTAssertFalse(text(model("chat")).contains("User:"))
        XCTAssertTrue(text(model("team")).contains("User: Lets make a fresh folder"))
    }

    func testToolRowsUseTheMacsPhrasing() {
        let solo = text(model("chat"))
        XCTAssertTrue(solo.contains("Worked"), solo)
        XCTAssertTrue(solo.contains("Working"), solo)
        XCTAssertFalse(solo.contains("grep -n sun"), solo)
        XCTAssertTrue(solo.contains("Edited"), solo)
        let team = text(model("team"))
        XCTAssertTrue(team.contains("Sol reached a checkpoint"), team)
    }

    /// Only web addresses become links; anything else keeps its words.
    func testOnlyWebLinksOpen() {
        let out = NSMutableAttributedString()
        MarkdownRenderer.render("[local](file:///etc/hosts) and [web](https://example.com) and [mail](mailto:a@b.c)", id: "x", gap: 0,
                                lenient: false, copied: nil, fonts: TranscriptFonts.at(1), into: out)
        var links: [String] = []
        out.enumerateAttribute(.link, in: NSRange(location: 0, length: out.length)) { value, _, _ in
            if let url = value as? URL { links.append(url.absoluteString) }
        }
        XCTAssertEqual(links, ["https://example.com"])
        XCTAssertTrue(out.string.contains("local and web and mail"))
    }

    func testCopiedTextIsWhatWasWritten() {
        XCTAssertEqual(TranscriptTextView.plain("a\u{FFFC} b\u{2028}c"), "a b\nc")
    }

    // MARK: Rows as the Mac draws them

    private func rendered(_ key: SegmentKey) -> NSAttributedString { TranscriptRenderer.render(key, fonts: TranscriptFonts.at(1)) }

    private func attachments(_ text: NSAttributedString) -> [String] {
        var keys: [String] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let glyph = value as? InlineGlyph { keys.append(glyph.key) }
        }
        return keys
    }

    private func color(_ text: NSAttributedString, of words: String) -> NSColor? {
        let range = (text.string as NSString).range(of: words)
        guard range.location != NSNotFound else { return nil }
        return text.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
    }

    @MainActor func testViewerTogglesBetweenFitAndOneScreenPixelPerImagePixel() throws {
        _ = NSApplication.shared
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 1200,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let original = NSImage(size: NSSize(width: 800, height: 600))
        original.addRepresentation(bitmap)
        ChatImageViewer.shared.show(original, named: "Viewer test")
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Viewer test" })
        defer { window.close() }
        window.setContentSize(NSSize(width: 400, height: 300))
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(root.subviews.compactMap { $0 as? NSScrollView }.first)
        let zoom = try XCTUnwrap(root.subviews.compactMap { $0 as? NSSegmentedControl }.first)
        let picture = try XCTUnwrap(scroll.documentView?.subviews.compactMap { $0 as? NSImageView }.first)
        XCTAssertEqual(picture.frame.size, scroll.contentSize)
        zoom.selectedSegment = 1
        XCTAssertTrue(zoom.sendAction(zoom.action, to: zoom.target))
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(picture.frame.width * window.backingScaleFactor, 1600, accuracy: 0.01)
        XCTAssertEqual(picture.frame.height * window.backingScaleFactor, 1200, accuracy: 0.01)
    }

    func testImageOnlyReplyDrawsClickableThumbnailAndOpensItsOriginal() throws {
        let file = ["id": "image1", "name": "Mockup.png", "kind": "image", "size": 68] as [String: Any]
        let entry = RemoteEntry.decode(["id": "reply", "role": "assistant", "memberID": "designer",
            "memberName": "Designer", "attachments": [file]], fallback: "missing")
        let bytes = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jGJ8AAAAASUVORK5CYII="))
        let key = SegmentKey(id: "reply", kind: .entry, entries: [entry], thumbnails: ["image1": bytes])
        let text = rendered(key)
        XCTAssertFalse(text.string.contains("Thinking"))
        XCTAssertTrue(text.string.contains("Mockup.png"))
        XCTAssertNotNil(text.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)
        let link = try XCTUnwrap(text.attribute(.link, at: 0, effectiveRange: nil) as? String)
        var snapshot = try XCTUnwrap(model("solo").transcript)
        snapshot.entries = [entry]
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
        view.show(snapshot)
        let offset = view.document.offset(ofSegment: try XCTUnwrap(view.document.keys.firstIndex(where: { $0.id == entry.id })))
        var opened: String?
        view.onImage = { file, chat in opened = chat + "/" + file.id }
        XCTAssertTrue(view.textView(view.textView, clickedOnLink: link, at: offset))
        XCTAssertEqual(opened, snapshot.chat.id + "/image1")
    }

    func testAnErrorIsATriangleBesideWordsInInk() {
        let entry = RemoteEntry(id: "x1", role: "error", text: "Claude (Anthropic API) CLI route failed", summary: "", detail: "",
                                tool: "", memberName: "", isError: true)
        let text = rendered(SegmentKey(id: "x1", kind: .entry, gap: 26, entries: [entry]))
        XCTAssertTrue(attachments(text).contains { $0.hasPrefix("symbol|exclamationmark.triangle.fill|failure") })
        XCTAssertEqual(color(text, of: "Claude (Anthropic API)"), Theme.ink)
        XCTAssertEqual((text.attribute(.font, at: (text.string as NSString).range(of: "Claude").location, effectiveRange: nil) as? NSFont)?.pointSize, 13)
    }

    func testANoticeIsADividerAndAParkedMemberOpensToItsDiagnostics() {
        let notice = RemoteEntry(id: "n1", role: "notice", text: "Switched to Claude Opus 5.5.", summary: "", detail: "", tool: "", memberName: "", isError: false)
        let divider = rendered(SegmentKey(id: "n1", kind: .entry, gap: 26, entries: [notice]))
        XCTAssertNotNil(divider.attribute(.divider, at: 0, effectiveRange: nil))
        XCTAssertEqual((divider.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment, .center)

        var parked = RemoteEntry(id: "n2", role: "notice", text: "Team member stopped after 3 failed requests: HTTP 402.", summary: "",
                                 detail: "Attempt 1: HTTP 402", tool: "", memberName: "Medium", isError: false)
        parked.memberID = "m3"
        let closed = rendered(SegmentKey(id: "n2", kind: .entry, gap: 26, entries: [parked]))
        XCTAssertTrue(closed.string.contains("Medium stopped after 3 failed requests"), closed.string)
        XCTAssertEqual(closed.attribute(.disclosure, at: 0, effectiveRange: nil) as? NSNumber, 2, "its chevron stays in sight")
        XCTAssertNotNil(closed.attribute(.trailRule, at: 0, effectiveRange: nil))
        XCTAssertFalse(closed.string.contains("Attempt 1"))
        let open = rendered(SegmentKey(id: "n2", kind: .entry, gap: 26, entries: [parked], open: true))
        XCTAssertTrue(open.string.contains("Attempt 1: HTTP 402"))
    }

    func testARunningCallsVerbTakesTheAccentAndItsSpeakerSpins() {
        let model = model("chat")
        let all = keys(model)
        guard var running = all.last(where: { $0.kind == .fold && $0.entries.first?.role == "tool" && !$0.live.isEmpty }) else {
            return XCTFail("the fixture's grep is not live")
        }
        XCTAssertFalse(running.open)
        XCTAssertTrue(rendered(running).string.contains("Working"))
        running.open = true
        let text = rendered(running)
        XCTAssertTrue(text.string.contains("grep -n sun BF2-Rework/tools/import_kamino.py"))
        XCTAssertEqual(color(text, of: "Running"), Theme.accent(running.brand.accentHex))
        XCTAssertEqual(running.entries[0].detail, "Running…")
        // The speaker above it is working: room for the spinner after the name, and no time in the words.
        guard let speaker = all[..<all.firstIndex(where: { $0.id == running.id })!].last(where: { $0.kind == .speaker }) else {
            return XCTFail("no speaker above the running call")
        }
        XCTAssertEqual(speaker.flags, ["live"])
        let header = rendered(speaker)
        var spins = false
        header.enumerateAttribute(.spinner, in: NSRange(location: 0, length: header.length)) { value, _, _ in spins = spins || value != nil }
        XCTAssertTrue(spins)
        XCTAssertFalse(header.string.contains(speaker.note), "the time waits for the pointer")
        XCTAssertNotNil(header.attribute(.hoverStamp, at: 0, effectiveRange: nil))
        XCTAssertNotNil(header.attribute(.toolTip, at: 1, effectiveRange: nil))
    }

    // MARK: Progressive disclosure

    func testCompletedProgressFoldsByContributionAndFailuresStayVisible() throws {
        let progress = RemoteEntry.decode(["id": "progress", "role": "assistant", "presentationRole": "progress",
            "contributionID": "one", "text": "Checking the **remaining** files."], fallback: "missing")
        var answer = RemoteEntry.decode(["id": "answer", "role": "assistant", "presentationRole": "answer",
            "contributionID": "two", "text": "Finished."], fallback: "missing")
        let failed = RemoteEntry.decode(["id": "failed", "role": "tool", "tool": "read_file", "summary": "Missing file",
                                         "isError": true], fallback: "missing")
        func layout(_ rows: [RemoteEntry]) -> [SegmentKey] {
            TranscriptBuilder.keys(snapshot(rows, hasOlder: false), expansion: TranscriptExpansion(), style: TranscriptStyle())
        }
        XCTAssertTrue(layout([progress, answer]).contains { $0.id == progress.id })
        answer.contributionID = "one"
        let keys = layout([failed, progress, answer])
        XCTAssertTrue(keys.contains { $0.kind == .entry && $0.id == failed.id })
        XCTAssertTrue(keys.contains { $0.kind == .entry && $0.id == answer.id })
        var fold = try XCTUnwrap(keys.first { $0.kind == .fold })
        XCTAssertEqual(fold.entries, [progress])
        XCTAssertFalse(rendered(fold).string.contains("Checking"))
        fold.open = true
        XCTAssertTrue(rendered(fold).string.contains("Checking the remaining files."))
        XCTAssertEqual(fold.entries.first?.text, "Checking the **remaining** files.")
    }

    func testHostControlsProgressVisibilityEvenWithAnOlderReactionRecord() {
        // The host omits the progress role on a message with reactions.
        var progress = RemoteEntry.decode(["id": "p", "role": "assistant", "text": "Checking files."], fallback: "missing")
        let answer = RemoteEntry.decode(["id": "a", "role": "assistant", "text": "Done.",
                                         "presentationRole": "answer"], fallback: "missing")
        let reaction = RemoteEntry.decode(["id": "r", "role": "tool", "tool": "react_to_message",
            "detail": #"{"entry_id":"p","reactions":[{"emoji":"👍","by":"Sol"}]}"#], fallback: "missing")
        let reacted = snapshot([progress, answer], hasOlder: false)
        XCTAssertTrue(TranscriptBuilder.outline(reacted).segments.contains { $0.id == progress.id })
        progress.presentationRole = "progress"
        let withdrawn = snapshot([progress, answer, reaction], hasOlder: false)
        XCTAssertTrue(TranscriptBuilder.outline(withdrawn).segments.contains { $0.id == "fold-p" })
    }

    func testOpenFoldFollowsItsToolsWhenProgressJoinsAndTotalsMoveToChanges() throws {
        let progress = RemoteEntry.decode(["id": "p", "role": "assistant", "presentationRole": "progress",
                                           "text": "Checking files."], fallback: "missing")
        let patch = RemoteEntry.decode(["id": "edit", "role": "tool", "tool": "apply_patch", "changedFiles": ["a.swift"],
                                        "detail": "--- a/a.swift\n+++ b/a.swift\n-old\n+new\n+more"], fallback: "missing")
        var command = RemoteEntry.decode(["id": "check", "role": "tool", "tool": "run_shell",
                                          "summary": "Run in /tmp:\nswift test", "detail": "Running…"], fallback: "missing")
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        var state = snapshot([progress, patch, command], hasOlder: false)
        state.runIsOpen = true
        view.show(state)
        let storage = view.document.storage
        func toggleFold() throws {
            let index = try XCTUnwrap(view.document.keys.firstIndex { $0.kind == .fold })
            let offset = view.document.offset(ofSegment: index)
            let link = try XCTUnwrap(storage.attribute(.link, at: offset, effectiveRange: nil) as? String)
            XCTAssertTrue(view.textView(view.textView, clickedOnLink: link, at: offset))
        }
        XCTAssertTrue(storage.string.contains("+2 −1"))
        XCTAssertFalse(storage.string.contains("1 file"))
        XCTAssertFalse(storage.string.contains("swift test"))
        XCTAssertFalse(view.document.keys.contains { $0.kind == .changes })
        try toggleFold()
        XCTAssertTrue(storage.string.contains("swift test"))

        command.detail = "Passed"
        let answer = RemoteEntry.decode(["id": "a", "role": "assistant", "presentationRole": "answer", "text": "Done."], fallback: "missing")
        view.show(snapshot([progress, patch, command, answer], hasOlder: false))
        let regrouped = try XCTUnwrap(view.document.keys.first { $0.kind == .fold })
        XCTAssertEqual(regrouped.entries.first?.id, progress.id)
        XCTAssertTrue(regrouped.open)
        XCTAssertTrue(storage.string.contains("Checking files."))
        XCTAssertTrue(storage.string.contains("swift test"))
        try toggleFold()
        XCTAssertFalse(storage.string.contains("Checking files."))
        XCTAssertTrue(storage.string.contains("1 file changed +2 −1"))
        XCTAssertEqual(storage.string.components(separatedBy: "+2 −1").count, 2)
        XCTAssertEqual(storage.string.components(separatedBy: "1 file").count, 2)
    }

    func testJumpOpensAnOlderFoldAndScrollsToTheRequestedChild() throws {
        var work = (0..<24).map { index in
            RemoteEntry(id: "tool-\(index)", role: "tool", text: "", summary: "Step \(index)", detail: "done",
                        tool: "run_shell", memberName: "", isError: false)
        }
        let update = String(repeating: "Checking files. ", count: 24) + "Last detail."
        work.insert(RemoteEntry.decode(["id": "update", "role": "assistant", "text": update, "presentationRole": "progress"],
                                       fallback: "missing"), at: 18)
        work.append(RemoteEntry.decode(["id": "done", "role": "assistant", "text": "Done.", "presentationRole": "answer"],
                                       fallback: "missing"))
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 650, height: 270))
        view.layoutSubtreeIfNeeded()
        view.show(snapshot(entries(40) + work + entries(300, from: 40), hasOlder: false))
        XCTAssertFalse(view.document.keys.contains { $0.kind == .fold })
        XCTAssertFalse(view.reveal(entry: "missing"))
        for (id, words) in [("update", update), ("tool-0", "Step 0"), ("tool-22", "Step 22")] {
            XCTAssertTrue(view.reveal(entry: id))
            let storage = view.document.storage
            let location = (storage.string as NSString).range(of: words).location
            guard location != NSNotFound else { return XCTFail("Missing \(id)") }
            XCTAssertEqual(storage.attribute(.foldedEntryID, at: location, effectiveRange: nil) as? String, id)
            let manager = view.document.layoutManager
            let glyph = manager.glyphIndexForCharacter(at: location)
            let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let viewport = view.scroll.contentView.bounds
            XCTAssertEqual(line.minY + view.textView.textContainerOrigin.y - viewport.minY, viewport.height / 3, accuracy: 1)
        }
    }

    func testChangesStartWithTotalsAndExpandToFilesAndDiffs() throws {
        let edit = RemoteEntry.decode(["id": "edit", "role": "tool", "tool": "apply_patch", "changedFiles": ["a.swift"],
            "detail": "--- a/a.swift\n+++ b/a.swift\n-old\n+new\n+more"], fallback: "missing")
        var state = snapshot([edit], hasOlder: false)
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        view.show(state)
        let storage = view.document.storage
        func click(_ words: String) throws {
            let location = (storage.string as NSString).range(of: words).location
            guard location != NSNotFound else { return XCTFail("Missing \(words)") }
            let link = try XCTUnwrap(storage.attribute(.link, at: location, effectiveRange: nil) as? String)
            XCTAssertTrue(view.textView(view.textView, clickedOnLink: link, at: location))
        }
        let header = try XCTUnwrap(view.document.keys.first { $0.kind == .changes })
        XCTAssertFalse(header.open)
        XCTAssertTrue(rendered(header).string.contains("1 file changed +2 −1"))
        XCTAssertFalse(storage.string.contains("a.swift"))
        try click("1 file changed")
        XCTAssertFalse(storage.string.contains("+more"))
        try click("a.swift")
        XCTAssertTrue(storage.string.contains("+more"))
        try click("1 file changed")
        XCTAssertFalse(storage.string.contains("a.swift"))

        let files: [RemoteValue] = (1...7).map { .object(["path": .string("file\($0)"), "added": .number(2), "removed": .number(1)]) }
        state.turnSummaries = [.object(["entryIDs": .array([.string(edit.id)]), "files": .array(files)])]
        view.show(state)
        XCTAssertTrue(storage.string.contains("7 files changed +14 −7"))
        try click("7 files changed")
        XCTAssertFalse(storage.string.contains("file7"))
        try click("Show 1 more")
        XCTAssertTrue(storage.string.contains("file7"))
    }

    // MARK: History

    private func entries(_ count: Int, from start: Int = 0) -> [RemoteEntry] {
        (start..<(start + count)).map { index in
            RemoteEntry(id: "h\(index)", role: index % 2 == 0 ? "user" : "assistant",
                        text: index % 2 == 0 ? "Question \(index)" : "Answer \(index), which runs over a few words so it takes a line.",
                        summary: "", detail: "", tool: "", memberName: "", isError: false)
        }
    }

    /// Spins the main run loop, where the view takes its next steps, until
    /// the condition holds or the time is up.
    @discardableResult
    private func wait(until condition: () -> Bool, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return true
    }

    private func snapshot(_ entries: [RemoteEntry], hasOlder: Bool, from first: String? = nil, loading: Bool = false, connected: Bool = true) -> TranscriptSnapshot {
        var snapshot = TranscriptSnapshot(chat: RemoteChat(id: Fixtures.solo, title: "Long", status: "Ready", busy: false, pendingApproval: false))
        snapshot.entries = entries
        snapshot.hasOlder = hasOlder
        snapshot.firstInOrder = first ?? entries.first?.id
        snapshot.loadingOlder = loading
        snapshot.connected = connected
        return snapshot
    }

    func testTheTopRowWaitsQuietlyAndOffersTryAgainOnlyAfterAFailure() {
        let style = TranscriptStyle()
        let short = snapshot(entries(4), hasOlder: true)
        let outline = TranscriptBuilder.outline(short)
        let waiting = TranscriptBuilder.layout(short, outline: outline, expansion: TranscriptExpansion(), style: style, page: TranscriptPage())
        XCTAssertEqual(waiting.keys.first?.kind, .older)
        let quiet = rendered(waiting.keys[0])
        XCTAssertEqual(quiet.string, "Loading earlier messages…\n")
        var links = 0
        quiet.enumerateAttribute(.link, in: NSRange(location: 0, length: quiet.length)) { value, _, _ in if value != nil { links += 1 } }
        XCTAssertEqual(links, 0, "no Load earlier link: the page comes as the reader nears it")

        var page = TranscriptPage()
        page.failed = true
        let failed = TranscriptBuilder.layout(short, outline: outline, expansion: TranscriptExpansion(), style: style, page: page)
        let retry = rendered(failed.keys[0])
        XCTAssertTrue(retry.string.hasPrefix("Earlier messages did not load."))
        XCTAssertEqual(retry.attribute(.link, at: (retry.string as NSString).range(of: "Try again").location, effectiveRange: nil) as? String, "phr:older")
        // One height whatever the row says.
        XCTAssertEqual((quiet.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.minimumLineHeight,
                       (retry.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.minimumLineHeight)

        let offline = snapshot(entries(4), hasOlder: true, connected: false)
        let away = TranscriptBuilder.layout(offline, outline: outline, expansion: TranscriptExpansion(), style: style, page: page)
        XCTAssertEqual(rendered(away.keys[0]).string, "Earlier messages load when your Mac is connected.\n")
    }

    func testTheLatestPageIsAWindowThatGrowsAChunkAtATimeOnceHeld() {
        let long = snapshot(entries(400), hasOlder: false)
        let outline = TranscriptBuilder.outline(long)
        XCTAssertGreaterThan(outline.segments.count, ChatTranscriptWindow.page * 2)
        let latest = TranscriptBuilder.layout(long, outline: outline, expansion: TranscriptExpansion(), style: TranscriptStyle(), page: TranscriptPage())
        // A reply's header above the page comes with its first row.
        XCTAssertEqual(latest.keys.count - latest.borrowed.count, ChatTranscriptWindow.page)
        XCTAssertTrue(latest.hasEarlier)
        XCTAssertFalse(latest.hasLater)
        XCTAssertNotEqual(latest.keys.first?.kind, .older, "the rows above are the remote's own, not the Mac's")
        var page = TranscriptPage()
        XCTAssertNil(page.window.earlier(in: outline.segments), "the latest page grows only once held")
        page.window = page.window.held(in: outline.segments)
        page.window = page.window.earlier(in: outline.segments)!
        let grown = TranscriptBuilder.layout(long, outline: outline, expansion: TranscriptExpansion(), style: TranscriptStyle(), page: page)
        XCTAssertEqual(grown.keys.count - grown.borrowed.count, ChatTranscriptWindow.page + ChatTranscriptWindow.chunk)
        XCTAssertEqual(grown.keys.last?.id, latest.keys.last?.id)
    }

    /// The view itself, off screen: scrolled near the top it grows the
    /// window ahead of the reader without moving the row they are on, asks
    /// the Mac for the page before when the rows it holds run low, keeps a
    /// failure until Try again, and goes back to the latest page at the end.
    func testScrollingUpPagesHistoryInWithoutMovingTheRowBeingRead() {
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        defer { window.close() }
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        var asked = 0
        view.onLoadOlder = { asked += 1 }
        func spin() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        /// Where a row's words start on screen: its first baseline, from the top of the view.
        func baseline(_ index: Int) -> CGFloat {
            let manager = view.document.layoutManager, glyph = manager.glyphIndexForCharacter(at: view.document.offset(ofSegment: index))
            return manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + manager.location(forGlyphAt: glyph).y
                + view.textView.textContainerOrigin.y - view.scroll.contentView.bounds.minY
        }

        var rows = entries(300, from: 100)
        view.show(snapshot(rows, hasOlder: true))
        spin()
        XCTAssertTrue((ChatTranscriptWindow.page...ChatTranscriptWindow.page + 1).contains(view.document.keys.count))
        XCTAssertEqual(asked, 0, "following a long chat asks for nothing")

        // Up near the top of the window: it is held and grows above the
        // reader, whose row stays where it was on screen.
        let clip = view.scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: 200))
        view.scroll.reflectScrolledClipView(clip)
        let manager = view.document.layoutManager
        func top() -> (id: String, y: CGFloat) {
            let glyph = manager.glyphIndex(for: NSPoint(x: 4, y: clip.bounds.minY - view.textView.textContainerOrigin.y + 1), in: view.document.container)
            let index = view.document.segment(at: manager.characterIndexForGlyph(at: glyph))!
            return (view.document.keys[index].id, baseline(index))
        }
        let before = top()
        XCTAssertTrue(wait { view.document.keys.count > ChatTranscriptWindow.page + 1 }, "the window grew ahead of the reader")
        spin()
        let after = top()
        XCTAssertEqual(after.id, before.id)
        XCTAssertEqual(after.y, before.y, accuracy: 0.5, "the row being read did not move")

        // Grown back towards the first row the remote holds, it asks the Mac
        // once, half a page ahead, and the quiet row waits at the top.
        for _ in 0..<80 where view.document.keys.first?.kind != .older {
            clip.scroll(to: NSPoint(x: 0, y: 0))
            view.scroll.reflectScrolledClipView(clip)
            spin()
        }
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(view.document.keys.first?.kind, .older)
        // The request ends with no page: the top row offers Try again.
        view.show(snapshot(rows, hasOlder: true, loading: true))
        view.show(snapshot(rows, hasOlder: true, loading: false))
        XCTAssertEqual(view.document.keys.first?.flags, ["failed"])
        spin()
        XCTAssertEqual(asked, 1, "after a failure only Try again asks")

        // The page lands: with the top row waiting for it, a chunk comes in
        // with it, and the first real row stays where it was on screen.
        func position(_ id: String) -> CGFloat? {
            guard let index = view.document.keys.firstIndex(where: { $0.id == id }) else { return nil }
            view.document.layout()
            return baseline(index)
        }
        let first = view.document.keys[1].id, reading = position(first)!
        rows = entries(100, from: 0) + rows
        view.show(snapshot(rows, hasOlder: true))
        XCTAssertNotEqual(view.document.keys.first?.kind, .older)
        XCTAssertEqual(position(first) ?? -1, reading, accuracy: 0.5)

        // Back at the end, the window is the latest page again.
        view.scrollToEnd()
        XCTAssertEqual(view.page.window, ChatTranscriptWindow())
        XCTAssertTrue((ChatTranscriptWindow.page...ChatTranscriptWindow.page + 1).contains(view.document.keys.count))
    }

    func testAShortChatAsksForThePageBeforeUntilTheViewIsFull() {
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        defer { window.close() }
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        var asked = 0
        view.onLoadOlder = { asked += 1 }
        view.show(snapshot(entries(2, from: 500), hasOlder: true))
        XCTAssertTrue(wait { asked == 1 })
        XCTAssertEqual(view.document.keys.first?.kind, .older)
        // Not again for the same first row.
        view.show(snapshot(entries(2, from: 500), hasOlder: true, loading: true))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(asked, 1)
        // A page arrives and the view is still not full: it asks for the next.
        view.show(snapshot(entries(4, from: 496), hasOlder: true))
        XCTAssertTrue(wait { asked == 2 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(asked, 2)
    }

    /// A question that still waits comes however old it is and stays the
    /// first row: a page that lands behind it has come all the same.
    func testAPageThatLandsBehindAnOpenQuestionHasCome() {
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        defer { window.close() }
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        var asked = 0
        view.onLoadOlder = { asked += 1 }
        let question = entries(1)
        view.show(snapshot(question + entries(2, from: 500), hasOlder: true, from: "h500"))
        XCTAssertTrue(wait { asked == 1 })
        view.show(snapshot(question + entries(2, from: 500), hasOlder: true, from: "h500", loading: true))
        view.show(snapshot(question + entries(4, from: 498), hasOlder: true, from: "h498"))
        XCTAssertEqual(view.document.keys.first?.flags, [], "the page came, though the first row is still the question")
        XCTAssertTrue(wait { asked == 2 }, "so the next one is asked for")
        // This one ends with nothing new.
        view.show(snapshot(question + entries(4, from: 498), hasOlder: true, from: "h498", loading: true))
        view.show(snapshot(question + entries(4, from: 498), hasOlder: true, from: "h498"))
        XCTAssertEqual(view.document.keys.first?.flags, ["failed"])
    }

    func testAJumpToARowOutsideTheWindowBringsTheRowsAroundIt() {
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        defer { window.close() }
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        view.show(snapshot(entries(400), hasOlder: false))
        XCTAssertFalse(view.document.keys.contains { $0.id == "h10" })
        XCTAssertTrue(view.reveal(entry: "h10"))
        XCTAssertTrue(view.document.keys.contains { $0.id == "h10" })
        XCTAssertNotEqual(view.page.window, ChatTranscriptWindow())
    }

    func testSwitchingFromALongChatToOpeningRebuildsWithoutMidEditLayoutManagerNotification() {
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        defer { window.close() }
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = view
        window.contentView?.wantsLayer = true
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        // Populate a tall chat containing a Markdown table and scrolled to the end,
        // with a selection past the 22-character opening placeholder.
        var rich = entries(40)
        rich.append(RemoteEntry(id: "tbl", role: "assistant",
                                text: "| Col A | Col B |\n| --- | --- |\n| one | two |\n| three | four |\n\n" + Fixtures.reply,
                                summary: "", detail: "", tool: "", memberName: "", isError: false))
        view.show(snapshot(rich, hasOlder: false))
        window.displayIfNeeded()
        XCTAssertGreaterThan(view.document.storage.length, 1000)
        XCTAssertGreaterThan(view.textView.frame.height, view.scroll.contentSize.height)
        view.textView.setSelectedRange(NSRange(location: view.document.storage.length - 40, length: 20))

        var sawEdit = false
        var layoutManagersDuringRebuild = -1
        var resizableDuringRebuild = true
        var editingFlagDuringRebuild = false
        let observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                                              object: view.document.storage, queue: nil) { _ in
            sawEdit = true
            layoutManagersDuringRebuild = view.document.storage.layoutManagers.count
            resizableDuringRebuild = view.textView.isVerticallyResizable
            editingFlagDuringRebuild = view.textView.isEditingStorage
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        var opening = TranscriptSnapshot(chat: RemoteChat(id: "other-chat", title: "Other", status: "Ready", busy: false, pendingApproval: false))
        opening.opening = true
        view.show(opening)
        window.displayIfNeeded()

        XCTAssertTrue(sawEdit)
        XCTAssertEqual(layoutManagersDuringRebuild, 0, "rebuild must detach the layout manager before replacing text")
        XCTAssertFalse(resizableDuringRebuild, "text view must not resize inside storage mutation")
        XCTAssertTrue(editingFlagDuringRebuild)
        XCTAssertEqual(view.document.storage.string, "Opening conversation…\n")
        XCTAssertEqual(view.document.storage.length, 22)
        XCTAssertEqual(view.textView.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertTrue(view.textView.isVerticallyResizable)
        XCTAssertFalse(view.textView.isEditingStorage)
        XCTAssertTrue(view.textView.textStorage === view.document.storage)
        XCTAssertTrue(view.textView.layoutManager === view.document.layoutManager)
        XCTAssertFalse(view.document.layoutManager.allowsNonContiguousLayout)
        XCTAssertEqual(view.textView.frame.height, view.scroll.contentSize.height, accuracy: 1)

        // Clearing to nil must also detach, reset selection, and settle cleanly.
        view.show(nil)
        window.displayIfNeeded()
        XCTAssertEqual(view.document.storage.length, 0)
        XCTAssertTrue(view.textView.isVerticallyResizable)
        XCTAssertFalse(view.textView.isEditingStorage)
    }

    func testIncrementalShrinkGuardsAgainstMidEditResizeAndLayout() {
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        defer { window.close() }
        let view = TranscriptView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = view
        window.contentView?.wantsLayer = true
        view.layoutSubtreeIfNeeded()

        let long = entries(80)
        view.show(snapshot(long, hasOlder: false))
        window.displayIfNeeded()
        let tallHeight = view.textView.frame.height
        XCTAssertGreaterThan(tallHeight, view.scroll.contentSize.height)

        // Even if TextKit attempts to recalculate container usage mid-edit, the
        // text view must not resize or force layout until the edit finishes.
        var sawEdit = false
        var heightDuringEdit: CGFloat = 0
        var resizableDuringEdit = true
        var editingDuringEdit = false
        let observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                                              object: view.document.storage, queue: nil) { _ in
            sawEdit = true
            heightDuringEdit = view.textView.frame.height
            resizableDuringEdit = view.textView.isVerticallyResizable
            editingDuringEdit = view.textView.isEditingStorage
            // Simulating AppKit's layer-geometry setNeedsDisplay(true) mid-edit must stay safe.
            view.textView.setNeedsDisplay(view.textView.bounds, avoidAdditionalLayout: false)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        view.show(snapshot(Array(long.prefix(1)), hasOlder: false))
        window.displayIfNeeded()

        XCTAssertTrue(sawEdit)
        XCTAssertEqual(heightDuringEdit, tallHeight, accuracy: 0.5)
        XCTAssertFalse(resizableDuringEdit)
        XCTAssertTrue(editingDuringEdit)
        XCTAssertTrue(view.textView.isVerticallyResizable)
        XCTAssertFalse(view.textView.isEditingStorage)
        XCTAssertEqual(view.textView.frame.height, view.scroll.contentSize.height, accuracy: 1)
    }
}
