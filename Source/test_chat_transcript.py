"""Exercise the real Swift table parser, streaming presentation and layout math."""
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest


STUBS = r'''
import SwiftUI
enum HubTheme {
    enum Semantic {
        static let ink = Color.primary
        static let nsInk = NSColor.labelColor
        static let hairline = Color.primary.opacity(0.12)
        static let selection = Color.primary.opacity(0.065)
        static let raisedSurface = Color.primary.opacity(0.045)
        static let cardFill = Color.black.opacity(0.065)
        static let cardRim = Color.orange.opacity(0.20)
        static let secondaryInk = Color.secondary
        static let surface = Color.white
        static func dynamicNS(light: NSColor, dark: NSColor) -> NSColor {
            NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
        }
    }
}
'''

CASES = r'''
import AppKit
import SwiftUI
import Combine

@main struct Cases {
    @MainActor static func main() throws {
        func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }
        let boundary = String(repeating: "x", count: 2047) + "👩🏽‍💻"
        check(chatPromptPreview(boundary) == nil, "An exact-fit prompt was shortened")
        check(chatPromptPreview(boundary + "more") == boundary, "Preview split a character or missed the size cap")
        let lines = Array(repeating: "line", count: 24).joined(separator: "\r\n")
        check(chatPromptPreview(lines) == nil && chatPromptPreview(lines + "\r\nmore") == lines, "Preview line cap lost CRLF text")
        func tables(_ blocks: [ChatTextBlock]) -> [ChatMarkdownTable] {
            blocks.compactMap { if case .table(let table) = $0.content { return table }; return nil }
        }
        func parse(_ source: String, streaming: Bool = false) -> [ChatTextBlock] {
            let result = ChatTableParser.parse(source, streaming: streaming)
            check(result.map(\.source).joined() == source, "Parser changed source text")
            return result
        }

        let header = "| Project | What survives |\n| :--- | ---: |\n"
        let body = "| `data_KMM` | 1,299 **models**, textures and compiled maps |\n"
        let markdown = "Here is the archive.\n\n" + header + body + "\nKeep the originals."
        let blocks = parse(markdown)
        check(blocks.count == 3 && tables(blocks).count == 1, "Prose/table boundaries lost")
        let table = tables(blocks)[0]
        check(table.header == ["Project", "What survives"], "Header split failed")
        check(table.alignments == [.leading, .trailing], "Delimiter alignment lost")
        check(table.rows == [["`data_KMM`", "1,299 **models**, textures and compiled maps"]], "Cell text changed")
        check(table.source == header + body, "Copy table source includes adjacent prose")
        check(tables(parse("Name | Count | State\n:--- | :---: | ---:\nOne | 10 | Good")).first?.alignments ==
              [.leading, .center, .trailing], "Optional outer pipes/alignments failed")
        check(tables(parse("| Only |\n| --- |\n| one |")).first?.rows == [["one"]], "Single-column table failed")
        check(tables(parse("| A | B |\n| --- | --- |\n| value |\n")).first?.rows == [["value", ""]], "Short row padding lost")

        let escaped = "| A | B |\n| --- | --- |\n| a\\|b | `x | y` |\n| ``a ` b | c`` | \\| |\n"
        let escapeTable = tables(parse(escaped))[0]
        check(escapeTable.rows[0] == ["a\\|b", "`x | y`"], "Escaped/code pipe split")
        check(escapeTable.rows[1] == ["``a ` b | c``", "\\|"], "Backtick run/escaped edge lost")
        let crlf = markdown.replacingOccurrences(of: "\n", with: "\r\n")
        check(tables(parse(crlf))[0].rows == table.rows, "CRLF content changed")
        check(tables(parse("| 城市 | 状态 |\n| --- | --- |\n| 東京 🦉 | 好 |"))[0].rows[0] == ["東京 🦉", "好"], "Unicode changed")

        for literal in ["a | b\nc | d", "| A | B |\n| -- | --- |\n| x | y |", "| A | B |\n| --- |\n| x | y |",
                        "    | A | B |\n    | --- | --- |", "  \t| A | B |\n  \t| --- | --- |", "> | A | B |\n> | --- | --- |",
                        "```markdown\n" + header + body + "```", "~~~~\n" + header + body + "~~~~"] {
            check(tables(parse(literal)).isEmpty, "Prose, code or malformed delimiter became a table")
        }
        let fenced = "````\n```\n" + header + body + "````\n" + header + body
        check(tables(parse(fenced)).count == 1, "Short fence closed a longer fence")
        let extraCells = header + "| one | two | three |\n"
        check(tables(parse(extraCells))[0].rows.isEmpty, "Extra cells silently discarded")
        check(tables(parse(header + "| `unfinished | second |\n"))[0].rows.isEmpty, "Unclosed code shifted table cells")

        // Every stream prefix keeps all original text and avoids consuming the
        // live row. A valid table persists while that row is being completed.
        let stream = header + body + "| other | unfinished |"
        for end in stream.indices {
            let value = String(stream[..<end])
            _ = parse(value, streaming: true)
        }
        check(tables(parse("| A | B |\n| --- | --- |", streaming: true)).isEmpty, "Partial separator committed too early")
        let live = tables(parse(stream, streaming: true))[0]
        check(live.rows.count == 1, "Unfinished streamed row became cells")
        check(tables(parse(stream))[0].rows.count == 2, "Final row missing at end of turn")
        let before = parse(header + body, streaming: true).first!.id
        check(parse(stream, streaming: true).first!.id == before, "Table identity changed while streaming")

        let tooManyRows = header + String(repeating: "| x | y |\n", count: ChatTableParser.maxRows + 1)
        check(tables(parse(tooManyRows)).isEmpty, "Oversized table created native rows")
        let wideHeader = "|" + Array(repeating: "a", count: 13).joined(separator: "|") + "|\n"
        let wideDelimiter = "|" + Array(repeating: "---", count: 13).joined(separator: "|") + "|\n"
        check(tables(parse(wideHeader + wideDelimiter)).isEmpty, "Column budget ignored")
        let huge = header + "| x | " + String(repeating: "z", count: ChatTableParser.maxTableBytes) + " |\n"
        check(tables(parse(huge)).isEmpty, "Table byte budget ignored")
        let hugeMessage = String(repeating: "z", count: ChatTableParser.maxMessageBytes) + header
        check(tables(parse(hugeMessage)).isEmpty, "Message parse budget ignored")
        let manyTables = (0..<30).map { "Table \($0)\n" + header + body + "\n" }.joined()
        check(tables(parse(manyTables)).count == ChatTableParser.maxTables, "Table count budget ignored")
        let cellTable = "|" + Array(repeating: "A", count: 12).joined(separator: "|") + "|\n" +
            "|" + Array(repeating: "---", count: 12).joined(separator: "|") + "|\n" +
            String(repeating: "|" + Array(repeating: "x", count: 12).joined(separator: "|") + "|\n", count: 100)
        check(tables(parse(cellTable + "\n" + cellTable)).count == 1, "Total native cell budget ignored")

        let presentation = ChatTextPresentation(text: escaped, streaming: false)
        guard case .table(let rendered) = presentation.blocks[0].content else { fatalError("Table missing") }
        check(rendered.tsv == "A\tB\na|b\tx | y\na ` b | c\t|", "TSV changed displayed cell values")
        let spaced = ChatTextPresentation(text: markdown, streaming: false)
        guard case .text(let above) = spaced.blocks.first?.content,
              case .text(let below) = spaced.blocks.last?.content else { fatalError("Prose missing") }
        check(String(above.characters) == "Here is the archive.", "Table spacing doubled above")
        check(String(below.characters) == "Keep the originals.", "Table spacing doubled below")
        check(spaced.blocks.map { $0.parsed.source }.joined() == markdown, "Presentation changed copied source")
        var published = 0
        let observation = presentation.objectWillChange.sink { published += 1 }
        presentation.update(text: escaped, streaming: false)
        check(published == 0, "Unrelated parent update rebuilt presentation")
        presentation.update(text: "Replacement prose", streaming: false)
        check(presentation.blocks.count == 1 && presentation.blocks[0].parsed.source == "Replacement prose", "Replacement kept stale cells")
        presentation.update(text: stream, streaming: true)
        presentation.update(text: stream, streaming: false)
        guard case .table(let completed) = presentation.blocks[0].content else { fatalError("Completed table missing") }
        check(completed.source.rows.count == 2, "Streaming flag did not commit the last row")
        _ = observation

        let widths = ChatTableLayout.columnWidths(available: 760, hints: [8, 64], minimum: 80)
        check(abs(widths.reduce(0, +) - 760) < 0.01 && widths[1] > widths[0], "Columns did not share available width")
        let narrow = ChatTableLayout.columnWidths(available: 200, hints: [10, 10, 10, 10], minimum: 80)
        check(narrow == [80, 80, 80, 80], "Narrow table crushed columns instead of overflowing")
        let ideal = ChatTableLayout.columnWidths(available: nil, hints: [8, 60], minimum: 80)
        check(ideal == [80, 80], "Ideal minimum prevents responsive layout")
        // Scrolled, a wide table gives its longest sampled value one line, keeps
        // short columns near their minimum and still wraps prose at the cap.
        let scroll = ChatTableLayout.scrollWidth(hints: [22, 5], minimum: 91, character: 7, padding: 20)
        let scrolled = ChatTableLayout.columnWidths(available: scroll, hints: [22, 5], minimum: 91)
        check(abs(scrolled[0] - 174) < 0.01 && scrolled[1] > 91 && scrolled[1] < 120, "Scrolling table did not widen for its longest value")
        check(ChatTableLayout.scrollWidth(hints: [5, 5], minimum: 91, character: 7, padding: 20) == 182, "Short columns left their minimum")
        check(abs(ChatTableLayout.scrollWidth(hints: [64], minimum: 91, character: 7, padding: 20) - 230) < 0.01, "Long prose did not wrap at the cap")

        // Reading zoom: bounded steps, a stored preference, scaled reading
        // text, and a View menu that only acts on the Chat window.
        check(ChatZoom.larger(1) == 1.15 && ChatZoom.smaller(1) == 0.85, "Zoom steps")
        check(ChatZoom.larger(3) == 3 && ChatZoom.smaller(0.85) == 0.85, "Zoom escaped its bounds")
        check(ChatZoom.larger(1.2) == 1.3 && ChatZoom.smaller(1.2) == 1.15, "Off-step zoom did not snap")
        check(ChatZoom.clamp(.nan) == 1 && ChatZoom.clamp(40) == 3 && ChatZoom.percent(1.75) == "175%", "Zoom clamp or label")
        let zoomSuite = "chat-zoom-tests." + UUID().uuidString
        let zoomDefaults = UserDefaults(suiteName: zoomSuite)!
        defer { zoomDefaults.removePersistentDomain(forName: zoomSuite) }
        check(ChatZoom.stored(zoomDefaults) == 1, "Default zoom")
        ChatZoom.zoomIn(zoomDefaults); ChatZoom.zoomIn(zoomDefaults)
        check(ChatZoom.stored(zoomDefaults) == 1.3, "Zoom in")
        ChatZoom.zoomOut(zoomDefaults)
        check(ChatZoom.stored(zoomDefaults) == 1.15, "Zoom out")
        ChatZoom.reset(zoomDefaults)
        check(ChatZoom.stored(zoomDefaults) == 1, "Actual size")
        let zoomed = ChatTextStyle(size: 13, zoom: 2)
        check(zoomed.nsFont.pointSize == 26 && zoomed.editorFont.pointSize == 28 && zoomed.scaled(10) == 20, "Zoom did not scale reading text")
        check(ChatFonts.font("system", size: 400, scale: 2).pointSize == 64, "Zoom applied before the size bound")
        let viewMenu = ChatZoomCommands.shared.menu()
        check(viewMenu.items.prefix(4).map(\.keyEquivalent) == ["+", "=", "-", "0"] && viewMenu.items[1].isHidden
              && viewMenu.items[1].allowsKeyEquivalentWhenHidden, "View menu shortcuts")
        let paneRight = viewMenu.items.first { $0.title == "New Pane Right" }
        let paneBelow = viewMenu.items.first { $0.title == "New Pane Below" }
        check(paneRight?.keyEquivalent == "d" && paneRight?.keyEquivalentModifierMask == [.command, .option], "New pane right shortcut")
        check(paneBelow?.keyEquivalent == "d" && paneBelow?.keyEquivalentModifierMask == [.command, .option, .shift], "New pane below shortcut")
        check(!ChatZoomCommands.shared.validateMenuItem(viewMenu.items[0]), "Zoom acted without the Chat window")

        // Selectable transcript text: inline Markdown becomes real fonts and
        // links, short text hugs its width, long text wraps, and the native
        // menu keeps the system Copy and adds Copy Message exactly once.
        let inline = try AttributedString(markdown: "Plain **bold** *it* `code` ~~gone~~ [link](https://example.com)",
                                          options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        let base = NSFont.systemFont(ofSize: 15)
        let native = ChatSelectableText.attributed(inline, font: base, color: .systemRed)
        check(native.string == "Plain bold it code gone link", "Selectable text changed characters: " + native.string)
        func at(_ word: String) -> Int { (native.string as NSString).range(of: word).location }
        func font(_ word: String) -> NSFont { native.attribute(.font, at: at(word), effectiveRange: nil) as! NSFont }
        check(font("Plain") == base, "Base font lost")
        check(font("bold").fontDescriptor.symbolicTraits.contains(.bold), "Strong text not bold")
        check(font("it").fontDescriptor.symbolicTraits.contains(.italic) || native.attribute(.obliqueness, at: at("it"), effectiveRange: nil) != nil,
              "Emphasis lost")
        check(font("code").isFixedPitch, "Inline code not monospaced")
        check(native.attribute(.strikethroughStyle, at: at("gone"), effectiveRange: nil) != nil, "Strikethrough lost")
        check((native.attribute(.link, at: at("link"), effectiveRange: nil) as? URL)?.absoluteString == "https://example.com", "Link lost")
        check(native.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemRed, "Ink lost")

        let sizing = ChatSelectableText.Coordinator()
        _ = sizing.attributed(for: ChatSelectableText(text: AttributedString("Hi"), font: base, color: .systemRed))
        let short = sizing.size(width: 400)
        check(short.width < 60 && short.height > 10 && short.height < 30, "Short text size \(short)")
        _ = sizing.attributed(for: ChatSelectableText(text: AttributedString(String(repeating: "word ", count: 200)), font: base, color: .systemRed))
        let long = sizing.size(width: 300)
        check(long.width <= 300 && long.height > short.height * 5, "Long text did not wrap: \(long)")

        let textView = ChatSelectableText.TextView(usingTextLayoutManager: false)
        textView.isEditable = false
        textView.string = "Selected"
        textView.message = "Whole message"
        let board = NSPasteboard(name: NSPasteboard.Name("chat-selectable-tests." + UUID().uuidString))
        defer { board.releaseGlobally() }
        textView.pasteboard = board
        let click = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        _ = textView.menu(for: click)
        let menu = textView.menu(for: click)!
        check(menu.items.filter { $0.title == "Copy Message" }.count == 1, "Copy Message missing or repeated: \(menu.items.map(\.title))")
        check(menu.items.contains { $0.action == #selector(NSText.copy(_:)) }, "System Copy missing: \(menu.items.map(\.title))")
        textView.copyMessage(nil)
        check(board.string(forType: .string) == "Whole message", "Copy Message copied the wrong text")

        // File links resolve against the workspace; web links stay the system's.
        check(ChatFileLink.resolve(URL(string: "https://example.com/x")!, workspace: "/tmp/ws") == nil, "web link resolved as a file")
        check(ChatFileLink.resolve(URL(string: "mailto:a@b.c")!, workspace: "/tmp/ws") == nil, "mailto resolved as a file")
        check(ChatFileLink.resolve(URL(string: "build/receipt.json")!, workspace: "/tmp/ws")?.path == "/tmp/ws/build/receipt.json",
              "relative link not anchored to the workspace")
        check(ChatFileLink.resolve("/Users/me/a b.txt", workspace: nil)?.path == "/Users/me/a b.txt", "absolute path lost")
        check(ChatFileLink.resolve(URL(string: "file:///tmp/ws/x.md")!, workspace: nil)?.path == "/tmp/ws/x.md", "file URL lost")
        check(ChatFileLink.resolve(URL(string: "receipt.json")!, workspace: nil)?.path
              == (NSHomeDirectory() as NSString).appendingPathComponent("receipt.json"), "relative link without a workspace should use home")
        check(ChatFileLink.resolve(URL(string: "receipt%20two.json")!, workspace: "/tmp/ws")?.path == "/tmp/ws/receipt two.json", "percent encoding kept")
        check(ChatFileLink.resolve(URL(string: "Source/Foo.swift#L42")!, workspace: "/tmp/ws")?.path == "/tmp/ws/Source/Foo.swift", "line fragment kept in the path")
        check(ChatFileLink.resolve(URL(string: "notes.md?v=2")!, workspace: "/tmp/ws")?.path == "/tmp/ws/notes.md", "query kept in the path")
        var pinned = 0
        textView.blackboardPin = { pinned += 1 }
        _ = textView.menu(for: click)
        check(textView.menu(for: click)!.items.filter { $0.title == "Pin to Blackboard" }.count == 1, "Pin missing or repeated")
        textView.pinToBlackboard(nil)
        check(pinned == 1, "Pin did not call the owning entry action")
        textView.blackboardPin = nil
        check(!textView.menu(for: click)!.items.contains { $0.title == "Pin to Blackboard" }, "Pin shown outside a Team entry")
        textView.message = nil
        check(!textView.menu(for: click)!.items.contains { $0.title == "Copy Message" }, "Copy Message shown without a message")

        // Block Markdown: fences become code blocks in the one parser, and
        // prose keeps its lines while headings, lists, quotes, rules and
        // inline code chips gain real layout.
        func codes(_ blocks: [ChatTextBlock]) -> [ChatMarkdownCode] {
            blocks.compactMap { if case .code(let code) = $0.content { return code }; return nil }
        }
        let reply = "### What Finished\n1. **Unified Step** (`Physics.swift`):\n  - Factored capsule movement\n    - Deeper detail\n\n" +
            "10. Tenth\n\n```swift\nlet x = 1\n" + header + "```\n\n" + header + body + "\n- Done\n   ~~~\n   indented\n   ~~~\n"
        let mixed = parse(reply)
        check(codes(mixed).count == 2 && tables(mixed).count == 1, "Fence/table split: \(mixed.map(\.content))")
        check(codes(mixed)[0].language == "swift" && codes(mixed)[0].body == "let x = 1\n" + header.dropLast() && codes(mixed)[0].closed,
              "Fence body or language changed")
        check(codes(mixed)[1].body == "indented" && codes(mixed)[1].indent == 3, "Indented fence kept its indentation")
        for end in reply.indices { _ = parse(String(reply[..<end]), streaming: true) }
        let growing = codes(parse("Intro\n```python\nprint(1)\n``", streaming: true))
        check(growing.count == 1 && growing[0].body == "print(1)" && !growing[0].closed, "Streaming fence lost or showed a partial close")
        check(codes(parse("Intro\n```python\nprint(1)\n", streaming: false)).first?.body == "print(1)", "Unclosed final fence")
        check(codes(parse("```swi", streaming: true)).isEmpty, "Unfinished opening fence committed early")
        check(codes(parse("Use ```inline``` here\n")).isEmpty, "Inline backticks became a fence")
        let fencedPresentation = ChatTextPresentation(text: reply, streaming: false)
        check(fencedPresentation.blocks.map(\.parsed) == mixed.filter { !$0.source.allSatisfy(\.isWhitespace) },
              "Code presentation dropped or changed a block")
        let streamed = ChatTextPresentation(text: "Intro\n```swift\nlet a", streaming: true)
        let introBlock = streamed.blocks[0]
        streamed.update(text: "Intro\n```swift\nlet a = 1\n", streaming: true)
        guard case .code(let liveCode) = streamed.blocks.last?.content, case .text = introBlock.content else { fatalError("Live code block missing") }
        check(liveCode.body == "let a = 1" && streamed.blocks[0].parsed == introBlock.parsed, "Streaming code block did not grow in place")

        let panes = (0..<4).map { ChatTextPresentation(text: "Start \($0)", streaming: true) }
        let prefix = String(repeating: "### Results\n\n- **Bold** with `code` and an emoji 🦉\n", count: 24)
        var publications = [Int](repeating: 0, count: panes.count)
        let observations = panes.indices.map { index in
            panes[index].objectWillChange.sink {
                check(Thread.isMainThread, "A draft published off the UI thread")
                publications[index] += 1
            }
        }
        for length in 1...60 {
            for index in panes.indices {
                panes[index].update(text: prefix + "pane \(index) " + String(repeating: "x", count: length), streaming: true)
            }
        }
        check(publications.allSatisfy { $0 == 0 }, "Draft parsing still ran synchronously")
        panes[0].update(text: "Complete", streaming: false)
        check(panes[0].blocks.first?.parsed.source == "Complete", "Completion waited for obsolete drafts")
        panes[1].update(text: "Replacement\n" + prefix, streaming: true)
        let expected = ["Complete", "Replacement\n" + prefix] + (2...3).map { prefix + "pane \($0) " + String(repeating: "x", count: 60) }
        let deadline = Date().addingTimeInterval(8)
        while panes.map({ $0.blocks.first?.parsed.source }) != expected.map(Optional.some), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        withExtendedLifetime(observations) {
            check(publications == [1, 1, 2, 2], "Expected only the current and latest valid drafts: \(publications)")
            for index in panes.indices {
                guard case .text(let actual) = panes[index].blocks.first?.content else { fatalError("Missing pane \(index)") }
                check(actual == ChatMarkdownBlocks.format(expected[index]), "Draft lost formatting or text in pane \(index)")
            }
        }

        let blocksText = ChatMarkdownBlocks.format("### What Finished ###\n1. **Unified** (`Physics.swift`):\n  - Factored capsule\n" +
            "    - Deeper\n      continued\n10) Tenth\n# Big\n> quoted\n---\nplain *it*\n`chip` first")
        check(String(blocksText.characters) == "What Finished\n\t1.\tUnified (Physics.swift):\n\t•\tFactored capsule\n\t–\tDeeper\n" +
              "continued\n\t10)\tTenth\nBig\nquoted\n---\nplain it\nchip first", "Block text: " + String(blocksText.characters))
        check(ChatMarkdownBlocks.format("No blocks, **bold** only") == ChatMarkdownBlocks.inline("No blocks, **bold** only"), "Plain prose changed")
        let blockNative = ChatSelectableText.attributed(blocksText, font: base, color: .systemRed)
        let blockString = blockNative.string as NSString
        func spot(_ word: String) -> Int { blockString.range(of: word).location }
        func blockFont(_ word: String) -> NSFont { blockNative.attribute(.font, at: spot(word), effectiveRange: nil) as! NSFont }
        func paragraph(_ word: String) -> NSParagraphStyle? { blockNative.attribute(.paragraphStyle, at: spot(word), effectiveRange: nil) as? NSParagraphStyle }
        let weight = { (font: NSFont) in NSFontManager.shared.weight(of: font) }
        check(abs(blockFont("What").pointSize - 16.2) < 0.01 && weight(blockFont("What")) > weight(base), "h3 not semibold at 1.08x")
        check(abs(blockFont("Big").pointSize - 20.7) < 0.01, "h1 not larger")
        check(blockFont("Unified").fontDescriptor.symbolicTraits.contains(.bold), "Bold lost inside a list item")
        check(blockNative.attribute(.chatCodeChip, at: spot("Physics"), effectiveRange: nil) != nil && blockFont("Physics").isFixedPitch,
              "Inline code is not a chip")
        check(blockNative.attribute(.kern, at: spot("(Physics") , effectiveRange: nil) != nil &&
              blockNative.attribute(.kern, at: spot("swift)"), effectiveRange: nil) == nil &&
              blockNative.attribute(.kern, at: spot("swift)") + 4, effectiveRange: nil) != nil, "Chip padding kern misplaced")
        let nested = paragraph("Factored")!
        check(abs(nested.firstLineHeadIndent - 1.9 * 15) < 0.01 && abs(nested.headIndent - (1.9 + 1.4) * 15) < 0.01,
              "Nested bullet hanging indent: \(nested.firstLineHeadIndent) \(nested.headIndent)")
        check(abs(paragraph("Deeper")!.headIndent - (1.9 + 1.4 + 1.4) * 15) < 0.01, "Third level indent")
        check(abs(paragraph("continued")!.firstLineHeadIndent - paragraph("Deeper")!.headIndent) < 0.01, "Continuation not under its item")
        let tenth = paragraph("Tenth")!
        check(tenth.tabStops.first?.alignment == .right && abs(tenth.tabStops[0].location - (1.9 - 0.45) * 15) < 0.01
              && abs(tenth.headIndent - 1.9 * 15) < 0.01, "Numbers are not right-aligned in their column")
        check(paragraph("What")!.paragraphSpacingBefore == 0 && paragraph("Big")!.paragraphSpacingBefore > 0, "Heading spacing")
        check(blockNative.attribute(.chatQuoteBar, at: spot("quoted"), effectiveRange: nil) != nil, "Quote bar missing")
        check(blockNative.attribute(.chatRule, at: spot("---"), effectiveRange: nil) != nil, "Rule missing")
        check(paragraph("plain") == nil, "Plain paragraph gained a style")
        check((paragraph("chip first")?.firstLineHeadIndent ?? 0) > 0, "Leading chip has no room for its fill")

        // The real view stack: chip, quote and rule drawing across wraps,
        // and the measuring stack using the same layout class.
        let drawn = ChatSelectableText.makeTextView()
        check(drawn.layoutManager is ChatLayoutManager, "Text view does not draw chips")
        drawn.frame = NSRect(x: 0, y: 0, width: 90, height: 600)
        drawn.textStorage?.setAttributedString(blockNative)
        let drawnRep = drawn.bitmapImageRepForCachingDisplay(in: drawn.bounds)!
        drawn.cacheDisplay(in: drawn.bounds, to: drawnRep)
        let blockSizing = ChatSelectableText.Coordinator()
        _ = blockSizing.attributed(for: ChatSelectableText(text: blocksText, font: base, color: .systemRed))
        drawn.layoutManager!.ensureLayout(for: drawn.textContainer!)
        check(abs(blockSizing.size(width: 90).height - ceil(drawn.layoutManager!.usedRect(for: drawn.textContainer!).height)) < 0.5,
              "Measured height differs from drawn height")

        // Rhythm: each line takes the document's line height, a blank line
        // is the gap between paragraphs rather than a line of text, and a
        // heading counts the gap already beside it.
        let rhythm = ChatSelectableText.attributed(ChatMarkdownBlocks.format("One\n\n## Two\n\nThree\n\nFour"), font: base, color: .systemRed)
        func lineHeight(_ index: Int, in text: NSAttributedString) -> Double? {
            (text.attribute(.chatLineHeight, at: index, effectiveRange: nil) as? NSNumber)?.doubleValue
        }
        check(rhythm.string == "One\n\nTwo\n\nThree\n\nFour", "Rhythm changed the text: " + rhythm.string)
        check(lineHeight(0, in: rhythm) == 21 && lineHeight(10, in: rhythm) == 21, "Body lines are not 1.38x the font")
        check(lineHeight(4, in: rhythm) == 9 && lineHeight(16, in: rhythm) == 9, "A blank line is not the paragraph gap")
        check(lineHeight(9, in: rhythm) == 5, "The gap under a heading is not a third of the body size")
        let two = rhythm.attribute(.paragraphStyle, at: 5, effectiveRange: nil) as! NSParagraphStyle
        check(two.paragraphSpacingBefore == 6 && two.paragraphSpacing == 0, "A heading ignored the blank lines beside it")
        check(lineHeight(spot("Big"), in: blockNative) == 26 && paragraph("Big")!.paragraphSpacingBefore == 15 && paragraph("Big")!.paragraphSpacing == 5,
              "A heading with no blank lines beside it lost its room")
        check(paragraph("Factored")!.paragraphSpacingBefore == 4, "List items are not a quarter of the body size apart")
        let rhythmSizing = ChatSelectableText.Coordinator()
        _ = rhythmSizing.attributed(for: ChatSelectableText(text: AttributedString("One\n\nThree"), font: base, color: .systemRed))
        check(rhythmSizing.size(width: 400).height == 21 + 9 + 21, "Layout ignored the line heights: \(rhythmSizing.size(width: 400))")

        // Fenced code: the shared highlighter's colours over the ink, a band
        // behind a diff's changed lines, and lines that never wrap.
        let coloured = ChatCodeInk.attributed("let answer = 42 // why", language: "swift", font: base, color: .systemRed)
        func ink(_ word: String) -> NSColor? {
            coloured.attribute(.foregroundColor, at: (coloured.string as NSString).range(of: word).location, effectiveRange: nil) as? NSColor
        }
        check(coloured.string == "let answer = 42 // why" && ink("answer") == .systemRed, "Code changed, or plain code lost the ink")
        check(ink("let") === ChatCodeInk.colors[.keyword] && ink("42") === ChatCodeInk.colors[.number] && ink("//") === ChatCodeInk.colors[.comment],
              "Code is not in the shared highlighter's colours")
        check(ChatCodeInk.colors.count == ChatCodeHighlight.Kind.allCases.count, "A token kind has no colour")
        check(lineHeight(0, in: coloured) == 22, "Code lines are not 1.45x the font")
        let patched = ChatCodeInk.attributed("@@ -1 +1 @@\n-old\n+new\n same", language: "diff", font: base, color: .systemRed)
        func band(_ line: String) -> NSColor? {
            patched.attribute(.chatLineFill, at: (patched.string as NSString).range(of: line).location, effectiveRange: nil) as? NSColor
        }
        check(band("-old") != nil && band("+new") != nil && band("-old") !== band("+new") && band("@@") == nil && band(" same") == nil,
              "A diff's added and removed lines have no band, or other lines have one")
        let codeSizing = ChatSelectableText.Coordinator()
        _ = codeSizing.attributed(for: ChatSelectableText(text: AttributedString(String(repeating: "word ", count: 200) + "\nshort"),
                                                           font: base, color: .systemRed, code: "", gutter: 12))
        let unwrapped = codeSizing.size(width: 10_000)
        check(unwrapped.height == 44 && unwrapped.width > 5_000, "Code wrapped or lost its line height: \(unwrapped)")

        // A recorded @tag is a semibold chip in its member's accent; nothing else in the message changes.
        let tagged = ChatSelectableText.attributed(ChatMentions.marked("Ship it, @Sol.", mentions: [
            ChatMention(id: "s", name: "Sol", route: "r", start: 9, length: 4)], accent: { _ in .purple }), font: base, color: .systemRed)
        let tagAt = (tagged.string as NSString).range(of: "@Sol").location
        check(tagged.string == "Ship it, @Sol." && tagged.attribute(.chatCodeChip, at: tagAt, effectiveRange: nil) != nil &&
              weight(tagged.attribute(.font, at: tagAt, effectiveRange: nil) as! NSFont) > weight(base) &&
              tagged.attribute(.foregroundColor, at: tagAt, effectiveRange: nil) as? NSColor != .systemRed &&
              tagged.attribute(.chatCodeChip, at: 0, effectiveRange: nil) == nil &&
              tagged.attribute(.kern, at: tagAt - 1, effectiveRange: nil) != nil, "A recorded tag is not an accent chip")
        let leading = ChatSelectableText.attributed(ChatMentions.marked("@Sol hi", mentions: [
            ChatMention(id: "s", name: "Sol", route: "r", start: 0, length: 4)], accent: { _ in .purple }), font: base, color: .systemRed)
        check(((leading.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.firstLineHeadIndent ?? 0) > 0,
              "A leading tag's chip would be clipped")

        // Colour codes: the colour on the code and kerned room after it,
        // with the text, a selection's copy and Copy Message exactly as
        // written. Code blocks show none, and inline code only a code that
        // is all it holds; a link or a code inside a word shows none.
        let swatchSource = "Use #121212 or `#f4f4f6` and **#ff6600**; not `color: #00ff00`, a#123456 or [#0000ff](https://example.com)"
        let swatchText = ChatMarkdownBlocks.format(swatchSource)
        let swatched = ChatSelectableText.attributed(swatchText, font: base, color: .systemRed)
        let swatchString = swatched.string as NSString
        func swatch(_ code: String, in text: NSAttributedString = swatched) -> NSNumber? {
            text.attribute(.chatHexSwatch, at: (text.string as NSString).range(of: code).location, effectiveRange: nil) as? NSNumber
        }
        func kern(_ code: String) -> Double {
            (swatched.attribute(.kern, at: NSMaxRange(swatchString.range(of: code)) - 1, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
        }
        check(swatched.string == String(swatchText.characters), "Swatches changed the text")
        check(swatch("#121212")?.uint32Value == 0x121212 && swatch("#f4f4f6")?.uint32Value == 0xF4F4F6 && swatch("#ff6600") != nil,
              "A colour code has no swatch")
        check(swatch("#00ff00") == nil && swatch("#123456") == nil && swatch("#0000ff") == nil, "A swatch on longer code, a word or a link")
        check(kern("#121212") == ChatHexSwatch.advance(base.pointSize), "No room after a code")
        let codeFont = swatched.attribute(.font, at: swatchString.range(of: "#f4f4f6").location, effectiveRange: nil) as! NSFont
        check(abs(kern("#f4f4f6") - (ChatLayoutManager.chipPadding(codeFont) + codeFont.pointSize * 0.08 + ChatHexSwatch.advance(codeFont.pointSize))) < 0.01,
              "A code chip's room lost its padding")
        let unswatched = ChatSelectableText.attributed(swatchText, font: base, color: .systemRed, swatches: false)
        check(swatch("#121212", in: unswatched) == nil && unswatched.string == swatched.string, "A code block drew swatches")
        let messageText = ChatSelectableText.attributed(ChatMentions.marked("@Sol make it #FF6600", mentions: [
            ChatMention(id: "s", name: "Sol", route: "r", start: 0, length: 4)], accent: { _ in .purple }), font: base, color: .systemRed)
        check(swatch("#FF6600", in: messageText)?.uint32Value == 0xFF6600 && messageText.string == "@Sol make it #FF6600",
              "A user message's code has no swatch")
        let swatchView = ChatSelectableText.makeTextView()
        swatchView.frame = NSRect(x: 0, y: 0, width: 300, height: 120)
        swatchView.textStorage?.setAttributedString(swatched)
        swatchView.message = swatchSource
        swatchView.selectAll(nil)
        let selection = NSPasteboard(name: NSPasteboard.Name("chat-swatch-tests." + UUID().uuidString))
        defer { selection.releaseGlobally() }
        // The types ⌘C writes: rich text and plain.
        check(swatchView.writeSelection(to: selection, types: swatchView.writablePasteboardTypes)
              && selection.string(forType: .string) == String(swatchText.characters),
              "Copying a selection changed the text: \(String(describing: selection.string(forType: .string)))")
        swatchView.pasteboard = selection
        swatchView.copyMessage(nil)
        check(selection.string(forType: .string) == swatchSource, "Copy Message changed the text")
        // The swatch is drawn: pixels of #ff6600, which the red ink never is.
        swatchView.setSelectedRange(NSRange(location: 0, length: 0))
        let swatchRep = swatchView.bitmapImageRepForCachingDisplay(in: swatchView.bounds)!
        swatchView.cacheDisplay(in: swatchView.bounds, to: swatchRep)
        var orange = 0
        for y in 0..<swatchRep.pixelsHigh { for x in 0..<swatchRep.pixelsWide {
            guard let pixel = swatchRep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if abs(pixel.redComponent - 1) < 0.06 && abs(pixel.greenComponent - 0.4) < 0.06 && pixel.blueComponent < 0.06 { orange += 1 }
        } }
        let side = Int(ChatHexSwatch.side(base.pointSize))
        // Inside its rim and rounded corners, at the bitmap's 1x scale.
        check(orange >= (side - 4) * (side - 4) && orange <= side * side, "The #ff6600 swatch was not drawn once: \(orange) pixels")

        let started = Date()
        for _ in 0..<50 { _ = ChatTableParser.parse(tooManyRows, streaming: true) }
        print("50 bounded table parses: \(Date().timeIntervalSince(started))s")
        print("Transcript parser, streaming, copy and layout checks passed")
    }
}
'''

