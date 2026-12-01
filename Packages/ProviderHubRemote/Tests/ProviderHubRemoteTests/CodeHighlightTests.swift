import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// Syntax colour is shared by the Mac window, the iOS companion and the Mac
/// remote, so its token rules are pinned here once.
final class CodeHighlightTests: XCTestCase {
    private func kinds(_ code: String, _ language: String) -> [(String, ChatCodeHighlight.Kind)] {
        ChatCodeHighlight.tokens(code, language: language).map { ((code as NSString).substring(with: $0.range), $0.kind) }
    }
    private func assertHas(_ code: String, _ language: String, _ text: String, _ kind: ChatCodeHighlight.Kind,
                           file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(kinds(code, language).contains { $0.0 == text && $0.1 == kind },
                      "\(text) should be \(kind) in \(kinds(code, language))", file: file, line: line)
    }

    func testSwiftKeywordsStringsCommentsNumbersTypesAndCalls() {
        let code = """
        // The file stores x, y, z, w.
        @MainActor func placement(_ node: MshNode) -> simd_quatf {
            let scale = 0.5, mask = 0xFF_00, limit = MAX_NODES
            #if DEBUG
            print("node \\(node.name)")
            #endif
            return simd_quatf(ix: 1e-3, r: q.w).normalized
        }
        """
        assertHas(code, "swift", "// The file stores x, y, z, w.", .comment)
        assertHas(code, "swift", "@MainActor", .attribute)
        assertHas(code, "swift", "func", .keyword)
        assertHas(code, "swift", "placement", .call)
        assertHas(code, "swift", "MshNode", .type)
        assertHas(code, "swift", "0.5", .number)
        assertHas(code, "swift", "0xFF_00", .number)
        assertHas(code, "swift", "1e-3", .number)
        assertHas(code, "swift", "MAX_NODES", .number)
        assertHas(code, "swift", "#if", .attribute)
        assertHas(code, "swift", "\"node \\(node.name)\"", .string)
        assertHas(code, "swift", "return", .keyword)
        XCTAssertFalse(kinds(code, "swift").contains { $0.0 == "node" }, "plain identifiers stay plain")
    }

    func testAnUnclosedStringStopsAtItsLineSoStreamingCodeKeepsItsColours() {
        let code = "let a = \"still typing\nlet b = 2"
        assertHas(code, "swift", "\"still typing", .string)
        assertHas(code, "swift", "let", .keyword)
        assertHas(code, "swift", "2", .number)
        XCTAssertEqual(kinds(code, "swift").filter { $0.1 == .keyword }.count, 2)
    }

    func testPythonTripleQuotesDecoratorsAndHashComments() {
        let code = "@cache\ndef load(path):  # read once\n    \"\"\"Docs\n    span lines.\"\"\"\n    return None if not path else open(path, 'r')"
        assertHas(code, "python", "@cache", .attribute)
        assertHas(code, "py", "def", .keyword)
        assertHas(code, "python", "load", .call)
        assertHas(code, "python", "# read once", .comment)
        assertHas(code, "python", "\"\"\"Docs\n    span lines.\"\"\"", .string)
        assertHas(code, "python", "None", .keyword)
        assertHas(code, "python", "'r'", .string)
    }

    func testJSONKeysReadApartFromStringValues() {
        let code = "{\"name\": \"hub\", \"ports\": [11438, 8080], \"ok\": true}"
        assertHas(code, "json", "\"name\"", .attribute)
        assertHas(code, "json", "\"hub\"", .string)
        assertHas(code, "json", "11438", .number)
        assertHas(code, "json", "true", .keyword)
    }

    func testYAMLAndTOMLKeys() {
        assertHas("runs-on: macos-15 # runner\nurl: https://example.com", "yaml", "runs-on", .attribute)
        assertHas("runs-on: macos-15 # runner", "yaml", "# runner", .comment)
        XCTAssertFalse(kinds("url: https://example.com", "yaml").contains { $0.0 == "https" }, "a URL scheme is not a key")
        assertHas("name = \"hub\"\nport = 11438", "toml", "name", .attribute)
        assertHas("name = \"hub\"\nport = 11438", "toml", "11438", .number)
    }

