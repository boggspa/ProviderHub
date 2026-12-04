import AppKit
import SwiftUI

/// A Team member an `@Name` tag can address, with the accent its tag wears.
struct ChatMentionTarget: Identifiable, Equatable {
    var id: String
    var name: String
    var route: String
    var accent: NSColor = .secondaryLabelColor
    /// The accent follows the route, so identity is enough, compared
    /// literally: Swift's `==` equates canonically equivalent strings, but a
    /// tag reads a name as written, so a rename between two encodings of one
    /// name must repaint the composer.
    static func == (lhs: Self, rhs: Self) -> Bool {
        ChatMentions.same(lhs.id, rhs.id) && ChatMentions.same(lhs.name, rhs.name) && ChatMentions.same(lhs.route, rhs.route)
    }
}

/// One tag the worker resolved and routed, in UTF-16 units of the sent text.
/// Name and route are kept as sent, so a later rename or model change never
/// recolours an earlier message. A malformed record decodes as one that marks
/// nothing, so it can never cost the transcript its other entries.
struct ChatMention: Decodable, Equatable {
    var id = "", name = "", route = ""
    var start = -1, length = 0

    init(id: String, name: String, route: String, start: Int, length: Int) {
        self.id = id; self.name = name; self.route = route; self.start = start; self.length = length
    }

    private enum CodingKeys: String, CodingKey { case id, name, route, start, length }
    init(from decoder: Decoder) throws {
        guard let row = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        id = (try? row.decode(String.self, forKey: .id)) ?? ""
        name = (try? row.decode(String.self, forKey: .name)) ?? ""
        route = (try? row.decode(String.self, forKey: .route)) ?? ""
        start = (try? row.decode(Int.self, forKey: .start)) ?? -1
        length = (try? row.decode(Int.self, forKey: .length)) ?? 0
    }
}

/// A provider accent as plain sRGB components, so an attributed string that
/// carries one compares equal across renders and the measured size is reused.
struct ChatMentionTint: Hashable {
    var red: Double, green: Double, blue: Double
    init(_ color: NSColor) {
        let rgb = color.usingColorSpace(.sRGB) ?? .secondaryLabelColor.usingColorSpace(.sRGB) ?? .gray
        red = Double(rgb.redComponent); green = Double(rgb.greenComponent); blue = Double(rgb.blueComponent)
    }
    var color: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
}

/// Marks a recorded `@Name` tag in transcript text with its member's accent.
enum ChatMentionAttribute: AttributedStringKey {
    typealias Value = ChatMentionTint
    static let name = "ProviderHub.ChatMention"
}

/// `@Name` tags in a Team message: the composer's tint, its list, and the
/// chips each send carries.
///
/// The composer is the only resolver. It resolves tags as they are typed, and
/// every chip it draws is sent as the routing record, so a tinted tag is always
/// the member the message reaches and an untinted one is plain text. The worker
/// (chat_team.claimed) never reads the text for tags: it keeps a chip while its
/// member is still in the Team under exactly the name and model it was drawn
/// with, over text that reads `@` and that name, and refuses the message
/// otherwise.
/// A tag starts the text or follows whitespace, an opening bracket or quote, a
/// comma, semicolon or asterisk, so an email address or a URL path never
/// addresses anyone. It names a member whole, longest name first, and ends
/// before a letter, digit, mark or underscore. It reads the name as written,
/// except that ASCII letters may differ in case. No Unicode case or
/// normalization table takes part, so the worker checks a chip exactly as it
/// was drawn, whatever Unicode version either side has. A name two members
/// share that way, and anything in a fenced block or a one-line backtick span,
/// addresses nobody. Offsets are UTF-16, as NSString and the worker count them.
enum ChatMentions {
    struct Match: Equatable {
        var target: ChatMentionTarget
        var range: NSRange
        /// The chip as sent: the routing record the worker checks and keeps.
        var wire: [String: Any] {
            ["id": target.id, "name": target.name, "route": target.route, "start": range.location, "length": range.length]
        }
    }

    /// A long message records its first 64 tags plus each member's first tag.
    static let recorded = 64
    /// Besides space separators: the controls and punctuation chat_team.py
    /// lists, spelled out rather than taken from a Foundation set, whose
    /// whitespace includes U+200B where Python's categories do not.
    private static let openers = Set("\t\n\u{0B}\u{0C}\r\u{85}([{\"'\u{201C}\u{2018},;*".unicodeScalars)

