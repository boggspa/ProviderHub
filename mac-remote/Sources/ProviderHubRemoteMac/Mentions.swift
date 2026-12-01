import Foundation
import ProviderHubRemoteCore

/// A Team member an `@Name` tag can address.
struct MentionTarget: Equatable {
    var id: String
    var name: String
    var route: String
    var label: String
    var accentHex: String
    /// Identity is the tag the worker checks, compared as UTF-16.
    static func == (lhs: Self, rhs: Self) -> Bool {
        Mentions.same(lhs.id, rhs.id) && Mentions.same(lhs.name, rhs.name) && Mentions.same(lhs.route, rhs.route)
    }
}

/// `@Name` tags: which words in a draft address which member, and the chips a
/// send carries. These are the rules of ChatMentions.swift on the Mac and
/// CompanionMentions.swift on the phone, restated without their views. The
/// worker never reads the text for tags; it keeps these chips or refuses them,
/// so the three resolvers must agree. They belong in ProviderHubRemoteCore.
enum Mentions {
    struct Match: Equatable {
        var target: MentionTarget
        var range: NSRange
        var wire: CompanionMentionChip {
            CompanionMentionChip(id: target.id, name: target.name, route: target.route, start: range.location, length: range.length)
        }
    }

    /// A long message records its first 64 tags plus each member's first tag.
    static let recorded = 64
    /// Besides space separators: the controls and punctuation chat_team.py
    /// lists, spelled out rather than taken from a Foundation set, whose
    /// whitespace includes U+200B where Python's categories do not.
    private static let openers = Set("\t\n\u{0B}\u{0C}\r\u{85}([{\"\'\u{201C}\u{2018},;*".unicodeScalars)

    static func resolve(_ text: String, members: [MentionTarget]) -> [Match] {
        let string = text as NSString
        guard string.range(of: "@").location != NSNotFound else { return [] }
        let roster = addressable(members).map { ($0, Array($0.name.utf16)) }.sorted { $0.1.count > $1.1.count }
        let code = codeRanges(string)
        var matches: [Match] = [], seen = Set<String>(), next = 0, c = 0
        while next < string.length {
            let at = string.range(of: "@", options: .literal, range: NSRange(location: next, length: string.length - next)).location
            guard at != NSNotFound else { break }
            next = at + 1
            while c < code.count, NSMaxRange(code[c]) <= at { c += 1 }
            guard at == 0 || opens(scalar(endingAt: at, in: string)), !(c < code.count && code[c].location <= at) else { continue }
            for (member, name) in roster {
                let end = at + 1 + name.count
                guard end <= string.length, reads(string, at: at + 1, name),
                      end == string.length || !continuesName(scalar(startingAt: end, in: string)) else { continue }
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

    /// The tag being typed just before the caret. The list closes at a space.
    static func typing(_ text: String, caret: Int) -> (start: Int, query: String)? {
        let string = text as NSString
        guard caret > 0, caret <= string.length else { return nil }
        var index = caret
        while index > 0, caret - index <= 60 {
            let unit = string.character(at: index - 1)
            if unit == 0x40 {
                let at = index - 1
                guard at == 0 || opens(scalar(endingAt: at, in: string)),
                      !codeRanges(string).contains(where: { NSLocationInRange(at, $0) }) else { return nil }
                return (at, string.substring(with: NSRange(location: index, length: caret - index)))
            }
            if let scalar = Unicode.Scalar(unit), CharacterSet.whitespacesAndNewlines.contains(scalar) { return nil }
            index -= 1
        }
        return nil
    }

    /// Members whose names start with the query, then those containing it.
    static func candidates(_ query: String, members: [MentionTarget]) -> [MentionTarget] {
        let named = addressable(members), key = fold(query)
        guard !key.isEmpty else { return named }
        let leading = named.filter { fold($0.name).hasPrefix(key) }
        return leading + named.filter { !leading.contains($0) && fold($0.name).contains(key) }
    }

    static func codeRanges(_ string: NSString) -> [NSRange] {
        var ranges: [NSRange] = [], fence: (mark: unichar, run: Int, start: Int)?, start = 0
        while true {
            let newline = string.range(of: "\n", options: .literal, range: NSRange(location: start, length: string.length - start)).location
            let end = newline == NSNotFound ? string.length : newline
            let lineEnd = newline == NSNotFound ? string.length : newline + 1
            let mark = fenceMark(string, from: start, to: end)
            if let open = fence {
                if let mark, mark.mark == open.mark, mark.run >= open.run {
                    ranges.append(NSRange(location: open.start, length: lineEnd - open.start)); fence = nil
                }
            } else if let mark {
                fence = (mark.mark, mark.run, start)
            } else {
                ranges += inlineCode(string, from: start, to: end)
            }
            if newline == NSNotFound { break }
            start = lineEnd
        }
        if let open = fence { ranges.append(NSRange(location: open.start, length: string.length - open.start)) }
        return ranges
    }

    private static func fenceMark(_ string: NSString, from start: Int, to end: Int) -> (mark: unichar, run: Int)? {
        var index = start
        while index < end, string.character(at: index) == 0x20 { index += 1 }
        guard index < end, [0x60, 0x7E].contains(string.character(at: index)) else { return nil }
        let mark = string.character(at: index)
        var run = index
        while run < end, string.character(at: run) == mark { run += 1 }
        return run - index >= 3 ? (mark, run - index) : nil
    }

    private static func inlineCode(_ string: NSString, from start: Int, to end: Int) -> [NSRange] {
        var runs: [(at: Int, length: Int)] = [], index = start
        while index < end {
            guard string.character(at: index) == 0x60 else { index += 1; continue }
            var run = index
            while run < end, string.character(at: run) == 0x60 { run += 1 }
            runs.append((index, run - index)); index = run
        }
        var spans: [NSRange] = [], k = 0
        while k < runs.count {
            guard let close = runs.indices.dropFirst(k + 1).first(where: { runs[$0].length == runs[k].length }) else { k += 1; continue }
            spans.append(NSRange(location: runs[k].at, length: runs[close].at + runs[close].length - runs[k].at)); k = close + 1
        }
        return spans
    }

    static func same(_ a: String, _ b: String) -> Bool { a.utf16.elementsEqual(b.utf16) }

    static func reads(_ string: NSString, at location: Int, _ name: [UInt16]) -> Bool {
        guard location + name.count <= string.length else { return false }
        for (offset, unit) in name.enumerated() where folded(string.character(at: location + offset)) != folded(unit) { return false }
        return true
    }

    private static func folded(_ unit: UInt16) -> UInt16 { (0x41...0x5A).contains(unit) ? unit + 0x20 : unit }

    private static func addressable(_ members: [MentionTarget]) -> [MentionTarget] {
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
