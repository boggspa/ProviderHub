"""Exercise manual scroll priority and deferred follow on a real AppKit viewport."""
from pathlib import Path
import platform
import re
import subprocess
import tempfile
import unittest


CASES = r'''
import AppKit
import SwiftUI

struct Content: View {
    let follow: ChatTranscriptFollow
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(0..<80, id: \.self) { value in Text("Recorded row \(value)").frame(height: 28) }
            }.frame(maxWidth: .infinity).background(ChatTranscriptScrollObserver(follow: follow))
        }
    }
}

@main struct Cases {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }
        func settle(_ seconds: Double = 0.08) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        let follow = ChatTranscriptFollow()
        var actions = 0
        for _ in 0..<500 { follow.request { actions += 1 } }
        check(actions == 0, "follow ran synchronously inside the update transaction")
        settle()
        check(actions == 1, "stream burst scheduled multiple scrolls")
        follow.request { actions += 1 }
        follow.beginInteraction()
        settle()
        check(actions == 1 && !follow.followsLatest, "gesture did not cancel queued follow")
        follow.endInteraction(atBottom: false)
        for _ in 0..<100 { follow.request { actions += 1 } }
        settle()
        check(actions == 1, "scrolling slightly up lost the user's reading position")
        follow.resume(); follow.request { actions += 1 }
        settle()
        check(actions == 2, "Latest did not resume follow")
        follow.beginInteraction(); follow.endInteraction(atBottom: true)
        follow.request { actions += 1 }; settle()
        check(actions == 3, "manual return to bottom did not resume follow")
        follow.request { actions += 1 }; follow.cancel(); settle()
        check(actions == 3, "disappearing view retained a queued scroll")

        follow.request { actions += 1 }
        let host = NSHostingView(rootView: Content(follow: follow))
        let window = NSWindow(contentRect: NSRect(x:0,y:0,width:520,height:400), styleMask:[.titled], backing:.buffered, defer:false)
        window.contentView = host; window.setFrameOrigin(NSPoint(x:-20000,y:-20000)); window.orderFrontRegardless()
        settle(); host.layoutSubtreeIfNeeded(); settle()
        // A hosting view's first layout can outlast a short settle on a busy machine.
        let attached = Date().addingTimeInterval(5)
        while follow.probe == nil, Date() < attached { settle() }
        check(follow.probe != nil, "native viewport did not attach")
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        guard let scroll = find(host), let document = scroll.documentView else { fatalError("native viewport missing") }
        let clip = scroll.contentView
        check(abs(document.bounds.maxY - scroll.documentVisibleRect.maxY) <= 1, "first viewport did not follow the latest row")
        let fallbackActions = actions
        let other = NSScrollView()
        NotificationCenter.default.post(name:NSScrollView.willStartLiveScrollNotification,object:other)
        check(follow.followsLatest, "another pane disabled this pane's follow")
        follow.request { actions += 1 }
        NotificationCenter.default.post(name:NSScrollView.willStartLiveScrollNotification,object:scroll)
        check(!follow.followsLatest, "probe did not attach to the transcript viewport")
        clip.scroll(to: NSPoint(x:0,y:document.bounds.maxY-clip.bounds.height-50)); scroll.reflectScrolledClipView(clip)
        NotificationCenter.default.post(name:NSScrollView.didEndLiveScrollNotification,object:scroll)
        settle()
        check(actions == fallbackActions && !follow.followsLatest, "near-bottom reading was mistaken for follow mode")
        NotificationCenter.default.post(name:NSScrollView.willStartLiveScrollNotification,object:scroll)
        clip.scroll(to: NSPoint(x:0,y:document.bounds.maxY-clip.bounds.height)); scroll.reflectScrolledClipView(clip)
        NotificationCenter.default.post(name:NSScrollView.didEndLiveScrollNotification,object:scroll)
        check(follow.followsLatest, "scrolling all the way down did not restore follow")
        follow.request { actions += 1 }
        window.contentView = NSView()
        settle()
        check(actions == fallbackActions, "detached viewport retained an automatic scroll")
        window.orderOut(nil)
        print("TRANSCRIPT_SCROLL_PRIORITY_OK")
    }
}
'''