    static func resolve(_ text: String, members: [ChatMentionTarget]) -> [Match] {
        guard hasByte(text, 0x40) else { return [] }
        let string = text as NSString
        let length = string.length
        let roster = addressable(members).map { ($0, $0.name.utf16.map(folded)) }.sorted { $0.1.count > $1.1.count }
        guard !roster.isEmpty else { return [] }
        var units = [unichar](repeating: 0, count: length)
        string.getCharacters(&units, range: NSRange(location: 0, length: length))
        let code = (hasByte(text, 0x60) || hasByte(text, 0x7E)) ? codeRanges(units) : []
        var matches: [Match] = [], seen = Set<String>(), next = 0, c = 0
        while next < length {
            var at = next
            while at < length, units[at] != 0x40 { at += 1 }
            guard at < length else { break }
            next = at + 1
            while c < code.count, NSMaxRange(code[c]) <= at { c += 1 }
            if c < code.count, code[c].location <= at {
                next = NSMaxRange(code[c])
                continue
            }
            guard at == 0 || opens(scalar(endingAt: at, in: units)) else { continue }
            for (member, name) in roster {
                let end = at + 1 + name.count
                guard end <= length, readsFolded(units, at: at + 1, name),
                      end == length || !continuesName(scalar(startingAt: end, in: units)) else { continue }
                if matches.count < recorded || !seen.contains(member.id) {
                    matches.append(Match(target: member, range: NSRange(location: at, length: name.count + 1)))
                    seen.insert(member.id)
                }
                next = end
                break
            }
        }
        return matches
    }

    /// A sent message as the transcript draws it, each recorded tag marked
    /// with its member's accent. A tag is marked only where the text still
    /// reads `@` and the name it was recorded with.
    static func marked(_ text: String, mentions: [ChatMention], accent: (String) -> Color) -> AttributedString {
        var marked = AttributedString(text)
        let string = text as NSString
        for mention in mentions {
            // Bounds first, without overflow: a record may come from a damaged file.
            let name = Array(mention.name.utf16)
            guard !name.isEmpty, mention.start >= 0, mention.length == name.count + 1, mention.start <= string.length,
                  mention.length <= string.length - mention.start, string.character(at: mention.start) == 0x40,
                  reads(string, at: mention.start + 1, name) else { continue }
            let range = NSRange(location: mention.start, length: mention.length)
            guard let bounds = Range(display(range, in: string), in: text), let span = Range(bounds, in: marked) else { continue }
            marked[span][ChatMentionAttribute.self] = ChatMentionTint(NSColor(accent(mention.route)))
        }
        return marked
    }

    /// A tag as drawn: whole characters, so a name ending inside a composed
    /// character (`@👍` before a skin tone) takes the whole of it.
    static func display(_ range: NSRange, in string: NSString) -> NSRange {
        string.rangeOfComposedCharacterSequences(for: range)
    }

    /// The tag being typed just before the caret: the `@` offset and the
    /// partial name after it, while no whitespace has been typed, the `@`
    /// follows an opener and it is not in code. The list closes at a space.
    static func typing(_ text: String, caret: Int) -> (start: Int, query: String)? {
        guard caret > 0, hasByte(text, 0x40) else { return nil }
        let string = text as NSString
        guard caret <= string.length else { return nil }
        var index = caret
        while index > 0, caret - index <= 60 {
            let unit = string.character(at: index - 1)
            if unit == 0x40 {
                let at = index - 1
                guard at == 0 || opens(scalar(endingAt: at, in: string)),
                      !isInCode(text, string: string, at: at) else { return nil }
                return (at, string.substring(with: NSRange(location: index, length: caret - index)))
            }
            if let scalar = Unicode.Scalar(unit), CharacterSet.whitespacesAndNewlines.contains(scalar) { return nil }
            index -= 1
        }
        return nil
    }

    /// Members whose names start with the query, then those containing it.
    /// Only suggestions, so case and accents fold the Unicode way; choosing
    /// one inserts the name exactly, which always reads as its tag.
    static func candidates(_ query: String, members: [ChatMentionTarget]) -> [ChatMentionTarget] {
        let named = addressable(members), key = fold(query)
        guard !key.isEmpty else { return named }
        let leading = named.filter { fold($0.name).hasPrefix(key) }
        return leading + named.filter { !leading.contains($0) && fold($0.name).contains(key) }
    }

    /// Fenced blocks (``` or ~~~) and backtick spans on one line, in order.
    static func codeRanges(_ string: NSString) -> [NSRange] {
        let length = string.length
        guard length > 0 else { return [] }
        var units = [unichar](repeating: 0, count: length)
        string.getCharacters(&units, range: NSRange(location: 0, length: length))
        return codeRanges(units)
    }

