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
        XCTAssertTrue(solo.contains("Running"), solo)
        XCTAssertTrue(solo.contains("grep -n sun BF2-Rework/tools/import_kamino.py"), solo)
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

    func testEarlierHistoryHasALinkThatSaysWhenItIsLoading() {
        let model = model("chat")
        XCTAssertEqual(keys(model).first?.kind, .older)
        model.loadOlder()
        XCTAssertTrue(model.historyLoading)
        XCTAssertEqual(keys(model).first?.flags, ["loading"])
    }
}