    func testShellVariablesAndCommentsThatNeedASpace() {
        let code = "for f in \"$DIR\"/*; do echo ${f#prefix} $#; done # tidy"
        assertHas(code, "bash", "for", .keyword)
        assertHas(code, "bash", "${f#prefix}", .attribute)
        assertHas(code, "sh", "# tidy", .comment)
        XCTAssertEqual(kinds(code, "bash").filter { $0.1 == .comment }.count, 1, "$# and ${f#…} are not comments")
    }

    func testRustLifetimesAreNotStrings() {
        let code = "#[derive(Debug)]\nfn first<'a>(x: &'a str) -> char { 'x' }"
        assertHas(code, "rust", "#[derive(Debug)]", .attribute)
        assertHas(code, "rust", "'x'", .string)
        XCTAssertEqual(kinds(code, "rust").filter { $0.1 == .string }.count, 1)
    }

    func testDiffLinesAndPatchHeaders() {
        let code = "*** Update File: a.py\n@@ -1,2 +1,3 @@\n-    water = 0\n+    water = level.water_height\n context"
        XCTAssertEqual(kinds(code, "diff").map(\.1), [.meta, .meta, .removed, .added])
        XCTAssertEqual(kinds("--- a/x\n+++ b/x", "patch").map(\.1), [.meta, .meta])
    }

    func testMarkupTagsAttributesValuesAndComments() {
        let code = "<!-- note --><a href=\"https://x.y\" class='k'>text</a>"
        assertHas(code, "html", "<!-- note -->", .comment)
        assertHas(code, "html", "a", .keyword)
        assertHas(code, "html", "href", .attribute)
        assertHas(code, "html", "\"https://x.y\"", .string)
        XCTAssertFalse(kinds(code, "html").contains { $0.0 == "text" })
    }

    func testCSSPropertiesOnlyInsideBraces() {
        let code = "a:hover { font-size: 12px; color: red }"
        assertHas(code, "css", "font-size", .attribute)
        assertHas(code, "css", "12px", .number)
        XCTAssertFalse(kinds(code, "css").contains { $0.0 == "a" && $0.1 == .attribute }, "a selector is not a property")
    }

    func testSQLKeywordsIgnoreCase() {
        assertHas("SELECT id FROM chats WHERE busy = 1 -- live", "sql", "SELECT", .keyword)
        assertHas("select id from chats -- live", "sql", "-- live", .comment)
    }

    func testUnknownLanguagesAndOversizedBlocksStayPlain() {
        XCTAssertTrue(ChatCodeHighlight.tokens("let a = 1", language: "").isEmpty)
        XCTAssertTrue(ChatCodeHighlight.tokens("let a = 1", language: "brainfudge").isEmpty)
        let huge = String(repeating: "let a = 1\n", count: ChatCodeHighlight.limit / 10 + 1)
        XCTAssertTrue(ChatCodeHighlight.tokens(huge, language: "swift").isEmpty)
    }

    func testTokensAreOrderedAndNeverOverlapInEveryGrammar() {
        let samples = ["swift", "python", "js", "ts", "json", "bash", "rust", "go", "cpp", "java", "php", "ruby", "sql", "lua",
                       "yaml", "toml", "css", "html", "diff"]
        let code = "/* a */ #include <x>\n@a func f<'a>(x: T) { \"s\\\"q\" + 'c' + `t\n` } // c\n# h\n-- d\n+ 1.5e+3 0x1F $v ${w} <b k=\"v\">\n\"\"\"m\n\"\"\"\nkey: v\nk = 2\n"
        for language in samples {
            var cursor = 0
            for token in ChatCodeHighlight.tokens(code, language: language) {
                XCTAssertGreaterThan(token.range.length, 0, language)
                XCTAssertGreaterThanOrEqual(token.range.location, cursor, language)
                cursor = NSMaxRange(token.range)
            }
            XCTAssertLessThanOrEqual(cursor, (code as NSString).length, language)
        }
    }

    func testPaletteHasAColourForEveryKindInBothAppearances() {
        for kind in ChatCodeHighlight.Kind.allCases {
            XCTAssertNotEqual(ChatCodeHighlight.colour(kind, dark: true), ChatCodeHighlight.colour(kind, dark: false), "\(kind)")
        }
    }
}