    private static func codeRanges(_ units: [unichar]) -> [NSRange] {
        let length = units.count
        var ranges: [NSRange] = [], fence: (mark: unichar, run: Int, start: Int)?, start = 0
        while start <= length {
            var end = start
            var hasBacktick = false
            while end < length {
                let unit = units[end]
                if unit == 0x0A { break }
                if unit == 0x60 { hasBacktick = true }
                end += 1
            }
            let lineEnd = end < length ? end + 1 : length
            let mark = fenceMark(units, from: start, to: end)
            if let open = fence {
                if let mark, mark.mark == open.mark, mark.run >= open.run {
                    ranges.append(NSRange(location: open.start, length: lineEnd - open.start)); fence = nil
                }
            } else if let mark {
                fence = (mark.mark, mark.run, start)
            } else if hasBacktick {
                ranges += inlineCode(units, from: start, to: end)
            }
            if end == length { break }
            start = lineEnd
        }
        if let open = fence { ranges.append(NSRange(location: open.start, length: length - open.start)) }
        return ranges
    }

    /// True when `location` sits inside a fenced block or a one-line backtick span.
    /// Scans only through the end of `location`'s line, skipping inline spans on earlier lines.
    private static func isInCode(_ text: String, string: NSString, at location: Int) -> Bool {
        guard hasByte(text, 0x60) || hasByte(text, 0x7E) else { return false }
        let length = string.length
        guard location >= 0, location < length else { return false }
        let nextNewline = string.range(of: "\n", options: .literal, range: NSRange(location: location, length: length - location)).location
        let prefixLength = nextNewline == NSNotFound ? length : nextNewline + 1
        let prefixRange = NSRange(location: 0, length: prefixLength)
        var units = [unichar](repeating: 0, count: prefixLength)
        string.getCharacters(&units, range: prefixRange)
        var fence: (mark: unichar, run: Int)?, start = 0
        while start < prefixLength {
            var end = start
            while end < prefixLength, units[end] != 0x0A { end += 1 }
            let lineEnd = end < prefixLength ? end + 1 : prefixLength
            let mark = fenceMark(units, from: start, to: end)
            if location < lineEnd {
                if fence != nil || mark != nil { return true }
                return inlineCode(units, from: start, to: end).contains { NSLocationInRange(location, $0) }
            }
            if let open = fence {
                if let mark, mark.mark == open.mark, mark.run >= open.run { fence = nil }
            } else if let mark {
                fence = mark
            }
            start = lineEnd
        }
        return false
    }

    private static func fenceMark(_ units: [unichar], from start: Int, to end: Int) -> (mark: unichar, run: Int)? {
        var index = start
        while index < end, units[index] == 0x20 { index += 1 }
        guard index < end else { return nil }
        let mark = units[index]
        guard mark == 0x60 || mark == 0x7E else { return nil }
        var run = index
        while run < end, units[run] == mark { run += 1 }
        return run - index >= 3 ? (mark, run - index) : nil
    }

    private static func inlineCode(_ units: [unichar], from start: Int, to end: Int) -> [NSRange] {
        var runs: [(at: Int, length: Int)] = [], index = start
        while index < end {
            guard units[index] == 0x60 else { index += 1; continue }
            var run = index
            while run < end, units[run] == 0x60 { run += 1 }
            runs.append((index, run - index)); index = run
        }
        var spans: [NSRange] = [], k = 0
        while k < runs.count {
            guard let close = runs.indices.dropFirst(k + 1).first(where: { runs[$0].length == runs[k].length }) else { k += 1; continue }
            spans.append(NSRange(location: runs[k].at, length: runs[close].at + runs[close].length - runs[k].at)); k = close + 1
        }
        return spans
    }

    /// Two strings with the same UTF-16 units. Swift's `==` treats canonically
    /// equivalent strings as equal; a tag never does.
    static func same(_ a: String, _ b: String) -> Bool { a.utf16.elementsEqual(b.utf16) }

    /// Whether the text at `location` reads `name`: ASCII letters in either
    /// case, every other UTF-16 unit exactly, as chat_team._tag_units compares.
    /// The caller keeps `location + name.count` inside the string.
    private static func reads(_ string: NSString, at location: Int, _ name: [UInt16]) -> Bool {
        for (offset, unit) in name.enumerated() where folded(string.character(at: location + offset)) != folded(unit) { return false }
        return true
    }

    private static func readsFolded(_ units: [unichar], at location: Int, _ foldedName: [UInt16]) -> Bool {
        for (offset, unit) in foldedName.enumerated() where folded(units[location + offset]) != unit { return false }
        return true
    }