BUBBLE_CASES = r'''
import AppKit
import SwiftUI

@main struct Cases {
    @MainActor static func main() {
        _ = NSApplication.shared
        func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }
        func textViews(_ view: NSView) -> [ChatSelectableText.TextView] {
            if let text = view as? ChatSelectableText.TextView { return [text] }
            return view.subviews.flatMap(textViews)
        }
        func checkHeight(_ drawn: ChatSelectableText.TextView, _ context: String) {
            let container = drawn.textContainer!, layout = drawn.layoutManager!
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container)
            check(ceil(used.maxY) <= drawn.bounds.height,
                  "Text escaped its bubble: \(context), frame=\(drawn.frame), used=\(used)")
            check(layout.glyphRange(for: container).length == layout.numberOfGlyphs,
                  "Text disappeared from its bubble: \(context)")
        }

        let message = "@Muse how are you getting on?"
        let marked = ChatMentions.marked(message, mentions: [
            ChatMention(id: "m", name: "Muse", route: "muse", start: 0, length: 5)
        ], accent: { _ in .blue })
        let tail = "Check with @Muse"
        let trailingTag = ChatMentions.marked(tail, mentions: [
            ChatMention(id: "m", name: "Muse", route: "muse", start: 11, length: 5)
        ], accent: { _ in .blue })
        let texts = [marked, trailingTag, AttributedString(message), AttributedString("Hi"),
                     AttributedString(String(repeating: "word ", count: 20)),
                     AttributedString("First line\nSecond line\n"),
                     AttributedString("東京 🦉 e\u{301} and 👩🏽‍💻"),
                     AttributedString(String(repeating: "x", count: 80))]
        // Compare the actual TextKit layout at the returned width with the
        // allocated height, including fractional widths and reading zoom.
        let widths: [CGFloat] = [40, 60.5, 90, 137.25, 175, 199, 200, 218, 237.5, 300, 400, 600]
        for zoom in ChatZoom.steps {
            let fonts = [NSFont.systemFont(ofSize: 13 * zoom),
                         .monospacedSystemFont(ofSize: 13 * zoom, weight: .regular),
                         NSFont(name: "Times-Roman", size: 13 * zoom)!]
            for font in fonts {
                let sizing = ChatSelectableText.Coordinator()
                let drawn = ChatSelectableText.makeTextView()
                for text in texts {
                    drawn.textStorage?.setAttributedString(sizing.attributed(for:
                        ChatSelectableText(text: text, font: font, color: .labelColor)))
                    for width in widths + widths.reversed() {
                        let size = sizing.size(width: width)
                        check(size.width <= width && size.width > 0 && size.height > 0,
                              "Bubble size escaped proposal: \(size), width=\(width)")
                        drawn.frame = NSRect(origin: .zero, size: size)
                        checkHeight(drawn, "\(String(text.characters).debugDescription), font=\(font.fontName), zoom=\(zoom), proposal=\(width)")
                    }
                }
            }
        }

        let sizing = ChatSelectableText.Coordinator()
        let drag = (0..<98).map { CGFloat(410 - 3 * $0) + 0.5 }
        for text in [AttributedString("Hi"), marked, ChatMarkdownBlocks.format("# Heading\n\n- A wrapped item with `code` and #0044FF\n- Second item"),
                     AttributedString("東京 🦉 e\u{301} and 👩🏽‍💻 more words"), ChatMarkdownBlocks.format("Title\n\n---\n\nAfter")] {
            let view = ChatSelectableText(text: text, font: .systemFont(ofSize: 14), color: .labelColor)
            _ = sizing.attributed(for: view)
            check(sizing.cachedMeasurementCount == 0, "Editing text kept stale resize measurements")
            for width in drag + drag.reversed() {
                let fresh = ChatSelectableText.Coordinator()
                _ = fresh.attributed(for: view)
                check(sizing.size(width: width) == fresh.size(width: width), "Resize changed the measured size at \(width)")
                check(sizing.cachedMeasurementCount <= 8, "Resize kept an unbounded set of widths")
            }
            if text == AttributedString("Hi") {
                check(sizing.cachedMeasurementCount == 1, "An unwrapped line needed a new measurement for each width")
            }
        }

        // SwiftUI must also allocate enough height after its padded, trailing
        // bubble shrinks the representable and after the column is resized.
        for zoom in [1.0, 1.5, 3] {
            let bubble = VStack(alignment: .trailing, spacing: 4) {
                VStack(alignment: .leading, spacing: 6 * zoom) {
                    ChatSelectableText(text: marked, font: .systemFont(ofSize: 13 * zoom), color: .labelColor)
                }
                .padding(.horizontal, 13 * zoom).padding(.vertical, 8 * zoom)
                .background(RoundedRectangle(cornerRadius: 15 * zoom).fill(Color.gray))
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 56)
            let hosting = NSHostingView(rootView: bubble)
            for width in [400.0, 220, 600.5, 300, 900, 260, 400] {
                hosting.frame = NSRect(x: 0, y: 0, width: width, height: 1000)
                hosting.layoutSubtreeIfNeeded()
                let drawn = textViews(hosting)
                check(drawn.count == 1, "Hosted bubble lost its native text view")
                checkHeight(drawn[0], "hosted width=\(width), zoom=\(zoom)")
                check(drawn[0].string == message, "Bubble changed the message")
            }
        }

        // Code takes the width it is offered, gutters included, so a diff
        // line's band reaches the edges of its block.
        let code = NSHostingView(rootView: ChatSelectableText(text: AttributedString("-old\n+new"), font: .monospacedSystemFont(ofSize: 12, weight: .regular),
                                                               color: .labelColor, code: "diff", gutter: 12))
        for width in [400.0, 620] {
            code.frame = NSRect(x: 0, y: 0, width: width, height: 200)
            code.layoutSubtreeIfNeeded()
            let drawn = textViews(code)
            check(drawn.count == 1 && drawn[0].frame.width == width && drawn[0].textContainer?.lineFragmentPadding == 12,
                  "Code did not fill its block at \(width): \(drawn.map(\.frame))")
            checkHeight(drawn[0], "hosted code, width=\(width)")
        }
        print("Selectable bubble sizing and native hosting checks passed")
    }
}
'''