# History paging on the real viewport: rows the window gains above, or loses,
# never move the row being read, nor do rows growing below it or a header
# drawn above where it belongs; the reader's own scroll is never undone; and
# the window grows ahead four screens while the reader is still, two while
# they scroll.
HISTORY_CASES = r'''
import AppKit
import SwiftUI

@MainActor final class Rows: ObservableObject {
    @Published var ids: [Int] = Array(100..<160)
    @Published var tall: Int?
    @Published var borrowed: Int?
    @Published var canGrow = false
    @Published var below = false
    @Published var viewport: CGFloat?
    var grew = 0
}

struct Window: View {
    @ObservedObject var rows: Rows
    let follow: ChatTranscriptFollow
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(rows.ids, id: \.self) { id in
                    Text("Row \(id)").frame(maxWidth: .infinity, alignment: .leading).frame(height: id == rows.tall ? 140 : 40)
                        .background(alignment: .top) { ChatTranscriptRowMark(follow: follow, holds: id != rows.borrowed).frame(height: 0) }
                }
            }
            .background(ChatTranscriptScrollObserver(follow: follow,
                earlier: rows.canGrow ? { rows.grew += 1; rows.ids = Array(rows.ids[0] - 10 ..< rows.ids[0]) + rows.ids } : nil,
                later: rows.below ? {} : nil))
        }
        .frame(height: rows.viewport)
    }
}

@main struct Cases {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }
        func settle(_ seconds: Double = 0.15) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { RunLoop.main.run(until: deadline) }
        }
        let follow = ChatTranscriptFollow()
        let rows = Rows()
        let host = NSHostingView(rootView: Window(rows: rows, follow: follow))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host; window.setFrameOrigin(NSPoint(x: -20000, y: -20000)); window.orderFrontRegardless()
        settle(); host.layoutSubtreeIfNeeded(); settle()
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        guard let scroll = find(host), let document = scroll.documentView else { fatalError("native viewport missing") }
        let clip = scroll.contentView
        func scrollTo(_ y: CGFloat) { clip.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(clip) }
        func at(_ y: CGFloat) -> Bool { abs(clip.bounds.minY - y) < 0.5 }
        // On a busy machine an update or a run of growth steps can outlast a
        // fixed wait: wait for what is expected, ten seconds at most.
        func waitFor(_ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(10)
            while !condition(), Date() < deadline { settle(0.02) }
            settle()
        }
        // Until SwiftUI has laid out a change to the rows: the document's height changes.
        func applied(_ change: () -> Void) {
            let height = document.bounds.height
            change()
            waitFor { abs(document.bounds.height - height) > 0.5 }
        }
        // A member's local disclosure and the activity strip can both resize
        // between transcript events. The bottom must be correct as soon as
        // the new geometry has laid out, including on repeated grow/shrink.
        func bottomGap() -> CGFloat { document.bounds.maxY - scroll.documentVisibleRect.maxY }
        scrollTo(document.bounds.height - clip.bounds.height)
        var worstGap: CGFloat = 0
        for member in 0..<12 {
            rows.viewport = member.isMultiple(of: 2) ? 320 : 360
            rows.tall = member.isMultiple(of: 2) ? 100 + member : nil
            host.layoutSubtreeIfNeeded()
            settle(0.02)
            worstGap = max(worstGap, abs(bottomGap()))
        }
        check(worstGap <= 1, "Following drifted \(worstGap) pt during concurrent row and viewport changes")
        rows.tall = nil; rows.viewport = nil; settle()
        follow.pause()

        // Row 110 at the viewport's top; twenty rows (800 pt) arrive above it.
        scrollTo(400); settle()
        applied { rows.ids = Array(80..<100) + rows.ids }
        check(at(1200), "rows gained above moved the reading position (\(clip.bounds.minY))")

        // A team section refolds and removes the row at the top. The next
        // visible row retains its screen position while its neighbour leaves.
        applied { rows.ids.removeAll { $0 == 110 } }
        check(at(1160), "removing the anchor shifted the next visible row (\(clip.bounds.minY))")
        applied { rows.ids.insert(110, at: rows.ids.firstIndex(of: 111)!) }
        scrollTo(1200); settle()

        // Ten more above (400 pt) while the last row grows by 100 pt below.
        applied { rows.tall = rows.ids.last; rows.ids = Array(70..<80) + rows.ids }
        check(at(1600), "a row growing below counted as rows above (\(clip.bounds.minY))")

        // Rows let go of above move it back up by as much.
        applied { rows.ids = Array(rows.ids.dropFirst(5)) }
        check(at(1400), "rows lost above moved the reading position (\(clip.bounds.minY))")

        // The reader's own scroll is never undone by the next layout.
        scrollTo(1300); settle()
        applied { rows.tall = nil }
        check(at(1300), "a layout pass undid the reader's scroll (\(clip.bounds.minY))")

        // At the very end, rows let go of above shrink the document: AppKit
        // keeps the viewport inside it before the rows move up, and the row
        // being read still keeps its place.
        let end = document.bounds.height - clip.bounds.height
        scrollTo(end); settle()
        applied { rows.ids = Array(rows.ids.dropFirst(10)) }
        check(at(end - 400), "rows lost above at the end moved the reading position (\(clip.bounds.minY), not \(end - 400))")

        // A header drawn above where it belongs is not the row held: rows
        // that land between it and the rest leave the next row in place.
        scrollTo(0); rows.borrowed = rows.ids[0]
        waitFor { follow.rowMarks.allObjects.contains { !$0.holds } }
        applied { rows.ids = [rows.ids[0]] + Array(1000..<1005) + Array(rows.ids.dropFirst()) }
        check(at(200), "rows arriving under a borrowed header moved the row being read (\(clip.bounds.minY))")

        // Still, the window grows until four screens (1,600 pt) are laid out above.
        rows.borrowed = nil; rows.canGrow = true
        waitFor { clip.bounds.minY >= 1600 }
        check(rows.grew > 0 && clip.bounds.minY >= 1600, "a still reader near the top got no rows ahead (\(rows.grew), \(clip.bounds.minY))")
        // Scrolling, only once two screens (800 pt) are left.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        let grew = rows.grew
        scrollTo(1000); settle()
        check(rows.grew == grew, "a moving reader grew the window three screens from its top")
        scrollTo(600)
        waitFor { rows.grew > grew && clip.bounds.minY >= 800 }
        check(rows.grew > grew && clip.bounds.minY >= 800, "a moving reader two screens from the top got no rows")
        // Still again: it fills up to four screens ahead.
        let moving = rows.grew
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        waitFor { rows.grew > moving && clip.bounds.minY >= 1600 }
        check(rows.grew > moving && clip.bounds.minY >= 1600, "stopping did not lay out the rows ahead (\(clip.bounds.minY))")

        // A window that can grow below ends above the latest rows.
        rows.below = true
        waitFor { follow.holdsAboveLatest }
        check(follow.holdsAboveLatest, "a window with rows below it claimed to reach the latest")
        rows.below = false
        waitFor { !follow.holdsAboveLatest }
        check(!follow.holdsAboveLatest, "a window that runs to the latest still held above it")
        window.orderOut(nil)
        print("TRANSCRIPT_HISTORY_OK")
    }
}
'''