    private static func hasByte(_ text: String, _ byte: UInt8) -> Bool {
        text.utf8.withContiguousStorageIfAvailable { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return false }
            return memchr(base, Int32(byte), buffer.count) != nil
        } ?? text.utf8.contains(byte)
    }

    private static func folded(_ unit: UInt16) -> UInt16 { (0x41...0x5A).contains(unit) ? unit + 0x20 : unit }

    /// Members whose names no other member shares by that comparison, in roster order.
    private static func addressable(_ members: [ChatMentionTarget]) -> [ChatMentionTarget] {
        var counts: [[UInt16]: Int] = [:]
        for member in members { counts[member.name.utf16.map(folded), default: 0] += 1 }
        return members.filter { counts[$0.name.utf16.map(folded)] == 1 }
    }

    private static func fold(_ text: String) -> String { text.folding(options: .caseInsensitive, locale: nil) }

    private static func opens(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar else { return false }
        switch scalar.properties.generalCategory {
        case .spaceSeparator, .lineSeparator, .paragraphSeparator: return true
        default: return openers.contains(scalar)
        }
    }

    /// A letter, mark or number (any general category L, M or N), or `_`.
    private static func continuesName(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar else { return false }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .letterNumber, .otherNumber: return true
        default: return scalar == "_"
        }
    }

    private static func scalar(endingAt end: Int, in string: NSString) -> Unicode.Scalar? {
        let unit = string.character(at: end - 1)
        if UTF16.isTrailSurrogate(unit), end >= 2, UTF16.isLeadSurrogate(string.character(at: end - 2)) {
            return combined(string.character(at: end - 2), unit)
        }
        return Unicode.Scalar(unit)
    }

    private static func scalar(endingAt end: Int, in units: [unichar]) -> Unicode.Scalar? {
        let unit = units[end - 1]
        if UTF16.isTrailSurrogate(unit), end >= 2, UTF16.isLeadSurrogate(units[end - 2]) {
            return combined(units[end - 2], unit)
        }
        return Unicode.Scalar(unit)
    }

    private static func scalar(startingAt start: Int, in units: [unichar]) -> Unicode.Scalar? {
        let unit = units[start]
        if UTF16.isLeadSurrogate(unit), start + 1 < units.count, UTF16.isTrailSurrogate(units[start + 1]) {
            return combined(unit, units[start + 1])
        }
        return Unicode.Scalar(unit)
    }

    private static func scalar(startingAt start: Int, in string: NSString) -> Unicode.Scalar? {
        let unit = string.character(at: start)
        if UTF16.isLeadSurrogate(unit), start + 1 < string.length, UTF16.isTrailSurrogate(string.character(at: start + 1)) {
            return combined(unit, string.character(at: start + 1))
        }
        return Unicode.Scalar(unit)
    }

    private static func combined(_ lead: unichar, _ trail: unichar) -> Unicode.Scalar? {
        Unicode.Scalar(0x10000 + ((UInt32(lead) - 0xD800) << 10) + (UInt32(trail) - 0xDC00))
    }
}

/// The `@` list above the composer. The text view keeps the keys (↑ ↓ move,
/// Return or Tab choose, Escape closes) and the list takes clicks; both act
/// through here, so neither has to reach into the other.
final class ChatMentionMenu: ObservableObject {
    struct State: Equatable {
        var start: Int
        var candidates: [ChatMentionTarget]
        var selected: Int
    }
    @Published private(set) var state: State?
    /// Inserts a member at the typed tag; the text view sets it.
    var choose: ((ChatMentionTarget) -> Void)?
    /// The tag the user closed or completed stays closed while the caret is in it.
    private var closedAt: Int?

    var current: ChatMentionTarget? { state.map { $0.candidates[$0.selected] } }

    func update(text: String, caret: Int?, members: [ChatMentionTarget]) {
        guard !members.isEmpty, let caret, let typing = ChatMentions.typing(text, caret: caret) else {
            closedAt = nil; publish(nil); return
        }
        guard typing.start != closedAt else { publish(nil); return }
        closedAt = nil
        let candidates = ChatMentions.candidates(typing.query, members: members)
        guard !candidates.isEmpty else { publish(nil); return }
        let kept = state.flatMap { old in candidates.firstIndex { $0.id == old.candidates[old.selected].id } } ?? 0
        publish(State(start: typing.start, candidates: candidates, selected: kept))
    }

    func move(_ step: Int) {
        guard var next = state else { return }
        next.selected = (next.selected + step + next.candidates.count) % next.candidates.count
        publish(next)
    }

    func select(_ index: Int) {
        guard var next = state, next.candidates.indices.contains(index) else { return }
        next.selected = index; publish(next)
    }

    func close() {
        closedAt = state?.start ?? closedAt
        publish(nil)
    }

    private func publish(_ next: State?) { if next != state { state = next } }
}