LAYOUT_CASES = r'''
import SwiftUI

struct Item: ChatTranscriptItem {
    var id: String; var kind: String; var text = ""; var route = "codex/sol"
    var time: Double? = nil
    var tool: String? = nil; var summary: String? = nil; var detail: String? = nil
    var isError = false
    var memberID: String? = nil; var memberName: String? = nil
    var agentID: String? = nil; var agentIDs: [String]? = nil
    var changedFiles: [String] = []
}

@main struct Cases {
    static func main() {
        func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }
        let sol = (id: "m1", name: "Sol"), opus = (id: "m2", name: "Opus")
        func tool(_ id: String, _ name: String = "run_shell", member: (id: String, name: String) = sol, route: String = "codex/sol",
                  agent: String? = nil) -> Item {
            Item(id: id, kind: "tool", route: route, tool: name, summary: "Run in /w:\nls", memberID: member.id, memberName: member.name, agentID: agent)
        }
        func reply(_ id: String, _ text: String, member: (id: String, name: String) = sol, route: String = "codex/sol") -> Item {
            Item(id: id, kind: "assistant", text: text, route: route, memberID: member.id, memberName: member.name)
        }
        typealias Segment = ChatTranscriptSegment<Item>

        // Reaction tools only update the target message's chips. Filter them
        // before section grouping, even if another peer reacts first.
        let reaction = tool("reaction", "react_to_message", member: opus)
        let withdrawn = tool("withdrawn", "react_to_message", member: opus)
        let reactedTo = Item(id: "reacted-to", kind: "user", text: "Go")
        check(Segment.outline([reactedTo, reaction, withdrawn]) { _ in false }.map(\.id) == ["reacted-to"],
              "Reaction-only turn left a tool row or speaker header")
        check(Segment.outline([reaction], open: true) { _ in true }.isEmpty,
              "Live reaction tool appeared in the transcript")
        check(Segment.outline([reaction, tool("work-sol"), tool("work-opus", member: opus)]) { _ in false }.map(\.id) ==
              ["speaker-work-sol", "work-sol", "speaker-work-opus", "work-opus"], "Hidden reactor reordered peer sections")
        check(Segment.outline([tool("before-reaction"), reaction, tool("after-reaction")]) { _ in false }.map(\.id) ==
              ["speaker-before-reaction", "fold-before-reaction"], "A pair of calls across a hidden reaction did not fold")
        if case .fold(let pair) = Segment.outline([tool("one"), reaction, tool("two")], isLive: { _ in false })[1].content {
            check(pair.map(\.id) == ["one", "two"], "Reaction padded the Worked fold count")
        } else { fatalError("Expected a two-call fold") }
        check(Segment.outline([reply("peer-reply", "Done", member: opus), reaction, reply("next-reply", "Thanks")]) { _ in false }.map(\.id) ==
              ["speaker-peer-reply", "peer-reply", "speaker-next-reply", "next-reply"], "Peer reaction left duplicate presentation")
        var failedReaction = reaction; failedReaction.id = "failed-reaction"; failedReaction.isError = true
        check(Segment.outline([reactedTo, failedReaction]) { _ in false }.map(\.id) ==
              ["reacted-to", "speaker-failed-reaction", "failed-reaction"], "Failed reaction lost its error row")
        var soloReaction = reaction; soloReaction.memberID = nil; soloReaction.memberName = nil
        check(Segment.outline([reactedTo, soloReaction]) { _ in false }.map(\.id) == ["reacted-to"],
              "Legacy unassigned reaction tool appeared")
        check(reaction.tool == "react_to_message", "Presentation mutated recorded history")

        let clusters = ChatReactionCluster.group([
            ("👍", "dave", "Dave"), ("❤️", "opus", "Opus"), ("👍", "sol", "Sol"), ("👍", "user", "You")
        ])
        check(clusters.map(\.emoji) == ["👍", "❤️"], "Emoji group arrival order changed")
        check(clusters.map(\.label) == ["Dave + 2 more", "Opus"], "First reactor attribution or extra count lost")
        check(clusters[0].caption == "Dave, Sol and You reacted 👍", "Hover omitted reactors")
        check(clusters[0].mine && !clusters[1].mine, "User toggle ownership was inferred from the first reactor")
        let afterWithdrawal = ChatReactionCluster.group([("👍", "sol", "Sol"), ("👍", "user", "You")])
        check(afterWithdrawal[0].label == "Sol + 1 more", "Withdrawing the first reaction kept stale attribution")
        let replaced = ChatReactionCluster.group([("😂", "dave", "Dave"), ("👍", "sol", "Sol")])
        check(replaced.map(\.label) == ["Dave", "Sol"], "Replacing emoji kept stale group attribution")
        check(ChatReactionCluster.group([]).isEmpty, "Empty message invented reactions")
        check(ChatReactionCluster.group([("👍", "user", " ")])[0].label == "You", "Unnamed user attribution")
        check(ChatReactionCluster.group([("👍", "peer", "")])[0].label == "Team member", "Unnamed member attribution")

        var opening = tool("timed-opening"); opening.time = 1791763020
        var later = tool("timed-later"); later.time = 1791763080
        let timedSection = Segment.outline([opening, later]) { _ in false }
        if case .speaker(let first) = timedSection[0].content {
            check(first.time == opening.time, "Header time did not come from section opening")
        } else { fatalError("Timed section lost header") }
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = Date(timeIntervalSince1970: opening.time!)
        check(ChatSectionTime.label(opening.time, now: today, calendar: utc) == "23:57", "Short local section time")
        check(ChatSectionTime.label(opening.time, now: today.addingTimeInterval(86400), calendar: utc)?.contains("2026") == true, "Older section omitted date")
        check(ChatSectionTime.label(nil) == nil && ChatSectionTime.help(nil) == nil, "Legacy section inferred a timestamp")

        // One header per speaker block; empty rounds vanish; tool runs fold
        // across them and across hidden notices; a checkpoint ends the block.
        let items = [
            Item(id: "u1", kind: "user", text: "Go"),
            reply("a1", "  \n"), tool("t1"), reply("a1b", ""), tool("t2", "read_file"), tool("t3", "apply_patch"),
            reply("a2", "Found it."), tool("t4"),
            Item(id: "trim", kind: "notice", text: ChatNotice.contextTrimmed),
            Item(id: "routine", kind: "notice", text: ChatNotice.checkpointPrefix + " Your requested continuation will resume after other members."),
            Item(id: "n1", kind: "notice", text: ChatNotice.checkpointPrefix + " This member did not request continuation; send a message to continue."),
            reply("a3", "", member: opus, route: "claude/opus"), tool("t5", member: opus, route: "claude/opus"),
            tool("d1", "delegate", member: opus, route: "claude/opus", agent: "child"), tool("t6", member: opus, route: "claude/opus"),
        ]
        let segments = Segment.outline(items) { $0.id == "a3" }
        check(segments.map(\.id) == ["u1", "speaker-t1", "fold-t1", "speaker-a2", "a2", "t4", "n1", "speaker-a3", "a3", "t5", "d1", "t6"],
              "Outline order: " + segments.map(\.id).joined(separator: ","))
        check(segments.map(\.spacing) == [.none, .speaker, .header, .speaker, .header, .item, .speaker, .speaker, .header, .item, .item, .item],
              "Speaker and in-block spacing changed")
        if case .fold(let folded) = segments[2].content { check(folded.map(\.id) == ["t1", "t2", "t3"], "Fold lost a step") }
        else { fatalError("Three tool rows across an empty round did not fold") }
        check(segments[6].previousSpeaker?.memberName == "Sol", "Checkpoint does not know whose block it ends")
        check(Segment.outline(items) { _ in false }.contains { $0.id == "a3" } == false, "Empty finished reply still drawn")
        let sameRouteOtherMember = [reply("x1", "One"), reply("x2", "Two", member: opus)]
        check(Segment.outline(sameRouteOtherMember) { _ in false }.filter(\.isSpeaker).count == 2, "Members on one route shared a header")
        let continued = [reply("y1", "One"), tool("y2"), reply("y3", "Two")]
        check(Segment.outline(continued) { _ in false }.filter(\.isSpeaker).count == 2, "Team text reply did not open a section")
        check(Segment.outline([tool("thinkingTool"), reply("thinking", "")]) { $0.id == "thinking" }.filter(\.isSpeaker).count == 1, "Blank live round opened a text section")
        let blankInterleaved = [tool("blank-s"), tool("blank-o", member: opus), reply("blank-live", "")]
        check(Segment.outline(blankInterleaved) { $0.id == "blank-live" }.map(\.id) == ["speaker-blank-s", "blank-s", "blank-live", "speaker-blank-o", "blank-o"], "Blank live placeholder opened an interleaved section")
        check(Segment.outline([reply("first-blank", "")]) { _ in true }.map(\.id) == ["speaker-first-blank", "first-blank"], "First live placeholder lost needed section")
        let soloContinued = continued.map { item -> Item in var item = item; item.memberID = nil; item.memberName = nil; return item }
        check(Segment.outline(soloContinued) { _ in false }.map(\.id) == ["speaker-y1", "y1", "y2", "y3"], "Solo layout changed")

        let interleaved = [tool("s1"), tool("o1", member: opus), tool("s2", "read_file"),
                           tool("o2", member: opus), tool("s3", "search"), reply("sReply", "Partial"),
                           tool("o3", member: opus), tool("s4", "team_status")]
        let grouped = Segment.outline(interleaved, open: true) { $0.id == "sReply" }
        check(grouped.map(\.id) == ["speaker-s1", "fold-s1", "speaker-o1", "fold-o1", "speaker-sReply", "sReply", "s4"], "Interleaved sections lost first-arrival order")
        check(Segment.visibleTail(grouped, limit: 2).map(\.id) == ["speaker-sReply", "sReply", "s4"], "Paged text lost its author header")
        check(Segment.visibleTail(Array(grouped.prefix(4)), limit: 1).map(\.id) == ["speaker-o1", "fold-o1"], "Paged tools lost their member header")
        check(Segment.visibleTail(grouped, limit: 100).map(\.id) == grouped.map(\.id), "Unpaged transcript changed")
        check(Segment.visibleTail([], limit: 100).isEmpty, "Empty transcript paging failed")
        let pagedLive = Segment.visibleTail(grouped, limit: 2, liveEntryIDs: ["o2"])
        check(pagedLive.map(\.id).contains("fold-o1") && pagedLive.map(\.id).contains("speaker-o1"),
              "Live tools outside the visible tail lost their section")
        check(Set(pagedLive.map(\.id)).count == pagedLive.count, "Live paging duplicated a row")
        check(!pagedLive.map(\.id).contains("fold-s1"), "Live paging expanded unrelated old sections")
        if case .fold(let tools) = grouped[1].content { check(tools.map(\.id) == ["s1", "s2", "s3"], "Sol tools crossed sections") }
        else { fatalError("Sol tools did not fold") }
        if case .fold(let tools) = grouped[3].content { check(tools.map(\.id) == ["o1", "o2", "o3"], "Opus tools crossed sections") }
        else { fatalError("Opus tools did not fold") }
        let appended = Segment.outline(interleaved + [tool("o4", member: opus)], open: true) { _ in false }
        check(appended.filter { if case .fold = $0.content { return true }; return false }.map(\.id) == ["fold-s1", "fold-o1"], "Appended tool changed fold identities")
        let boundary = Segment.outline(interleaved + [Item(id: "next", kind: "user"), tool("s5"), tool("o5", member: opus)]) { _ in false }
        check(boundary.suffix(5).map(\.id) == ["next", "speaker-s5", "s5", "speaker-o5", "o5"], "User did not close every member section")
        let noticeBoundary = Segment.outline([tool("nTool"), Item(id: "steer", kind: "notice", text: "Steering"), tool("nNext")]) { _ in false }
        check(noticeBoundary.map(\.id) == ["speaker-nTool", "nTool", "steer", "speaker-nNext", "nNext"], "Notice did not close sections")
        let hiddenBoundary = Segment.outline([tool("hTool"), Item(id: "hidden", kind: "notice", text: ChatNotice.contextTrimmed), tool("hNext")]) { _ in false }
        check(hiddenBoundary.map(\.id) == ["speaker-hTool", "hTool", "speaker-hNext", "hNext"], "Hidden notice did not close sections")
        let four = [tool("f1"), tool("f2", member: opus), tool("f3", member: ("m3", "Grok")),
                    tool("f4", member: ("m4", "Gemini")), tool("f5"), tool("f6", member: opus)]
        check(Segment.outline(four) { _ in false }.map(\.id) == ["speaker-f1", "fold-f1", "speaker-f2", "fold-f2", "speaker-f3", "f3", "speaker-f4", "f4"], "Four members repeated headers")

        // A Team turn that changed files closes with one table of them, after
        // the turn ends: at the next request, or once the Team stops working.
        let diffA = "Applied patch:\nA.swift\nB.swift\n\n--- a/A.swift\n+++ b/A.swift\n@@ -1 +1,2 @@\n-old\n+new\n+more\n"
            + "--- /dev/null\n+++ b/B.swift\n@@ -0,0 +1 @@\n+b\n"
        var p1 = Item(id: "p1", kind: "tool", tool: "apply_patch", summary: "Apply patch:\nUpdate: A.swift\nAdd: B.swift", detail: diffA,
                      memberID: sol.id, memberName: sol.name)
        p1.changedFiles = ["A.swift", "B.swift"]
        var p2 = Item(id: "p2", kind: "tool", route: "claude/opus", tool: "apply_patch", summary: "Apply patch:\nUpdate: A.swift",
                      detail: "Applied patch:\nA.swift\n\n--- a/A.swift\n+++ b/A.swift\n@@ -2 +2 @@\n-more\n+most\n",
                      memberID: opus.id, memberName: opus.name)
        p2.changedFiles = ["A.swift"]
        let teamTurn = [Item(id: "u", kind: "user", text: "Go"), p1, reply("r1", "Done"), p2, Item(id: "u2", kind: "user", text: "Next")]
        check(Segment.outline(teamTurn) { _ in false }.map(\.id) == ["u", "speaker-p1", "p1", "speaker-r1", "r1", "speaker-p2", "p2", "changes-p1", "u2"],
              "Close-out placement: " + Segment.outline(teamTurn) { _ in false }.map(\.id).joined(separator: ","))
        let working = Array(teamTurn.dropLast())
        check(!Segment.outline(working, open: true) { _ in false }.contains { $0.id == "changes-p1" }, "Close-out drawn mid-turn")
        check(Segment.outline(working) { _ in false }.last?.id == "changes-p1", "Finished turn lost its close-out")
        var p3 = p1; p3.id = "p3"; p3.changedFiles = ["C.swift"]
        let reorderedChanges = Segment.outline([p1, p2, p3]) { _ in false }
        if case .changes(let recorded) = reorderedChanges.last!.content {
            check(recorded.map(\.id) == ["p1", "p2", "p3"], "Section grouping reordered turn changes")
        } else { fatalError("Grouped turn lost changes") }
        var solo = p1; solo.memberID = nil; solo.memberName = nil
        check(Segment.outline([teamTurn[0], solo]) { _ in false }.last?.id == "changes-p1", "Solo turn lost its recorded patch totals")
        let changes = ChatTurnChanges.collect([p1, p2])
        check(changes.files.map(\.path) == ["A.swift", "B.swift"], "Changed files: \(changes.files.map(\.path))")
        check(changes.files[0].members == ["Sol", "Opus"], "Members per file")
        check(changes.files[0].added == 3 && changes.files[0].removed == 2, "A.swift counts: \(changes.files[0])")
        check(changes.files[1].added == 1 && changes.files[1].removed == 0, "Created file counts")
        check(changes.added == 4 && changes.removed == 2, "Turn totals")
        check(changes.files[0].diff.contains("+most") && !changes.files[0].diff.contains("+b"), "Diff sections crossed files")

        // Tool rows lead with what was done, not the shared folder.
        let shell = ChatToolDisplay.describe(tool: "run_shell", summary: "Run in /Users/x/BF2:\ngit status --short")
        check(shell == ChatToolDisplay(verb: "Ran", subject: "git status --short", code: true, command: "git status --short"), "Shell row")
        check(ChatToolDisplay.describe(tool: "run_shell", summary: "Run in /w:\ncd a\nmake", live: true).subject == "cd a …", "Multi-line command")
        check(ChatToolDisplay.describe(tool: "run_shell", summary: "Run in /w:\nls", live: true).verb == "Running", "Live verb")
        let edit = ChatToolDisplay.describe(tool: "apply_patch", summary: "Apply patch:\nUpdate: Source/A.swift\nAdd: Source/B.swift → Move to: Source/C.swift")
        check(edit.verb == "Edited" && edit.subject == "A.swift, C.swift", "Patch row: \(edit)")
        check(ChatToolDisplay.describe(tool: "apply_patch", summary: "Apply patch:\nAdd: a\nAdd: b\nAdd: c\nAdd: d\nAdd: e").subject == "a, b, c +2 more", "Many files")
        check(ChatToolDisplay.describe(tool: "apply_patch", summary: "Apply patch:\nAdd: new.py").verb == "Created", "Created")
        check(ChatToolDisplay.describe(tool: "apply_patch", summary: "apply_patch failed") == ChatToolDisplay(verb: "Edited files"), "Failed patch")
        check(ChatToolDisplay.describe(tool: "team_call", summary: "Team call: Sol · rework") == ChatToolDisplay(verb: "Called", subject: "Sol · rework"), "Team call row")
        check(ChatToolDisplay.describe(tool: "delegate", summary: "Continue helper: Add the edge cases") == ChatToolDisplay(verb: "Continued a helper", subject: "Add the edge cases"), "Continued helper row")
        check(ChatToolDisplay.describe(tool: "delegate", summary: "Delegate: Write the parser", live: true) == ChatToolDisplay(verb: "Delegating", subject: "Write the parser"), "Delegate row")
        check(ChatToolDisplay.describe(tool: "team_call", summary: "Team call: Sol · check-in", live: true).verb == "Calling", "Live team call")
        check(ChatToolDisplay.activity(["team_call", "team_call", "run_shell"]) == "2 calls, 1 command", "Team call noun")
        let read = ChatToolDisplay.describe(tool: "read_file", summary: "Read tools/k.py (line 85, limit 175)")
        check(read.subject == "tools/k.py" && read.context == "lines 85–259", "Read range")
        check(ChatToolDisplay.describe(tool: "read_file", summary: "Read k.py (line 1, limit 500)").context == "", "Whole read")
        let search = ChatToolDisplay.describe(tool: "search_files", summary: "Search BF2 for 'water_height' (glob *.py)")
        check(search.subject == "water_height" && search.code && search.context == "in BF2 · *.py", "Search: \(search)")
        check(ChatToolDisplay.describe(tool: "web_search", summary: "Web search: msh format").subject == "msh format", "Web query")
        check(ChatToolDisplay.describe(tool: "web_search", summary: "Web search").subject == "", "Bare web search")
        check(ChatToolDisplay.describe(tool: "mystery", summary: "mystery failed").subject == "", "Unknown tool repeated its name")
        check(ChatToolDisplay.describe(tool: "mystery", summary: "Did a thing\nmore").subject == "Did a thing", "Unknown summary dropped")
        check(ChatToolDisplay.activity(["run_shell", "run_shell", "apply_patch", "read_file", nil, "search_history", "read_history"])
              == "2 commands, 1 edit, 1 read, 1 step, 2 recalls", "Fold activity")
        check(ChatToolDisplay.describe(tool: "blackboard_post", summary: "Pinned schema (risk)")
              == ChatToolDisplay(verb: "Pinned to the Blackboard", subject: "schema (risk)", code: true), "Blackboard post phrasing")
        check(ChatToolDisplay.describe(tool: "blackboard_remove", summary: "Removed schema", live: true).verb == "Removing a Blackboard post", "Live Blackboard removal")
        check(ChatToolDisplay.activity(["blackboard_post", "blackboard_post", "blackboard_read"]) == "2 pins, 1 board read", "Blackboard fold activity")
        // A to-do row reads as progress and the item in hand; its result draws as a checklist.
        check(ChatToolDisplay.describe(tool: "todo_write", summary: "To-dos: 2/5 done\nWrite the parser")
              == ChatToolDisplay(verb: "Updated to-dos", subject: "2/5 done", context: "Write the parser"), "To-do row phrasing")
        check(ChatToolDisplay.describe(tool: "todo_write", summary: "Update shared to-dos", live: true).verb == "Updating shared to-dos", "Live shared to-do row")
        check(ChatToolDisplay.glyph("todo_write") == "todo" && ChatToolDisplay.glyph("todo_read") == "todo", "To-do glyph")
        let checklist = ChatTodoChecklist.parse("Saved your to-dos (1/2 completed).\n- [completed] a: Read (twice)\n- [in_progress by Sol] b: Write")
        check(checklist?.map(\.status) == [.completed, .inProgress] && checklist?.first?.content == "Read (twice)"
              && checklist?.last?.owner == "Sol", "To-do checklist parse")
        check(ChatTodoChecklist.parse("[]") == nil, "Raw text drew as a checklist")
        check(ChatToolDisplay.describe(tool: "blackboard_attach", summary: "Added notes.txt, example.com/spec")
              == ChatToolDisplay(verb: "Added to the Blackboard", subject: "notes.txt, example.com/spec"), "Blackboard attach phrasing")

        // Source links collapse only when the line is exactly the runtime's list.
        let cited = ChatReplySources.split("Body\n\nSources: [A \\[x\\]](<https://www.a.com/p>), [B](<https://b.org/q?x=1>)")
        check(cited.body == "Body" && cited.links.map(\.title) == ["A [x]", "B"] && cited.links.map(\.host) == ["a.com", "b.org"], "Sources split")
        check(ChatReplySources.split("\n\nSources: [A](<https://a.com>)").body == "", "Sources-only reply")
        check(ChatReplySources.split("Sources: [A](<https://a.com>)").links.count == 1, "Leading sources line")
        for literal in ["Body\n\nSources: see the appendix", "Body\n\nSources: [A](<javascript:alert(1)>)",
                        "Inline Sources: [A](<https://a.com>) here", "Body\n\nSources: [A](<https://a.com>) and more"] {
            let kept = ChatReplySources.split(literal)
            check(kept.body == literal && kept.links.isEmpty, "Prose hidden as sources: " + literal)
        }

        // Notices.
        check(ChatNotice.style(ChatNotice.contextTrimmed) == .hidden, "Trim notice shown")
        check(ChatNotice.style("Team stopped. Recorded results are kept.") == .divider, "Plain notice")
        check(ChatNotice.checkpointLine(ChatNotice.checkpointPrefix + " Your requested continuation will resume after other members.", member: "Sol")
              == "Sol reached a checkpoint · continues after the other members", "Checkpoint line")
        check(ChatNotice.checkpointLine(ChatNotice.checkpointPrefix + " This member did not request continuation; send a message to continue.", member: nil)
              == "Checkpoint reached · send a message to continue", "Checkpoint without member")
        // The wording finish_checkpoint writes when the round budget runs out.
        let budget = " The 24-round tool budget was used up. "
        // Continuing later or finishing as planned is routine; the sign-off
        // says so. A pause or a question still marks the transcript.
        check(ChatNotice.style(ChatNotice.checkpointPrefix + budget + "This member's requested continuation will resume after other members.") == .hidden,
              "Routine continuation checkpoint shown")
        check(ChatNotice.style(ChatNotice.checkpointPrefix + budget + "This member finished its contribution.") == .hidden, "Routine finish shown")
        check(ChatNotice.style(ChatNotice.checkpointPrefix + budget + "This member needs your answer before continuing.") == .checkpoint,
              "Question checkpoint hidden")
        check(ChatNotice.style(ChatNotice.checkpointPrefix + budget + "This member paused; send a message to continue from the recorded results.")
              == .checkpoint, "Pause checkpoint hidden")
        check(ChatNotice.checkpointLine(ChatNotice.checkpointPrefix + budget + "This member's requested continuation will resume after other members.", member: "Sol")
              == "Sol reached a checkpoint · round budget used · continues after the other members", "Budget continuation")
        check(ChatNotice.checkpointLine(ChatNotice.checkpointPrefix + budget + "This member finished its contribution.", member: "Opus")
              == "Opus reached a checkpoint · round budget used · contribution finished", "Budget finished")
        check(ChatNotice.checkpointLine(ChatNotice.checkpointPrefix + budget + "This member needs your answer before continuing.", member: "Opus")
              == "Opus reached a checkpoint · round budget used · needs your answer", "Budget question")
        check(ChatNotice.checkpointLine(ChatNotice.checkpointPrefix + budget + "This member paused; send a message to continue from the recorded results.", member: "Muse")
              == "Muse reached a checkpoint · round budget used · send a message to continue", "Budget pause")
        let turn = ChatNotice.turnCheckpointPrefix + budget + "Recorded results are kept; send a message to continue if work remains."
        check(ChatNotice.style(turn) == .checkpoint, "Solo turn checkpoint drawn as a plain divider")
        check(ChatNotice.checkpointLine(turn, member: "GPT 6.1 Sol")
              == "GPT 6.1 Sol reached a checkpoint · round budget used · send a message to continue", "Turn checkpoint")
        check(ChatNotice.checkpointLine(ChatNotice.checkpointPrefix + " Something new happened.", member: "Sol")
              == "Sol reached a checkpoint · Something new happened", "Unknown checkpoint wording lost")

        let failure = ChatNotice.failurePrefix + "5 attempts · connection reset"
        check(ChatNotice.style(failure) == .failure, "Member failure warning hidden")
        check(ChatNotice.failureLine(failure, member: "Opus") == "Opus stopped after 5 attempts · connection reset", "Member failure attribution")
        check(ChatNotice.failureLine(failure, member: nil) == failure, "Missing member lost the warning")
        let failedRows = Segment.outline([Item(id: "failed", kind: "notice", text: failure)], isLive: { _ in false })
        check(failedRows.count == 1, "Member failure lost from outline")

        // Every glyph a row can ask for exists, and the path parser reads the
        // catalogue's curve syntax, including relative curves.
        for name in ["run_shell", "apply_patch", "read_file", "search_files", "web_search", "search_history", "record_decision",
                     "delegate", "team_status", "team_call", "blackboard_post", "blackboard_read", "todo_write", "todo_read", nil] {
            check(ChatToolGlyph.has(ChatToolDisplay.glyph(name)), "Missing glyph for \(name ?? "nil")")
        }
        check(ChatToolGlyph.has("handoff"), "Missing handoff glyph")
        let box = ChatToolGlyph.svg(["M4.9 5.5 19.2 5.2 19 18.6 5.2 18.9Z"]).boundingRect
        check(abs(box.minX - 4.9) < 0.01 && abs(box.maxX - 19.2) < 0.01 && abs(box.maxY - 18.9) < 0.01, "Polyline parsed wrong: \(box)")
        let arc = ChatToolGlyph.svg(["M4.5 16.2C5 9.7 8.2 5.7 12.1 5.7c4.1 0 7.1 4 7.5 10.5"]).boundingRect
        check(abs(arc.maxX - 19.6) < 0.01 && abs(arc.maxY - 16.2) < 0.01 && arc.minY >= 5.6, "Relative curve parsed wrong: \(arc)")
        check(ChatToolGlyph.svg(["M12 8.3V9.9"]).boundingRect.height > 1.5, "Vertical line lost")
        check(ChatToolGlyph.svg(["M1 2Z 3 4"]).isEmpty, "Malformed path data drew a shape")
        print("Transcript outline, tool phrasing, sources, notices and glyph checks passed")
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Native transcript tests need macOS")
class ChatTranscriptTests(unittest.TestCase):
    def test_activity_jump_targets_skip_hidden_reactions(self):
        activity = (Path(__file__).parent / "ChatActivityStrip.swift").read_text()
        # Compile the actual activity model with lightweight records; the
        # unrelated SwiftUI view is covered by the full application build.
        model = activity[activity.index("struct ChatActivity: Identifiable"):activity.index("struct ChatActivityStrip: View")]
        stubs = r'''
