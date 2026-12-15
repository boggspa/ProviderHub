import SwiftUI
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// The companion transcript's block grammar. Each case checks what lands in
/// every cell and code body, not only that a table or fence was found.
final class MarkdownTests: XCTestCase {
    private let ordered = CompanionMarkdown.orderedWidth, bullet = CompanionMarkdown.bulletWidth

    func testEscapedPipesStayInsideTheirCell() {
        XCTAssertEqual(CompanionMarkdown.blocks("| Pattern | Meaning |\n| --- | --- |\n| a\\|b | Either a or b |"),
                       [.table(["Pattern", "Meaning"], [["a|b", "Either a or b"]], [.leading, .leading])])
        XCTAssertEqual(CompanionMarkdown.blocks("| a\\|b | Kind |\n| --- | --- |\n| x | y |"),
                       [.table(["a|b", "Kind"], [["x", "y"]], [.leading, .leading])])
        XCTAssertEqual(CompanionMarkdown.blocks("| Code | Note |\n| --- | --- |\n| `x\\|y` | escaped |\n| `p|q` | spanned |"),
                       [.table(["Code", "Note"], [["`x|y`", "escaped"], ["`p|q`", "spanned"]], [.leading, .leading])])
        XCTAssertEqual(CompanionMarkdown.blocks("| A | B |\n| --- | --- |\n| ``a ` b | c`` | \\| |"),
                       [.table(["A", "B"], [["``a ` b | c``", "|"]], [.leading, .leading])])
    }

    func testARowWiderThanTheHeaderKeepsItsText() {
        XCTAssertEqual(CompanionMarkdown.blocks("| A | B |\n| --- | --- |\n| 1 | 2 |\n| 3 | x | y |"),
                       [.table(["A", "B"], [["1", "2"]], [.leading, .leading]), .paragraph("| 3 | x | y |")])
        XCTAssertEqual(CompanionMarkdown.blocks("| A | B |\n| --- | --- |\n| value |"),
                       [.table(["A", "B"], [["value", ""]], [.leading, .leading])])
    }

    func testDelimiterColonsSetEachColumnsAlignment() {
        XCTAssertEqual(CompanionMarkdown.blocks("| Object | Before | After | Note |\n| :--- | ---: | :---: | --- |\n| Platforms | 412 | 412 | ok |"),
                       [.table(["Object", "Before", "After", "Note"], [["Platforms", "412", "412", "ok"]], [.leading, .trailing, .center, .leading])])
        // A delimiter cell needs three dashes; with fewer the lines are prose.
        let short = "| A | B |\n| :-- | -- |\n| 1 | 2 |"
        XCTAssertEqual(CompanionMarkdown.blocks(short), [.paragraph(short)])
    }

    func testOnlyAMatchingFenceClosesACodeBlock() {
        XCTAssertEqual(CompanionMarkdown.blocks("~~~~text\nalpha\n~~~ beta\ngamma\n~~~~\nAfter fence."),
                       [.code("text", "alpha\n~~~ beta\ngamma"), .paragraph("After fence.")])
        XCTAssertEqual(CompanionMarkdown.blocks("```swift\nlet a = 1\n``` not a close\n~~~\nlet b = 2\n```\nDone."),
                       [.code("swift", "let a = 1\n``` not a close\n~~~\nlet b = 2"), .paragraph("Done.")])
        XCTAssertEqual(CompanionMarkdown.blocks("```x```"), [.paragraph("```x```")])
        XCTAssertEqual(CompanionMarkdown.blocks("```sh\r\necho hi\r\n```\r\nok"), [.code("sh", "echo hi"), .paragraph("ok")])
    }

    func testAnUnfinishedFenceKeepsItsBodyWhileStreaming() {
        XCTAssertEqual(CompanionMarkdown.blocks("Intro\n\n```python\nprint(1)\n"),
                       [.paragraph("Intro"), .code("python", "print(1)")])
        XCTAssertEqual(CompanionMarkdown.blocks("Intro\n\n```python\nprint(1)\nprint(2)"),
                       [.paragraph("Intro"), .code("python", "print(1)\nprint(2)")])
    }

    /// While a reply streams, its last line is still being written: it cannot
    /// open a code block or join a table until its newline arrives.
    func testAStreamingReplyKeepsUnfinishedMarkdownReadable() {
        XCTAssertEqual(CompanionMarkdown.blocks("Intro\n\n```swi", streaming: true), [.paragraph("Intro"), .paragraph("```swi")])
        XCTAssertEqual(CompanionMarkdown.blocks("Intro\n\n```swi"), [.paragraph("Intro"), .code("swi", "")])
        // A closing fence that is only half typed is not shown as code.
        XCTAssertEqual(CompanionMarkdown.blocks("```swift\nlet a = 1\n``", streaming: true), [.code("swift", "let a = 1")])
        XCTAssertEqual(CompanionMarkdown.blocks("```swift\nlet a = 1\n``"), [.code("swift", "let a = 1\n``")])
        let head = "| A | B |\n| --- | ---: |"
        XCTAssertEqual(CompanionMarkdown.blocks(head, streaming: true), [.paragraph(head)])
        XCTAssertEqual(CompanionMarkdown.blocks(head + "\n| 1 | 2 |\n| 3", streaming: true),
                       [.table(["A", "B"], [["1", "2"]], [.leading, .trailing]), .paragraph("| 3")])
        XCTAssertEqual(CompanionMarkdown.blocks(head + "\n| 1 | 2 |\n| 3"),
                       [.table(["A", "B"], [["1", "2"], ["3", ""]], [.leading, .trailing])])
    }