@unittest.skipUnless(platform.system() == "Darwin", "requires native AppKit scrolling")
class TranscriptScrollTests(unittest.TestCase):
    def test_interleaved_replies_keep_all_live_text_and_headers(self):
        source = Path(__file__).parent
        transcript = (source / 'ChatTranscript.swift').read_text()
        cache = transcript[transcript.index('@MainActor\nprivate final class ChatTranscriptOutlineCache'):
                           transcript.index('/// Session-local disclosure choices')]
        cases = r'''
import SwiftUI
struct ChatEntry: ChatTranscriptItem {
    var id: String; var kind = "assistant"; var text = "reply"; var route = "model"
    var tool: String?; var summary: String?; var detail: String?; var memberID: String?; var memberName: String?
    var agentID: String?; var agentIDs: [String]?; var reactions: [String]?
}
''' + cache + r'''
@main struct Cases {
    @MainActor static func main() {
        typealias Segment = ChatTranscriptSegment<ChatEntry>
        let cache = ChatTranscriptOutlineCache()
        var entries = (0..<120).map { ChatEntry(id: String($0), memberID: "m\($0 % 2)") }
        let live: Set<String> = ["3", "118", "119"]
        func render(_ version: UInt64, _ delta: String?) -> [Segment] {
            cache.resolve(chatID: "pane", entries: entries, version: version, busy: true,
                          live: live, deltaEntryID: delta, deltaVersion: version).segments
        }
        let initial = render(1, nil)
        entries[3].text += " early"
        entries[119].text += " late"
        let refreshed = render(3, "119")
        let rows = Segment.visibleTail(refreshed, limit: 3, liveEntryIDs: live)
        precondition(rows.map(\.id) == ["speaker-3", "3", "speaker-118", "118", "speaker-119", "119"])
        func texts(_ rows: [Segment]) -> [String] {
            rows.compactMap { if case .entry(let item) = $0.content { return item.text }; return nil }
        }
        precondition(texts(rows) == ["reply early", "reply", "reply late"])
        entries[118].text += " next"
        precondition(texts(render(4, "118"))[118] == "reply next")
        precondition(texts(initial)[3] == "reply" && texts(refreshed)[118] == "reply")
        let tools = (0..<4).map { ChatEntry(id: "t\($0)", kind: "tool", tool: "read_file", memberID: "m") }
        let folded = Segment.outline(tools + entries, open: true) { _ in true }
        let page = Segment.visibleTail(folded, limit: 1, liveEntryIDs: ["t0", "t2", "119", "hidden"])
        precondition(page.map(\.id) == ["speaker-t0", "fold-t0", "speaker-119", "119"])
    }
}
'''
        with tempfile.TemporaryDirectory() as directory:
            test = Path(directory) / 'Cases.swift'
            test.write_text(cases)
            executable = test.with_suffix('')
            subprocess.run(['xcrun', 'swiftc', '-parse-as-library', str(source / 'ChatTranscriptLayout.swift'),
                            str(test), '-o', str(executable)], check=True, timeout=120)
            subprocess.run([str(executable)], check=True, timeout=20)

    def test_manual_scrolling_cancels_coalesced_follow_and_preserves_reading(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Cases.swift"
            source.write_text(CASES)
            executable = root / "scroll-test"
            built = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0",
                str(Path(__file__).with_name("ChatTranscriptScroll.swift")), str(source),
                "-framework", "AppKit", "-framework", "SwiftUI", "-o", str(executable)],
                capture_output=True, text=True, timeout=90)
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
            ran = subprocess.run([str(executable)], capture_output=True, text=True, timeout=20)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("TRANSCRIPT_SCROLL_PRIORITY_OK", ran.stdout)

    def test_history_paging_holds_the_row_being_read(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Cases.swift"
            source.write_text(HISTORY_CASES)
            executable = root / "history-test"
            built = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0",
                str(Path(__file__).with_name("ChatTranscriptScroll.swift")), str(source),
                "-framework", "AppKit", "-framework", "SwiftUI", "-o", str(executable)],
                capture_output=True, text=True, timeout=120)
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
            ran = subprocess.run([str(executable)], capture_output=True, text=True, timeout=60)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("TRANSCRIPT_HISTORY_OK", ran.stdout)


