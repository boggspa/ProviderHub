import Foundation

/// The Markdown a model writes in a chat reply, read into blocks and inline
/// runs. Foundation's own parser needs macOS 12 and this app runs on 11, so
/// this is a small reader of its own: the block and inline rules follow
/// CommonMark where a reply relies on them and stay forgiving elsewhere.
/// Fences and table rows follow the iOS companion's grammar, and a single
/// newline inside a paragraph is kept as a line break, as both other shells do.
///
/// `lenient` is for a reply that is still streaming: emphasis, code and a link
/// that have opened on the last line but not closed yet are drawn as if they
/// had, so the text does not flicker between raw marks and styled words.
public enum Markdown {
    public indirect enum Inline: Equatable {
        case text(String)
        case code(String)
        case strong([Inline])
        case emphasis([Inline])
        case strike([Inline])
        /// An empty address is a link whose address has not finished arriving.
        case link([Inline], String)
        case lineBreak
    }

    public enum Alignment: Equatable { case left, center, right }

    public indirect enum Block: Equatable {
        case paragraph([Inline])
        case heading(Int, [Inline])
        case code(language: String, text: String)
        case quote([Block])
        case list(ordered: Bool, start: Int, tight: Bool, items: [[Block]])
        case table(header: [[Inline]], alignments: [Alignment], rows: [[[Inline]]])
        case rule
    }

    /// Past this a reply is shown as written; nothing in a chat is this long.
    static let limit = 256 * 1024

    public static func parse(_ source: String, lenient: Bool = false) -> [Block] {
        guard source.utf8.count <= limit else { return [.paragraph([.text(source)])] }
        let lines = source.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        return blocks(lines, lenient: lenient, depth: 0)
    }