    /// Markers and columns as the Mac's ChatMarkdownBlocks gives them: the
    /// author's numbers kept, a bullet at the top and a dash once nested, and
    /// each level hanging from the text of the one above.
    func testListsKeepTheirMarkersAndNestUnderTheTextAbove() {
        XCTAssertEqual(CompanionMarkdown.blocks("1. One\n2. Two\n   - Nested\n     continues\n10) Ten\n\n- Bullet\n  * Dash\n+ Plus"), [
            .item("1.", 0, ordered, "One"), .item("2.", 0, ordered, "Two"),
            .item("•", ordered, ordered + bullet, "Nested\ncontinues"),
            .item("10)", 0, ordered, "Ten"),
            .item("•", 0, bullet, "Bullet"), .item("–", bullet, bullet + bullet, "Dash"), .item("•", 0, bullet, "Plus")])
        // A marker needs its space, and a tab counts to the next four.
        XCTAssertEqual(CompanionMarkdown.blocks("1.One\n-two"), [.paragraph("1.One\n-two")])
        XCTAssertEqual(CompanionMarkdown.blocks("- a\n\t- b"), [.item("•", 0, bullet, "a"), .item("–", bullet, bullet + bullet, "b")])
    }

    func testAParagraphUnderAnItemHangsFromItsTextAndAnUnindentedOneClosesTheList() {
        XCTAssertEqual(CompanionMarkdown.blocks("1. One\n\n   More on one.\n\n2. Two\nBack at the margin.\n  Not under a list."), [
            .item("1.", 0, ordered, "One"), .continuation(ordered, "More on one."), .item("2.", 0, ordered, "Two"),
            .paragraph("Back at the margin.\n  Not under a list.")])
    }

    func testHeadingsQuotesAndRules() {
        XCTAssertEqual(CompanionMarkdown.blocks("## What I found ##\n> The sun is read\n>from the sky file.\n\n---\n   ### Indented\n#NotAHeading\n####### seven\n* * *\n#"), [
            .heading(2, "What I found"), .quote("The sun is read\nfrom the sky file."), .rule, .heading(3, "Indented"),
            .paragraph("#NotAHeading\n####### seven"), .rule])
        // Four spaces is not a heading, and a rule is three of one mark.
        XCTAssertEqual(CompanionMarkdown.blocks("    # code\n--\n-*-"), [.paragraph("# code\n--\n-*-")])
    }

    func testDiffLinesFollowTheSharedHighlighter() {
        XCTAssertEqual(CompanionCode.diffLines("--- a/x\n+++ b/x\n@@ -1 +1,2 @@\n-old\n+new\n+more\n context\n"),
                       [nil, nil, nil, .removed, .added, .added, nil, nil])
        XCTAssertEqual(CompanionCode.diffLines("+a\r\n-b"), [.added, .removed])
        XCTAssertTrue(CompanionCode.isDiff("Patch"))
        XCTAssertFalse(CompanionCode.isDiff("swift"))
    }

    func testCodeIsPaintedPerCodeLanguageAndAppearanceAndKeepsItsCharacters() {
        let code = "let a = \"x\" // note 🎨\nreturn a"
        let dark = CompanionCode.painted(code, language: "swift", dark: true)
        XCTAssertEqual(String(dark.characters), code)
        let coloured = dark.runs.filter { $0.foregroundColor != nil }.map { String(dark[$0.range].characters) }
        XCTAssertEqual(coloured, ["let", "\"x\"", "// note 🎨", "return"])
        XCTAssertEqual(CompanionCode.painted(code, language: "swift", dark: true), dark)
        XCTAssertNotEqual(CompanionCode.painted(code, language: "swift", dark: false), dark)
        XCTAssertFalse(CompanionCode.painted(code, language: "", dark: true).runs.contains { $0.foregroundColor != nil },
                       "a block with no language it knows stays plain")
    }

    func testLongCodeBlocksFoldAtTwentyLinesWithMatchingCounts() {
        let twenty = (1...20).map { "line \($0)" }.joined(separator: "\n")
        let twentyTwo = (1...22).map { "line \($0)" }.joined(separator: "\n")
        let twentyThree = (1...23).map { "line \($0)" }.joined(separator: "\n")
        let forty = (1...40).map { "line \($0)" }.joined(separator: "\n")

        XCTAssertNil(CompanionCode.preview(""))
        XCTAssertNil(CompanionCode.preview(twenty))
        XCTAssertNil(CompanionCode.preview(twentyTwo))

        let threshold = CompanionCode.preview(twentyThree)
        XCTAssertEqual(threshold?.text, twenty)
        XCTAssertEqual(threshold?.totalLines, 23)
        XCTAssertEqual(threshold?.hiddenLines, 3)
        XCTAssertEqual(threshold?.expandLabel, "Show 3 more lines")

        let long = CompanionCode.preview(forty)
        XCTAssertEqual(long?.text, twenty)
        XCTAssertEqual(long?.totalLines, 40)
        XCTAssertEqual(long?.hiddenLines, 20)
        XCTAssertEqual(long?.expandLabel, "Show 20 more lines")

        let crlf = (1...24).map { "row \($0)" }.joined(separator: "\r\n")
        let crlfFold = CompanionCode.preview(crlf)
        XCTAssertEqual(crlfFold?.text, (1...20).map { "row \($0)" }.joined(separator: "\r\n"))
        XCTAssertEqual(crlfFold?.hiddenLines, 4)

        let singular = CompanionCode.preview("a\nb\nc", visibleLines: 2, minimumHidden: 1)
        XCTAssertEqual(singular?.text, "a\nb")
        XCTAssertEqual(singular?.expandLabel, "Show 1 more line")
    }
}