import Foundation
struct ChatEntry: ChatTranscriptItem {
    var id: String; var kind: String; var text = ""; var route = "claude/opus"
    var reasoningSummary: String? = nil
    var tool: String? = nil; var summary: String? = nil; var detail: String? = nil
    var isError = false; var memberID: String? = "member"; var memberName: String? = "Opus"
    var contributionID: String? = "run"; var agentID: String? = nil; var agentIDs: [String]? = nil
}
struct ChatTeamSnapshot {
    struct Member {
        var id = "member"; var name = "Opus"; var route = "claude/opus"; var contributionID: String? = "run"
        var status = "working"; var memberStoppedByUser: Bool? = false
        var waitReason: String? = nil; var nextStep = ""
    }
    var enabled = true; var members = [Member()]
}
''' + model
        cases = r'''
import Foundation
@main struct Cases {
    static func main() {
        func check(_ condition: Bool) { precondition(condition) }
        let work = ChatEntry(id: "work", kind: "tool", tool: "read_file")
        let reaction = ChatEntry(id: "reaction", kind: "tool", tool: "react_to_message", detail: "Running…")
        func rows(_ entries: [ChatEntry], _ team: ChatTeamSnapshot?) -> [ChatActivity] {
            ChatActivity.current(entries: entries, team: team, busy: true, liveEntryIDs: ["reaction"], label: { $0 })
        }
        for status in ["working", "continuing", "waiting"] {
            var team = ChatTeamSnapshot(); team.members[0].status = status
            check(rows([work, reaction], team).first?.entryID == "work")
            check(rows([reaction], team).first?.entryID == nil)
            team.members[0].memberStoppedByUser = true
            check(rows([work, reaction], team).first?.entryID == "work")
        }
        check(rows([work, reaction], nil).first?.entryID == "work")
        check(rows([reaction], nil).first?.entryID == nil)
        var failed = reaction; failed.isError = true
        check(rows([work, failed], ChatTeamSnapshot()).first?.entryID == "reaction")
        var largeTeam = ChatTeamSnapshot()
        largeTeam.members = (0..<12).map { index in
            var member = ChatTeamSnapshot.Member(); member.id = "m\(index)"
            member.contributionID = index == 11 ? nil : "run"; return member
        }
        let current = largeTeam.members.map { member in
            ChatEntry(id: "row-" + member.id, kind: "assistant", memberID: member.id, contributionID: member.contributionID)
        }
        var stale = current[0]; stale.id = "old"; stale.contributionID = "previous"
        check(rows(Array(current.reversed()) + [stale], largeTeam).map(\.entryID) == current.map(\.id))
        check(rows([stale], largeTeam).allSatisfy { $0.entryID == nil })
        var codex = ChatEntry(id: "codex", kind: "assistant", route: "codex/gpt-6")
        func activity() -> ChatActivity {
            ChatActivity(id: "codex", name: "Sol", route: codex.route, entry: codex, streaming: true)
        }
        check(activity().verb == "Working…" && activity().providerActivityLine == nil)
        codex.reasoningSummary = "Reading files\n\nChecking the fixture\r\n "
        check(activity().providerActivityLine == "Checking the fixture")
        codex.text = "Tests are green."
        check(activity().verb == "Replying…" && activity().providerActivityLine == nil)
        codex.text = ""; codex.route = "gemini/gpt-lookalike"
        check(activity().verb == "Thinking…" && activity().providerActivityLine == nil)
        let outline = ChatTranscriptSegment<ChatEntry>.outline([work, reaction]) { _ in false }
        check(outline.contains { $0.id == "work" })
        print("Activity reaction jump checks passed")
    }
}
'''
        self.run_native(["ChatTranscriptLayout.swift", "ChatProviderActivity.swift"], cases,
                        "Activity reaction jump checks passed", stubs=stubs)

    def run_native(self, files, cases, marker, stubs=None):
        source = Path(__file__).parent
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            extra = []
            if stubs is not None:
                (root / "Stubs.swift").write_text(stubs)
                extra.append(str(root / "Stubs.swift"))
            (root / "Cases.swift").write_text(cases)
            binary = root / "transcript-tests"
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0", "-module-cache-path", str(root / "cache"),
                *extra, *(str(source / name) for name in files),
                str(root / "Cases.swift"), "-framework", "AppKit", "-framework", "SwiftUI", "-o", str(binary)],
                capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(ran.returncode, 0, ran.stderr)
            self.assertIn(marker, ran.stdout)

    def test_activity_buckets_separate_commands_from_other_work(self):
        source = Path(__file__).parent
        strip = (source / "ChatActivityStrip.swift").read_text()
        shared = (source / "ChatSharedActivity.swift").read_text()
        companion = source.parent / "Packages/ProviderHubRemote/Sources/ProviderHubRemote/CompanionActivity.swift"
        self.assertIn("model.jump(to: entryID)", strip)
        self.assertIn("ChatActivityBuckets.group", strip)
        self.assertIn("enum ChatActivityBuckets", shared)
        self.assertIn("static func group", shared)
        self.assertIn("Running a command", shared)
        self.assertIn("model.jumpToActivity(row.entryID)", companion.read_text())
        cases = r'''