class TranscriptStackTests(unittest.TestCase):
    """A lazy transcript stack only estimates rows it has not drawn. When a
    Team section above the viewport shrinks or leaves the paged tail, the
    viewport lands past the rows it drew and stays blank until the reader
    scrolls; a follow aimed at the estimated end also stops short of it."""

    ROOT = Path(__file__).resolve().parent.parent

    def section(self, path, start, end):
        text = (self.ROOT / path).read_text()
        return text.split(start, 1)[1].split(end, 1)[0]

    def test_mac_transcript_is_an_eager_paged_stack(self):
        transcript = self.section("Source/ChatTranscript.swift", "struct ChatTranscript: View", "private struct ErrorRow")
        self.assertFalse("LazyVStack" in transcript, "the Chat transcript went lazy again")
        self.assertIn("return VStack(alignment: .leading, spacing: 0)", transcript)
        # A Panel lane's card counts as live while one of its rows is, so it
        # pages like them, and so does a Fleet holding such a card.
        self.assertIn("let liveCards = ChatPanelLanes.liveCards(model.entries, live: liveEntryIDs)", transcript)
        self.assertIn("let shown = window.visible(segments, liveEntryIDs: liveEntryIDs.union(liveCards)\n"
                      "            .union(ChatTranscriptFleets.holding(liveCards, in: segments)))", transcript)
        # Paged-in history goes again once the reader is back at the latest,
        # and the window a far-back jump opened closes with it; away from the
        # latest the window holds still.
        self.assertIn(".onChange(of: follow.followsLatest) { _, follows in window = follows ? ChatTranscriptWindow() : window.held(in: outline()) }", transcript)
        # History pages in as the reader nears it: no buttons.
        for button in ["Load earlier messages", "Load later messages"]:
            self.assertNotIn(button, transcript)
        self.assertIn(".background(ChatTranscriptScrollObserver(follow: follow, earlier: earlier, later: later))", transcript)
        # Every row marks its top for the reader's position, except one drawn
        # above where it belongs.
        self.assertIn("ChatTranscriptRowMark(follow: follow, holds: !shown.borrowed.contains(segment.id))", transcript)

    def test_mac_rows_redraw_only_when_what_they_show_changes(self):
        transcript = self.section("Source/ChatTranscript.swift", "struct ChatTranscript: View", "private struct ErrorRow")
        # Every kind of row but the speaker header, which holds only values:
        # entries, folds, turn changes, a Panel lane's card and a Fleet.
        self.assertEqual(transcript.count("ChatTranscriptRowBox(key: rowKey("), 5)
        self.assertEqual(transcript.count("}.equatable()"), 5)
        # A Fleet's box also redraws when a member's state, the shown member
        # or its disclosure changes, as a lane card's does, and when its wave
        # or the wave before it changes (docs/chat-fleet.md).
        self.assertIn('lane: fleetSignature(entry) + "\\u{1F}wave\\(wave?.number ?? 1)" + (wave?.previous ?? ""))) {', transcript)

    def test_row_key_compares_every_field_an_entry_has(self):
        """ChatEntry is not Equatable, so the row key compares its fields by
        hand. A field added to the entry and left out there would leave its
        rows stale until something else about them changed."""
        model = (self.ROOT / "Source/ChatModel.swift").read_text()
        key = self.section("Source/ChatTranscript.swift", "private struct ChatTranscriptRowKey: Equatable {", "\nprivate struct ErrorRow")
        for name in ["ChatEntry", "ChatAttachment", "ChatReaction", "ChatQuestionRecord"]:
            fields = stored_fields(model, name)
            self.assertTrue(len(fields) >= 4, name)
            for field in fields:
                self.assertTrue(f"a.{field} == b.{field}" in key or f"same(a.{field}, b.{field})" in key
                                or (field == "questions" and "a.questions.count == b.questions.count" in key),
                                f"{name}.{field} is not compared by the transcript's row key")

    def test_companion_transcript_is_an_eager_paged_stack_that_follows_by_intent(self):
        transcript = self.section("Packages/ProviderHubRemote/Sources/ProviderHubRemote/CompanionTranscript.swift",
                                  "struct CompanionTranscript: View", "/// A chat with no turns yet")
        self.assertFalse("LazyVStack" in transcript, "the companion transcript went lazy again")
        self.assertIn("VStack(alignment: .leading, spacing: 0)", transcript)
        # A Panel lane's card holds its live rows, so it pages as they would,
        # and so does a Fleet holding such a card.
        outline = (self.ROOT / "Packages/ProviderHubRemoteCore/Sources/ProviderHubRemoteCore/CompanionOutline.swift").read_text()
        self.assertIn("let cards = ChatTranscriptLanes.liveCards(items, live: live)", outline)
        self.assertIn("window.visible(segments, liveEntryIDs: live.union(cards).union(ChatTranscriptFleets.holding(cards, in: segments)))", outline)
        # One outline per update; rows never rebuild it.
        self.assertEqual(transcript.count("CompanionOutline(entries, "), 1)
        self.assertNotIn("outline(live: live)", transcript)
        # In an eager stack the end spacer appears once and never disappears,
        # so following cannot be inferred from it; the viewport is observed.
        self.assertFalse(".onDisappear { followsLatest = false }" in transcript, "following is inferred from the end spacer again")
        self.assertIn(".background(CompanionScrollProbe(following: followsLatest, marks: marks, earlier: earlier(outlined.segments, hasEarlier: outlined.hasEarlier),", transcript)
        self.assertIn("placed($0, proxy: proxy, atLatest: !outlined.hasLater)", transcript)
        phone = (self.ROOT / "Packages/ProviderHubRemote/Sources/ProviderHubRemote/CompanionTranscript.swift").read_text()
        self.assertIn("holds = !outline.borrowed.contains(segment.id)", phone)
        self.assertIn("CompanionRowMark(marks: marks, holds: holds)", phone)

    def test_companion_history_pages_in_without_a_button(self):
        transcript = self.section("Packages/ProviderHubRemote/Sources/ProviderHubRemote/CompanionTranscript.swift",
                                  "struct CompanionTranscript: View", "/// A chat with no turns yet")
        self.assertNotIn("Load earlier messages", transcript)
        # Back at the latest the window is the latest page again; away from it, it holds.
        self.assertIn("window = ChatTranscriptWindow()", transcript)
        self.assertIn("} else { window = window.held(in: outline(live: liveEntryIDs)) }", transcript)
        # The Mac's page is asked for once, before the phone's rows run out,
        # and the top row waits for it, says why it cannot, or offers a retry.
        self.assertIn("if fetches, (grown ?? window).range(in: segments).lowerBound <= Self.prefetch { askOlder() }", transcript)
        self.assertIn("if hasOlder && !outlined.hasEarlier { olderRow }", transcript)
        # Rows too few to scroll cannot be scrolled up: while following, the
        # page is asked for until the screen is full.
        self.assertIn("guard window.start != .tail else { return fetches && !hasEarlier ? { askOlder() } : nil }", transcript)
        phone = (self.ROOT / "Packages/ProviderHubRemote/Sources/ProviderHubRemote/CompanionTranscript.swift").read_text()
        self.assertIn("guard !following || scroll.contentSize.height <= viewport else { return }", phone)
        for text in ["Earlier messages load when your Mac is connected.", "Earlier messages did not load.", "Button(\"Try Again\") { askOlder() }",
                     "ProgressView().controlSize(.small).accessibilityLabel(\"Loading earlier messages\")"]:
            self.assertIn(text, transcript)
        self.assertIn("if !loading, hasOlder, let requestedBefore, entries.first?.id == requestedBefore { olderFailed = true }", transcript)
        # The ack comes before the page: loading lasts until the rows land.
        compose = (self.ROOT / "Packages/ProviderHubRemote/Sources/ProviderHubRemote/CompanionCompose.swift").read_text()
        self.assertIn("while isConnected, store.hasOlder, store.visibleEntries.first?.id == first.id, Date() < deadline {", compose)

    def test_both_probes_hold_the_row_being_read_and_grow_ahead(self):
        mac = (self.ROOT / "Source/ChatTranscriptScroll.swift").read_text()
        phone = (self.ROOT / "Packages/ProviderHubRemote/Sources/ProviderHubRemote/CompanionTranscript.swift").read_text()
        for source in [mac, phone]:
            self.assertIn("static let stillReach: CGFloat = 4", source)
            self.assertIn("static let movingReach: CGFloat = 2", source)
            # Measured from the row and where it sits in the content, so the
            # reader's own scrolling never counts.
            self.assertIn("let moved = spot.row.convert(spot.row.bounds, to: ", source)
            self.assertIn("where mark.holds && mark.window != nil", source)
        # From where the viewport was, not where AppKit left it while the document changed.
        self.assertIn("let target = spot.clip + moved", mac)
        self.assertIn("clip.scroll(to: NSPoint(x: clip.bounds.minX, y: target))", mac)
        self.assertIn("scroll.contentOffset.y += moved", phone)
        # Same pass: the probes hold from their own layout, after SwiftUI has placed the rows.
        self.assertIn("super.layout()\n            hold()\n            reach()", mac)
        self.assertIn("super.layoutSubviews()\n            hold()", phone)


def stored_fields(source, name):
    """The stored properties of `struct <name>`, skipping computed ones and nested types."""
    start = source.index(f"struct {name}: ")
    opened = source.index("{", start) + 1
    depth, index = 1, opened
    while depth:
        depth += {"{": 1, "}": -1}.get(source[index], 0)
        index += 1
    fields, depth = [], 0
    for line in source[opened:index - 1].splitlines():
        text = line.strip()
        if depth == 0 and not text.startswith(("//", "struct ", "enum ", "init", "func ", "private ", "static ")):
            for part in text.split(";"):
                match = re.match(r"\s*var (\w+)\s*(?::\s*[^={]+)?\s*(=|\{|$)", part)
                if match and match.group(2) != "{":
                    fields.append(match.group(1))
        depth += line.count("{") - line.count("}")
    return fields


if __name__ == "__main__": unittest.main()
