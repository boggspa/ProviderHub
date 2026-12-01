import XCTest
@testable import ProviderHubRemoteMac

/// The reply reader: what the transcript draws a model's Markdown from.
final class MarkdownTests: XCTestCase {
    func testHeadingsStepDownAndKeepTheirWords() {
        XCTAssertEqual(Markdown.parse("# Title\n## Part ##\n### Detail"), [
            .heading(1, [.text("Title")]), .heading(2, [.text("Part")]), .heading(3, [.text("Detail")]),
        ])
        XCTAssertEqual(Markdown.parse("#hashtag"), [.paragraph([.text("#hashtag")])])
    }

    func testInlineMarks() {
        XCTAssertEqual(Markdown.inlines("**bold**, *italic*, ~~gone~~ and `code`"), [
            .strong([.text("bold")]), .text(", "), .emphasis([.text("italic")]), .text(", "),
            .strike([.text("gone")]), .text(" and "), .code("code"),
        ])
        XCTAssertEqual(Markdown.inlines("***both***"), [.emphasis([.strong([.text("both")])])])
        // Underscores inside a word are part of it.
        XCTAssertEqual(Markdown.inlines("snake_case_name"), [.text("snake_case_name")])
        XCTAssertEqual(Markdown.inlines("\\*not italic\\*"), [.text("*not italic*")])
    }

    func testLinksAutolinksAndBareAddresses() {
        XCTAssertEqual(Markdown.inlines("See [the notes](https://example.com/a \"Title\")."), [
            .text("See "), .link([.text("the notes")], "https://example.com/a"), .text("."),
        ])
        XCTAssertEqual(Markdown.inlines("<https://example.com/b>"), [.link([.text("https://example.com/b")], "https://example.com/b")])
        // Sentence punctuation after a bare address is not part of it.
        XCTAssertEqual(Markdown.inlines("Go to https://example.com/c."), [
            .text("Go to "), .link([.text("https://example.com/c")], "https://example.com/c"), .text("."),
        ])
    }

    func testListsNestAndNumberFromTheirStart() {
        let blocks = Markdown.parse("3. three\n4. four\n   - nested\n   - more\n5. five")
        XCTAssertEqual(blocks, [.list(ordered: true, start: 3, tight: true, items: [
            [.paragraph([.text("three")])],
            [.paragraph([.text("four")]), .list(ordered: false, start: 1, tight: true, items: [
                [.paragraph([.text("nested")])], [.paragraph([.text("more")])],
            ])],
            [.paragraph([.text("five")])],
        ])])
        // A blank line between items makes a loose list.
        XCTAssertEqual(Markdown.parse("- a\n\n- b"), [.list(ordered: false, start: 1, tight: false, items: [
            [.paragraph([.text("a")])], [.paragraph([.text("b")])],
        ])])
    }

    func testFencedCodeKeepsItsLanguageAndText() {
        XCTAssertEqual(Markdown.parse("```swift\nlet x = 1\n  indented\n```\nafter"), [
            .code(language: "swift", text: "let x = 1\n  indented"), .paragraph([.text("after")]),
        ])
        // A block still arriving shows what has arrived.
        XCTAssertEqual(Markdown.parse("```python\ndef f():\n"), [.code(language: "python", text: "def f():")])
        // A backtick info string cannot hold backticks: this is inline code.
        XCTAssertEqual(Markdown.parse("```x```"), [.paragraph([.code("x")])])
    }

    func testTablesQuotesRulesAndLineBreaks() {
        XCTAssertEqual(Markdown.parse("| A | B | C |\n| :--- | ---: | :---: |\n| 1 | 2 |"), [
            .table(header: [[.text("A")], [.text("B")], [.text("C")]], alignments: [.left, .right, .center],
                   rows: [[[.text("1")], [.text("2")], []]]),
        ])
        XCTAssertEqual(Markdown.parse("> quoted\n> more"), [.quote([.paragraph([.text("quoted"), .lineBreak, .text("more")])])])
        XCTAssertEqual(Markdown.parse("above\n\n---\n\nbelow"), [.paragraph([.text("above")]), .rule, .paragraph([.text("below")])])
        XCTAssertEqual(Markdown.parse("one\ntwo"), [.paragraph([.text("one"), .lineBreak, .text("two")])])
    }

    func testAStreamingReplyReadsAsIfItsMarksHadClosed() {
        XCTAssertEqual(Markdown.parse("Some **bold", lenient: true), [.paragraph([.text("Some "), .strong([.text("bold")])])])
        XCTAssertEqual(Markdown.parse("Some **bold"), [.paragraph([.text("Some **bold")])])
        XCTAssertEqual(Markdown.parse("Run `swift bu", lenient: true), [.paragraph([.text("Run "), .code("swift bu")])])
        // A link whose address is still arriving keeps its words, with no address yet.
        XCTAssertEqual(Markdown.parse("See [the notes](https://exa", lenient: true), [
            .paragraph([.text("See "), .link([.text("the notes")], "")]),
        ])
        // Only the last line is forgiven; a mark left open earlier is text.
        XCTAssertEqual(Markdown.parse("an *open\nline", lenient: true), [.paragraph([.text("an *open"), .lineBreak, .text("line")])])
    }

    /// The transcript reads a streaming reply section by section and keeps
    /// the settled ones, so the pieces must read exactly as the whole does.
    func testSectionsParseAsTheWholeDoes() {
        for source in [Fixtures.reply, Fixtures.streamed, Fixtures.reply + "\n\n" + Fixtures.streamed,
                       "1. a\n\n   continued\n2. b\n\nafter", "```\ncode\n\nmore code\n```\n\ntext", "> q\n\n> r"] {
            XCTAssertEqual(Markdown.sections(source).flatMap { Markdown.parse($0) }, Markdown.parse(source), source)
            XCTAssertEqual(Markdown.sections(source).joined(separator: "\n"), source)
        }
    }

    func testPlainTextForAccessibility() {
        XCTAssertEqual(Markdown.plain(Markdown.inlines("**Bold** [link](https://a.example) `x`")), "Bold link x")
    }
}