    /// The source cut where one top-level block cannot reach into the next:
    /// at a blank line outside a fence, before a line that starts at the
    /// margin and is not a list item. Parsing the pieces one by one gives the
    /// same blocks as parsing the whole, so a streaming reply only has its
    /// last piece read again.
    public static func sections(_ source: String) -> [String] {
        guard source.utf8.count <= limit else { return [source] }
        var sections: [String] = [], current: [Substring] = [], open: (marker: Character, count: Int)?, blankBefore = false
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = line.hasSuffix("\r") ? String(line.dropLast()) : String(line)
            if let fenced = open {
                current.append(line)
                if let end = fence(text), end.marker == fenced.marker, end.count >= fenced.count, end.info.isEmpty { open = nil }
                blankBefore = false
                continue
            }
            let blank = isBlank(text)
            if blankBefore, !blank, !current.isEmpty, text.first != " ", text.first != "\t", listMarker(text) == nil {
                sections.append(current.joined(separator: "\n"))
                current.removeAll(keepingCapacity: true)
            }
            if let start = fence(text), start.marker == "~" || !start.info.contains("`") { open = (start.marker, start.count) }
            current.append(line)
            blankBefore = blank
        }
        if !current.isEmpty { sections.append(current.joined(separator: "\n")) }
        return sections
    }

    // MARK: Blocks

    private struct ListMarker {
        var ordered: Bool
        var number: Int
        /// Columns to the item's text; continuation lines indent this far.
        var content: Int
        var empty: Bool
    }

    private static func blocks(_ lines: [String], lenient: Bool, depth: Int) -> [Block] {
        var result: [Block] = [], prose: [String] = [], index = 0, tables = 0
        func flush(tail: Bool = false) {
            guard !prose.isEmpty else { return }
            result.append(.paragraph(inlines(prose.joined(separator: "\n"), lenient: lenient && tail)))
            prose.removeAll(keepingCapacity: true)
        }
        while index < lines.count {
            let line = lines[index]
            if isBlank(line) { flush(); index += 1; continue }
            // A backtick info string cannot hold backticks: ```x``` is inline code.
            if let open = fence(line), open.marker == "~" || !open.info.contains("`") {
                flush()
                let indent = leadingSpaces(line)
                let language = String(open.info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first ?? "")
                index += 1
                var code: [String] = [], closed = false
                while index < lines.count {
                    let body = lines[index]
                    index += 1
                    if let end = fence(body), end.marker == open.marker, end.count >= open.count, end.info.isEmpty {
                        closed = true; break
                    }
                    code.append(String(body.dropFirst(min(indent, leadingSpaces(body)))))
                }
                // An unfinished block keeps everything after its opener except
                // the empty line a trailing newline leaves.
                if !closed, code.last?.isEmpty == true { code.removeLast() }
                result.append(.code(language: language, text: code.joined(separator: "\n")))
                continue
            }
            if let (level, text) = heading(line) {
                flush()
                result.append(.heading(level, inlines(text, lenient: lenient && index == lines.count - 1)))
                index += 1; continue
            }
            if isRule(line) { flush(); result.append(.rule); index += 1; continue }
            if quoted(line) != nil, depth < 8 {
                flush()
                var inner: [String] = []
                while index < lines.count, let content = quoted(lines[index]) { inner.append(content); index += 1 }
                result.append(.quote(blocks(inner, lenient: lenient && index == lines.count, depth: depth + 1)))
                continue
            }
            // Inside a paragraph only a bullet, or a list that starts at 1, begins a list.
            if let first = listMarker(line), depth < 8, prose.isEmpty || (!first.empty && (!first.ordered || first.number == 1)) {
                flush()
                var items: [[Block]] = [], tight = true
                while index < lines.count, let marker = listMarker(lines[index]), marker.ordered == first.ordered, !isRule(lines[index]) {
                    var body = [String(lines[index].dropFirst(min(marker.content, lines[index].count)))]
                    index += 1
                    var blanks = 0
                    while index < lines.count {
                        let next = lines[index]
                        if isBlank(next) { blanks += 1; index += 1; continue }
                        let indent = leadingSpaces(next)
                        // Models often indent a nested list by two under "1. ".
                        let nested = indent >= 2 && indent < marker.content && listMarker(String(next.dropFirst(indent))) != nil
                        if indent >= marker.content || nested {
                            if blanks > 0 { body.append(contentsOf: Array(repeating: "", count: blanks)); blanks = 0 }
                            body.append(String(next.dropFirst(min(indent, marker.content))))
                            index += 1; continue
                        }
                        if blanks == 0, listMarker(next) == nil, !startsBlock(next) {
                            body.append(next.trimmingCharacters(in: .whitespaces))
                            index += 1; continue
                        }
                        break
                    }
                    let more = index < lines.count && listMarker(lines[index])?.ordered == first.ordered && !isRule(lines[index])
                    if blanks > 0, more { tight = false }
                    items.append(blocks(body, lenient: lenient && index == lines.count, depth: depth + 1))
                    if blanks > 0, !more { break }
                }
                result.append(.list(ordered: first.ordered, start: first.number, tight: tight, items: items))
                continue
            }
            if tables < 16, index + 1 < lines.count, let header = cells(line), let separators = cells(lines[index + 1]),
               header.count <= 12, header.count == separators.count, separators.allSatisfy(isDelimiter) {
                flush(); index += 2
                var rows: [[String]] = []
                // A row wider than the header ends the table, as on the desktop,
                // so its text stays visible instead of losing the extra cells.
                while index < lines.count, rows.count < 128, let row = cells(lines[index]), row.count <= header.count {
                    rows.append(row + Array(repeating: "", count: header.count - row.count))
                    index += 1
                }
                let tail = lenient && index == lines.count
                result.append(.table(header: header.map { inlines($0) }, alignments: separators.map(alignment),
                                     rows: rows.enumerated().map { number, row in
                                         row.map { inlines($0, lenient: tail && number == rows.count - 1) }
                                     }))
                tables += 1; continue
            }
            prose.append(line.trimmingCharacters(in: .whitespaces))
            index += 1
        }
        flush(tail: true)
        return result
    }

    private static func isBlank(_ line: String) -> Bool { line.allSatisfy { $0 == " " || $0 == "\t" } }
    private static func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for character in line {
            if character == " " { count += 1 } else if character == "\t" { count += 4 } else { break }
        }
        return count
    }

    /// Up to three spaces of indentation, then the line; nil for an indented one.
    private static func unindented(_ line: String) -> Substring? {
        let spaces = line.prefix(while: { $0 == " " }).count
        guard spaces <= 3, !line.hasPrefix("\t") else { return nil }
        return line.dropFirst(spaces)
    }

    private static func fence(_ line: String) -> (marker: Character, count: Int, info: String)? {
        guard let value = unindented(line), let first = value.first, first == "`" || first == "~" else { return nil }
        let count = value.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        return (first, count, value.dropFirst(count).trimmingCharacters(in: .whitespaces))
    }

    private static func heading(_ line: String) -> (Int, String)? {
        guard let value = unindented(line) else { return nil }
        let count = value.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(count) else { return nil }
        let rest = value.dropFirst(count)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        // A closing run of hashes is decoration, not text.
        if let last = text.lastIndex(where: { $0 != "#" }), text[last] == " ", text.hasSuffix("#") {
            text = String(text[...last]).trimmingCharacters(in: .whitespaces)
        } else if text.allSatisfy({ $0 == "#" }) { text = "" }
        return (count, text)
    }

    private static func isRule(_ line: String) -> Bool {
        guard let value = unindented(line), let first = value.first, first == "-" || first == "*" || first == "_" else { return false }
        var count = 0
        for character in value {
            if character == first { count += 1 } else if character != " " && character != "\t" { return false }
        }
        return count >= 3
    }

    private static func quoted(_ line: String) -> String? {
        guard let value = unindented(line), value.first == ">" else { return nil }
        let rest = value.dropFirst()
        return String(rest.first == " " ? rest.dropFirst() : rest)
    }

    private static func listMarker(_ line: String) -> ListMarker? {
        guard let value = unindented(line), let first = value.first else { return nil }
        let indent = line.count - value.count
        func gap(_ rest: Substring) -> Int? {
            if rest.isEmpty { return 1 }
            guard rest.first == " " || rest.first == "\t" else { return nil }
            let spaces = rest.prefix(while: { $0 == " " }).count
            return (1...4).contains(spaces) ? spaces : 1
        }
        if first == "-" || first == "*" || first == "+" {
            let rest = value.dropFirst()
            guard let spaces = gap(rest) else { return nil }
            return ListMarker(ordered: false, number: 1, content: indent + 1 + spaces, empty: isBlank(String(rest)))
        }
        let digits = value.prefix(while: { $0.isASCII && $0.isNumber })
        guard (1...9).contains(digits.count), let number = Int(digits) else { return nil }
        let after = value.dropFirst(digits.count)
        guard let delimiter = after.first, delimiter == "." || delimiter == ")" else { return nil }
        let rest = after.dropFirst()
        guard let spaces = gap(rest) else { return nil }
        return ListMarker(ordered: true, number: number, content: indent + digits.count + 1 + spaces, empty: isBlank(String(rest)))
    }

    private static func startsBlock(_ line: String) -> Bool {
        fence(line) != nil || heading(line) != nil || isRule(line) || quoted(line) != nil
    }

    /// Unescaped pipes outside matching backtick runs split columns. An
    /// escaped pipe is cell text, inside code spans too, so `a\|b` is one cell
    /// reading a|b; other escapes stay for the inline reader.
    private static func cells(_ line: String) -> [String]? {
        guard let value = unindented(line), value.first != ">" else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        let characters = Array(trimmed)
        var parts: [String] = [], part = "", codeRun: Int?
        var index = 0, pipe = false, lastWasPipe = false
        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count {
                if characters[index + 1] != "|" { part.append(character) }
                part.append(characters[index + 1]); index += 2; lastWasPipe = false
            } else if character == "`" {
                var end = index + 1
                while end < characters.count, characters[end] == "`" { end += 1 }
                let count = end - index
                if codeRun == count { codeRun = nil } else if codeRun == nil { codeRun = count }
                part += String(repeating: "`", count: count); index = end; lastWasPipe = false
            } else if character == "|", codeRun == nil {
                parts.append(part.trimmingCharacters(in: .whitespaces)); part = ""
                pipe = true; lastWasPipe = true; index += 1
            } else {
                part.append(character); index += 1; lastWasPipe = false
            }
        }
        guard pipe, codeRun == nil else { return nil }
        parts.append(part.trimmingCharacters(in: .whitespaces))
        if trimmed.hasPrefix("|") { parts.removeFirst() }
        if lastWasPipe, !parts.isEmpty { parts.removeLast() }
        return parts.isEmpty ? nil : parts
    }

    private static func isDelimiter(_ cell: String) -> Bool {
        let clean = cell.replacingOccurrences(of: ":", with: "")
        return clean.count >= 3 && clean.allSatisfy { $0 == "-" }
    }

    private static func alignment(_ cell: String) -> Alignment {
        cell.hasSuffix(":") ? (cell.hasPrefix(":") ? .center : .right) : .left
    }

    // MARK: Inline

    private enum Node {
        case inline(Inline)
        case run(mark: Character, count: Int, opens: Bool, closes: Bool, line: Int)
    }

    public static func inlines(_ source: String, lenient: Bool = false) -> [Inline] {
        let characters = Array(source)
        var nodes: [Node] = [], text = "", index = 0, line = 0
        let lastLine = characters.filter { $0 == "\n" }.count
        func flush() { if !text.isEmpty { nodes.append(.inline(.text(text))); text = "" } }
        func isSpace(_ character: Character?) -> Bool { character.map { $0.isWhitespace } ?? true }
        func isMark(_ character: Character?) -> Bool { character.map { $0.isPunctuation || $0.isSymbol } ?? false }

        while index < characters.count {
            let character = characters[index]
            switch character {
            case "\\":
                if index + 1 < characters.count, characters[index + 1].isASCII,
                   characters[index + 1].isPunctuation || characters[index + 1].isSymbol {
                    text.append(characters[index + 1]); index += 2
                } else { text.append(character); index += 1 }
            case "\n":
                flush(); nodes.append(.inline(.lineBreak)); line += 1; index += 1
            case "`":
                var end = index
                while end < characters.count, characters[end] == "`" { end += 1 }
                let count = end - index
                var close = end, found = -1
                while close < characters.count {
                    guard characters[close] == "`" else { close += 1; continue }
                    var stop = close
                    while stop < characters.count, characters[stop] == "`" { stop += 1 }
                    if stop - close == count { found = close; break }
                    close = stop
                }
                if found >= 0 {
                    flush(); nodes.append(.inline(.code(codeSpan(characters[end..<found])))); index = found + count
                } else if lenient, line == lastLine, end < characters.count {
                    flush(); nodes.append(.inline(.code(String(characters[end...])))); index = characters.count
                } else { text += String(repeating: "`", count: count); index = end }
            case "!" where index + 1 < characters.count && characters[index + 1] == "[":
                if let link = bracketed(characters, from: index + 1, lenient: lenient) {
                    flush(); nodes.append(.inline(link.inline)); index = link.end
                } else { text.append(character); index += 1 }
            case "[":
                if let link = bracketed(characters, from: index, lenient: lenient) {
                    flush(); nodes.append(.inline(link.inline)); index = link.end
                } else { text.append(character); index += 1 }
            case "<":
                if let close = characters[index...].firstIndex(of: ">"), close - index <= 2048 {
                    let address = String(characters[(index + 1)..<close])
                    if isWebAddress(address), !address.contains(" ") {
                        flush(); nodes.append(.inline(.link([.text(address)], address))); index = close + 1; break
                    }
                }
                text.append(character); index += 1
            case "h" where isSpace(index > 0 ? characters[index - 1] : nil) || isMark(index > 0 ? characters[index - 1] : nil):
                var end = index
                while end < characters.count, !characters[end].isWhitespace, characters[end] != "<", characters[end] != "`" { end += 1 }
                var address = String(characters[index..<end])
                guard isWebAddress(address), address.count > 10 else { text.append(character); index += 1; break }
                // Sentence punctuation after an address is not part of it.
                while let last = address.last, ".,;:!?*_~\"'".contains(last) ||
                        (last == ")" && address.filter({ $0 == "(" }).count < address.filter({ $0 == ")" }).count) {
                    address.removeLast()
                }
                flush(); nodes.append(.inline(.link([.text(address)], address))); index += address.count
            case "*", "_", "~":
                var end = index
                while end < characters.count, characters[end] == character { end += 1 }
                let count = end - index
                let before = index > 0 ? characters[index - 1] : nil, after = end < characters.count ? characters[end] : nil
                let left = !isSpace(after) && (!isMark(after) || isSpace(before) || isMark(before))
                let right = !isSpace(before) && (!isMark(before) || isSpace(after) || isMark(after))
                if character == "~", count != 2 { text += String(repeating: "~", count: count); index = end; break }
                flush()
                if character == "_" {
                    nodes.append(.run(mark: character, count: count, opens: left && (!right || isMark(before)),
                                      closes: right && (!left || isMark(after)), line: line))
                } else {
                    nodes.append(.run(mark: character, count: count, opens: left, closes: right, line: line))
                }
                index = end
            default:
                text.append(character); index += 1
            }
        }
        flush()
        return emphasised(nodes, lenient: lenient, lastLine: lastLine)
    }

    private static func isWebAddress(_ text: String) -> Bool {
        (text.hasPrefix("https://") || text.hasPrefix("http://")) && URL(string: text)?.host != nil
    }

    private static func codeSpan(_ characters: ArraySlice<Character>) -> String {
        var text = String(characters).replacingOccurrences(of: "\n", with: " ")
        if text.hasPrefix(" "), text.hasSuffix(" "), text.contains(where: { $0 != " " }) {
            text = String(text.dropFirst().dropLast())
        }
        return text
    }

    /// `[label](address "title")` starting at the bracket.
    private static func bracketed(_ characters: [Character], from start: Int, lenient: Bool) -> (inline: Inline, end: Int)? {
        var depth = 0, index = start, close = -1
        while index < characters.count {
            let character = characters[index]
            if character == "\\" { index += 2; continue }
            if character == "`" {
                var end = index
                while end < characters.count, characters[end] == "`" { end += 1 }
                let run = end - index
                var search = end, matched = false
                while search < characters.count {
                    guard characters[search] == "`" else { search += 1; continue }
                    var stop = search
                    while stop < characters.count, characters[stop] == "`" { stop += 1 }
                    if stop - search == run { index = stop; matched = true; break }
                    search = stop
                }
                if !matched { index = end }
                continue
            }
            if character == "[" { depth += 1 } else if character == "]" { depth -= 1; if depth == 0 { close = index; break } }
            if character == "\n", index + 1 < characters.count, characters[index + 1] == "\n" { return nil }
            index += 1
        }
        guard close > start, close + 1 < characters.count, characters[close + 1] == "(" else { return nil }
        let label = inlines(String(characters[(start + 1)..<close]))
        var cursor = close + 2, address = "", parens = 0, finished = false
        if cursor < characters.count, characters[cursor] == "<" {
            guard let end = characters[cursor...].firstIndex(of: ">") else {
                return lenient ? (.link(label, ""), characters.count) : nil
            }
            address = String(characters[(cursor + 1)..<end]); cursor = end + 1
        } else {
            while cursor < characters.count {
                let character = characters[cursor]
                if character == "\\", cursor + 1 < characters.count { address.append(characters[cursor + 1]); cursor += 2; continue }
                if character.isWhitespace { break }
                if character == "(" { parens += 1 } else if character == ")" {
                    if parens == 0 { break }
                    parens -= 1
                }
                address.append(character); cursor += 1
            }
        }
        while cursor < characters.count, characters[cursor] == " " { cursor += 1 }
        if cursor < characters.count, characters[cursor] == "\"" || characters[cursor] == "'" {
            let quote = characters[cursor]
            if let end = characters[(cursor + 1)...].firstIndex(of: quote) { cursor = end + 1 }
            while cursor < characters.count, characters[cursor] == " " { cursor += 1 }
        }
        if cursor < characters.count, characters[cursor] == ")" { finished = true; cursor += 1 }
        guard finished else { return lenient && cursor >= characters.count ? (.link(label, ""), characters.count) : nil }
        return (.link(label, address), cursor)
    }

    /// CommonMark's delimiter pass: the nearest opener of the same mark closes
    /// first, a run of two or more is strong, and what never closes is text.
    private static func emphasised(_ input: [Node], lenient: Bool, lastLine: Int) -> [Inline] {
        var nodes = input
        func flatten(_ slice: ArraySlice<Node>) -> [Inline] {
            var result: [Inline] = []
            for node in slice {
                let next: Inline
                switch node {
                case .inline(let inline): next = inline
                case .run(let mark, let count, _, _, _): next = .text(String(repeating: String(mark), count: count))
                }
                if case .text(let addition) = next, case .text(let existing)? = result.last {
                    result[result.count - 1] = .text(existing + addition)
                } else { result.append(next) }
            }
            return result
        }
        func wrap(_ mark: Character, _ use: Int, _ inner: [Inline]) -> Inline {
            mark == "~" ? .strike(inner) : use == 2 ? .strong(inner) : .emphasis(inner)
        }
        var index = 0
        while index < nodes.count {
            guard case .run(let mark, let count, let closerOpens, true, let line) = nodes[index] else { index += 1; continue }
            var opener = index - 1, found = -1
            while opener >= 0 {
                if case .run(let other, let openerCount, true, let openerCloses, _) = nodes[opener], other == mark {
                    let odd = mark != "~" && (openerCloses || closerOpens) && (openerCount + count) % 3 == 0
                        && !(openerCount % 3 == 0 && count % 3 == 0)
                    if !odd { found = opener; break }
                }
                opener -= 1
            }
            guard found >= 0, case .run(_, let openerCount, _, let openerCloses, let openerLine) = nodes[found] else { index += 1; continue }
            let use = mark == "~" ? 2 : (count >= 2 && openerCount >= 2 ? 2 : 1)
            let inner = flatten(nodes[(found + 1)..<index])
            nodes.replaceSubrange((found + 1)..<index, with: [.inline(wrap(mark, use, inner))])
            var closer = found + 2
            if openerCount - use > 0 {
                nodes[found] = .run(mark: mark, count: openerCount - use, opens: true, closes: openerCloses, line: openerLine)
            } else { nodes.remove(at: found); closer -= 1 }
            if count - use > 0 {
                nodes[closer] = .run(mark: mark, count: count - use, opens: closerOpens, closes: true, line: line)
                index = closer
            } else { nodes.remove(at: closer); index = closer }
        }
        if lenient {
            // What opened on the last line and has not closed yet runs to the end.
            var open = nodes.count - 1
            while open >= 0 {
                if case .run(let mark, let count, true, _, let line) = nodes[open], line == lastLine, open < nodes.count - 1 {
                    let inner = flatten(nodes[(open + 1)...])
                    var wrapped = wrap(mark, min(count, 2), inner)
                    if mark != "~", count >= 3 { wrapped = .emphasis([wrapped]) }
                    nodes.replaceSubrange(open..., with: [.inline(wrapped)])
                }
                open -= 1
            }
        }
        return flatten(nodes[...])
    }

    /// The words alone, for measuring and for accessibility.
    public static func plain(_ inlines: [Inline]) -> String {
        inlines.map { inline -> String in
            switch inline {
            case .text(let text), .code(let text): return text
            case .strong(let inner), .emphasis(let inner), .strike(let inner), .link(let inner, _): return plain(inner)
            case .lineBreak: return "\n"
            }
        }.joined()
    }
}