import Foundation
@main struct Cases {
    static func main() {
        let shell = ChatToolDisplay.describe(tool: "run_shell", summary: "Run in /w:\nswift build -c release", live: true)
        let vague = ChatToolDisplay.describe(tool: "run_shell", summary: "shell", live: true)
        let edit = ChatToolDisplay.describe(tool: "apply_patch", summary: "Apply patch:\nUpdate: main.swift", live: true)
        let read = ChatToolDisplay.describe(tool: "read_file", summary: "Read main.swift (line 1, limit 20)", live: true)
        precondition(shell.verb == "Running", shell.verb)
        precondition(vague.verb == "Running a command", vague.verb)
        precondition(edit.verb == "Editing", edit.verb)
        precondition(read.verb == "Reading", read.verb)
        let rows = [
            ChatActivityBuckets.Row(id: "sol", name: "Sol", route: "codex/sol", verb: shell.verb, live: true),
            ChatActivityBuckets.Row(id: "nova", name: "Nova", route: "codex/nova", verb: vague.verb, live: true),
            ChatActivityBuckets.Row(id: "flash", name: "Flash", route: "minimax/flash", verb: edit.verb, live: true),
            ChatActivityBuckets.Row(id: "luna", name: "Luna", route: "codex/luna", verb: read.verb, live: true),
            ChatActivityBuckets.Row(id: "opus", name: "Opus", route: "claude/opus", verb: "Thinking…", live: true),
            ChatActivityBuckets.Row(id: "ivy", name: "Ivy", route: "claude/ivy", verb: "Replying…", live: true),
            ChatActivityBuckets.Row(id: "kit", name: "Kit", route: "codex/kit", verb: "Continuing…", live: true),
            ChatActivityBuckets.Row(id: "rex", name: "Rex", route: "codex/rex", verb: "Stopping…", live: true),
            ChatActivityBuckets.Row(id: "wren", name: "Wren", route: "codex/wren", verb: "Waiting", live: false),
            ChatActivityBuckets.Row(id: "update", name: "Update", route: "codex/update", verb: "Interrupting for your update…", live: true),
        ]
        let buckets = ChatActivityBuckets.group(rows)
        precondition(buckets.map(\.title) == ["Running a command", "Editing", "Reading", "Thinking", "Replying", "Continuing", "Stopping", "Waiting", "Interrupting for your update"], buckets.map(\.title).joined(separator: " | "))
        precondition(buckets[0].participants.map(\.name) == ["Sol", "Nova"])
        precondition(buckets[0].participants.map(\.id) == ["sol", "nova"])
        precondition(buckets[0].live)
        precondition(buckets.first { $0.title == "Waiting" }?.live == false)
        precondition(buckets.first { $0.title == "Editing" }?.participants.map(\.name) == ["Flash"])
        precondition(ChatActivityBuckets.group([]).isEmpty)
        print("Activity buckets keep commands, tools and members apart")
    }
}
'''
        self.run_native(["ChatTranscriptLayout.swift", "ChatToolGlyph.swift", "ChatSharedActivity.swift"], cases,
                        "Activity buckets keep commands, tools and members apart")

    def test_parser_streaming_copy_budgets_and_column_layout(self):
        self.run_native(["ChatFonts.swift", "ChatHues.swift", "ChatMentions.swift", "ChatSharedHexColor.swift", "ChatCodeHighlight.swift", "ChatSelectableText.swift", "ChatTranscriptText.swift"], CASES,
                        "Transcript parser, streaming, copy and layout checks passed", stubs=STUBS)

    def test_selectable_bubble_height_matches_rendered_width(self):
        self.run_native(["ChatFonts.swift", "ChatHues.swift", "ChatMentions.swift", "ChatSharedHexColor.swift", "ChatCodeHighlight.swift", "ChatSelectableText.swift", "ChatTranscriptText.swift"], BUBBLE_CASES,
                        "Selectable bubble sizing and native hosting checks passed", stubs=STUBS)

    def test_outline_tool_phrasing_sources_notices_and_glyphs(self):
        self.run_native(["ChatTranscriptLayout.swift", "ChatToolGlyph.swift"], LAYOUT_CASES,
                        "Transcript outline, tool phrasing, sources, notices and glyph checks passed")

    def test_user_label_waits_for_a_team_transcript(self):
        # A solo chat's bubble opens with the message; only a transcript that
        # asks for it, a Team's, gets the bold label. What is copied and what
        # VoiceOver reads are the same either way.
        rows = (Path(__file__).parent / "ChatTranscriptRows.swift").read_text()
        key = rows.split("private struct ChatLabelsUserKey: EnvironmentKey {", 1)[1].split("}", 1)[0]
        self.assertIn("static let defaultValue = false", key)
        user = rows.split("struct UserRow: View", 1)[1].split("struct AssistantRow: View", 1)[0]
        self.assertIn("@Environment(\\.chatLabelsUser) private var labelsUser", user)
        self.assertIn("guard labels else { return message }", user)
        self.assertIn('AttributedString(title == "You" ? "User:" : title + ":")', user)
        self.assertIn("ChatMessageCopy(text: entry.text, leading: true", user)
        self.assertIn(".accessibilityLabel(title)", user)
        # The Mac transcript asks for it while a Team is on and over turns a
        # Team took before it went off.
        window = (Path(__file__).parent / "ChatTranscript.swift").read_text()
        self.assertIn(".environment(\\.chatLabelsUser, labelsUser)", window)
        self.assertIn("model.team?.enabled == true || model.entries.contains { $0.memberName?.isEmpty == false }", window)


if __name__ == "__main__":
    unittest.main()
