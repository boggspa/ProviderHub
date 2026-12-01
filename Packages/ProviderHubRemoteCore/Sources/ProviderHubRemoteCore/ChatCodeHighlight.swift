import Foundation

// Canonical source shared with macOS through Source/ChatCodeHighlight.swift.
// Syntax colour for fenced code on every surface: the Mac window, the iOS
// companion and the Mac remote. One pass over UTF-16 with a small grammar per
// language family; no regular expressions and no state between calls. A
// language it does not know, or a block past `limit`, stays plain. A string
// that never closes stops at its line end, so a block that is still streaming
// does not turn one colour.

public enum ChatCodeHighlight {
    public enum Kind: Equatable, CaseIterable {
        case keyword, string, comment, number, type, call, attribute, added, removed, meta
    }

    public struct Token: Equatable {
        public var range: NSRange
        public var kind: Kind
        public init(range: NSRange, kind: Kind) { self.range = range; self.kind = kind }
    }

    /// UTF-16 units past which a block is left plain.
    public static let limit = 60_000

    /// One palette for every surface, as 0xRRGGBB in sRGB.
    public static func colour(_ kind: Kind, dark: Bool) -> UInt32 {
        switch kind {
        case .keyword: return dark ? 0xFF7B72 : 0xCF222E
        case .string: return dark ? 0xA5D6FF : 0x0A3069
        case .comment, .meta: return dark ? 0x8B949E : 0x656D76
        case .number: return dark ? 0x79C0FF : 0x0550AE
        case .type: return dark ? 0xFFA657 : 0x953800
        // The darker purple keeps 4.5:1 on the Glass style's translucent code fill.
        case .call: return dark ? 0xD2A8FF : 0x6639BA
        case .attribute, .added: return dark ? 0x7EE787 : 0x116329
        case .removed: return dark ? 0xFFA198 : 0x82071E
        }
    }

    /// Tokens in source order, never overlapping. Text between them is plain.
    public static func tokens(_ code: String, language: String) -> [Token] {
        let units = Array(code.utf16)
        guard !units.isEmpty, units.count <= limit else { return [] }
        switch language.trimmingCharacters(in: .whitespaces).lowercased() {
        case "diff", "patch": return diff(units)
        case "html", "xml", "svg", "plist", "xhtml", "vue": return markup(units)
        case let name: return Grammar.named(name).map { lex(units, $0) } ?? []
        }
    }

    // MARK: Grammars

    struct Grammar {
        var keywords: Set<String> = []
        var lineComments: [[UInt16]] = []
        var blockComment: (open: [UInt16], close: [UInt16])?
        /// Quotes that close on their own line.
        var quotes: [UInt16] = [34, 39]
        /// Quotes that may run over lines: template literals and raw strings.
        var longQuotes: [UInt16] = []
        var tripleQuotes = false
        var capitalTypes = true
        var calls = true
        /// `@name`: attributes, decorators, annotations.
        var atNames = true
        /// `#name`: Swift's compiler directives.
        var hashNames = false
        /// A leading `#` on a line: the C preprocessor.
        var preprocessor = false
        /// `#[...]`: Rust attributes.
        var hashBrackets = false
        /// `#` starts a comment only at the line start or after white space.
        var hashNeedsSpace = false
        /// `'a` is a lifetime; only a closed `'x'` is a literal.
        var lifetimes = false
        /// `$name` and `${name}`.
        var variables = false
        var dollarInWords = false
        var foldKeywords = false
        /// A word or string before a colon is a key.
        var colonKeys = false
        /// Colon keys only inside braces: CSS properties, not selectors.
        var keysNeedBrace = false
        /// A word that opens a line before `=` is a key.
        var equalsKeys = false
        /// Extra characters inside a word, such as `-` in `font-size`.
        var wordExtras: Set<UInt16> = []

        static func words(_ text: String) -> Set<String> { Set(text.split(separator: " ").map(String.init)) }
        static let slashes: [UInt16] = [47, 47], hash: [UInt16] = [35], dashes: [UInt16] = [45, 45]
        static let block: ([UInt16], [UInt16]) = ([47, 42], [42, 47])

        static func named(_ name: String) -> Grammar? {
            switch name {
            case "swift":
                return Grammar(keywords: swift, lineComments: [slashes], blockComment: block, quotes: [34], tripleQuotes: true, hashNames: true)
            case "python", "py", "python3", "pycon":
                return Grammar(keywords: python, lineComments: [hash], tripleQuotes: true)
            case "javascript", "js", "jsx", "mjs", "cjs", "typescript", "ts", "tsx", "node":
                return Grammar(keywords: script, lineComments: [slashes], blockComment: block, longQuotes: [96], dollarInWords: true)
            case "json", "jsonc", "json5", "jsonl":
                return Grammar(keywords: ["true", "false", "null"], lineComments: [slashes], blockComment: block, quotes: [34],
                               capitalTypes: false, calls: false, atNames: false, colonKeys: true)
            case "sh", "bash", "zsh", "shell", "console", "fish", "shellscript", "terminal":
                return Grammar(keywords: shell, lineComments: [hash], quotes: [34, 39, 96], capitalTypes: false, calls: false,
                               atNames: false, hashNeedsSpace: true, variables: true)
            case "rust", "rs":
                return Grammar(keywords: rust, lineComments: [slashes], blockComment: block, atNames: false, hashBrackets: true, lifetimes: true)
            case "go", "golang":
                return Grammar(keywords: go, lineComments: [slashes], blockComment: block, longQuotes: [96], atNames: false)
            case "c", "h", "cpp", "c++", "cc", "cxx", "hpp", "objc", "objective-c", "objectivec", "m", "mm", "metal", "glsl", "hlsl":
                return Grammar(keywords: clike, lineComments: [slashes], blockComment: block, preprocessor: true)
            case "java", "kotlin", "kt", "kts", "csharp", "cs", "c#", "scala", "dart", "groovy", "gradle":
                return Grammar(keywords: managed, lineComments: [slashes], blockComment: block, tripleQuotes: true, preprocessor: name.hasPrefix("c"))
            case "php":
                return Grammar(keywords: managed.union(php), lineComments: [slashes, hash], blockComment: block, atNames: false, variables: true)
            case "ruby", "rb":
                return Grammar(keywords: ruby, lineComments: [hash])
            case "sql", "sqlite", "postgres", "postgresql", "mysql", "psql":
                return Grammar(keywords: sql, lineComments: [dashes], blockComment: block, quotes: [39], capitalTypes: false,
                               atNames: false, foldKeywords: true)
            case "lua":
                return Grammar(keywords: lua, lineComments: [dashes], atNames: false)
            case "yaml", "yml":
                return Grammar(keywords: ["true", "false", "null", "yes", "no", "on", "off"], lineComments: [hash], capitalTypes: false,
                               calls: false, atNames: false, hashNeedsSpace: true, colonKeys: true, wordExtras: [45, 46])
            case "toml", "ini", "cfg", "conf", "properties", "env", "dotenv":
                return Grammar(keywords: ["true", "false"], lineComments: [hash, [59]], tripleQuotes: true, capitalTypes: false, calls: false,
                               atNames: false, hashNeedsSpace: true, equalsKeys: true, wordExtras: [45, 46])
            case "css", "scss", "less", "sass":
                return Grammar(lineComments: name == "css" ? [] : [slashes], blockComment: block, capitalTypes: false, colonKeys: true,
                               keysNeedBrace: true, wordExtras: [45])
            default:
                return nil
            }
        }

        static let swift = words("actor any as associatedtype async await break case catch class continue convenience default defer deinit didSet do dynamic else enum extension fallthrough false fileprivate final for func get guard if import in indirect init inout internal is isolated lazy let mutating nil nonisolated open operator override private protocol public repeat required rethrows return self Self set some static struct subscript super switch throw throws true try typealias unowned var weak where while willSet")
        static let python = words("False None True and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return self try while with yield")
        static let script = words("abstract as async await break case catch class const constructor continue debugger declare default delete do else enum export extends false finally for from function get if implements import in infer instanceof interface is keyof let namespace new null of private protected public readonly return satisfies set static super switch this throw true try type typeof undefined var void while yield")
        static let shell = words("if then else elif fi for in do done while until case esac function select return exit export local readonly declare unset shift source alias true false")
        static let rust = words("as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while")
        static let go = words("break case chan const continue default defer else fallthrough false for func go goto if import interface map nil package range return select struct switch true type var")
        static let clike = words("alignas alignof auto bool break case catch char class const constexpr continue default delete do double else enum explicit extern false float for friend goto if inline int long mutable namespace new noexcept nullptr operator override private protected public return short signed sizeof static struct switch template this throw true try typedef typename union unsigned using virtual void volatile while id self super nil YES NO instancetype in out inout uniform")
        static let managed = words("abstract as assert async await base boolean break by byte case catch char class companion const continue data def default do double dynamic else enum extends external false final finally float for foreach fun get if implements import in init inline instanceof int interface internal is late lateinit long namespace native new null object open operator out override package private protected public readonly record ref required return sealed set short static string struct super suspend switch synchronized this throw throws trait true try typealias typeof using val var virtual void volatile when where while with yield")
        static let php = words("echo function fn array use global isset unset empty include require elseif endif endforeach endwhile print")
        static let ruby = words("alias and begin break case class def do else elsif end ensure false for if in module next nil not or redo rescue retry return self super then true undef unless until when while yield require private protected public")
        static let sql = words("select from where and or not in is null as join inner left right outer full cross on group by order having limit offset insert into values update set delete create table view index drop alter add column primary key foreign references unique default constraint distinct union all case when then else end exists between like asc desc with returning begin commit rollback")
        static let lua = words("and break do else elseif end false for function goto if in local nil not or repeat return then true until while")
    }

    // MARK: Scanning

    private static func isWordStart(_ c: UInt16) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c >= 0x80 }
    private static func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }
    private static func isWord(_ c: UInt16) -> Bool { isWordStart(c) || isDigit(c) }
    private static func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 }
    private static func isNewline(_ c: UInt16) -> Bool { c == 10 || c == 13 }
    private static func token(_ start: Int, _ end: Int, _ kind: Kind) -> Token {
        Token(range: NSRange(location: start, length: end - start), kind: kind)
    }
    private static func has(_ marker: [UInt16], in u: [UInt16], at index: Int) -> Bool {
        guard index + marker.count <= u.count else { return false }
        for offset in 0..<marker.count where u[index + offset] != marker[offset] { return false }
        return true
    }
    private static func lineEnd(_ u: [UInt16], from index: Int) -> Int {
        var end = index
        while end < u.count, !isNewline(u[end]) { end += 1 }
        return end
    }
    /// ALL_CAPS reads as a constant, not a type.
    private static func isConstant(_ word: ArraySlice<UInt16>) -> Bool {
        word.count > 1 && word.allSatisfy { ($0 >= 65 && $0 <= 90) || isDigit($0) || $0 == 95 }
    }

    private static func lex(_ u: [UInt16], _ g: Grammar) -> [Token] {
        var out: [Token] = []
        let n = u.count
        var i = 0, depth = 0, lineStart = true
        while i < n {
            let c = u[i]
            if isNewline(c) { lineStart = true; i += 1; continue }
            if isSpace(c) { i += 1; continue }
            let opensLine = lineStart
            lineStart = false

            if let block = g.blockComment, has(block.open, in: u, at: i) {
                var end = i + block.open.count
                while end < n, !has(block.close, in: u, at: end) { end += 1 }
                end = min(n, end + block.close.count)
                out.append(token(i, end, .comment)); i = end; continue
            }
            if g.lineComments.contains(where: { has($0, in: u, at: i) }),
               !(g.hashNeedsSpace && c == 35 && !opensLine && !isSpace(u[i - 1])) {
                let end = lineEnd(u, from: i)
                out.append(token(i, end, .comment)); i = end; continue
            }
            if c == 35 {
                if g.preprocessor, opensLine {
                    let end = lineEnd(u, from: i)
                    out.append(token(i, end, .meta)); i = end; continue
                }
                if g.hashBrackets, i + 1 < n, u[i + 1] == 91 || (u[i + 1] == 33 && i + 2 < n && u[i + 2] == 91) {
                    var end = i + 1
                    while end < n, u[end] != 93, !isNewline(u[end]) { end += 1 }
                    if end < n, u[end] == 93 { end += 1 }
                    out.append(token(i, end, .attribute)); i = end; continue
                }
            }
            if (c == 64 && g.atNames) || (c == 35 && g.hashNames), i + 1 < n, isWordStart(u[i + 1]) {
                var end = i + 2
                while end < n, isWord(u[end]) { end += 1 }
                out.append(token(i, end, .attribute)); i = end; continue
            }
            if g.variables, c == 36, i + 1 < n {
                var end = i + 1
                if u[end] == 123 {
                    while end < n, u[end] != 125, !isNewline(u[end]) { end += 1 }
                    if end < n, u[end] == 125 { end += 1 }
                } else {
                    while end < n, isWord(u[end]) { end += 1 }
                }
                if end > i + 1 { out.append(token(i, end, .attribute)); i = end; continue }
            }

            if g.tripleQuotes, c == 34 || (c == 39 && g.quotes.contains(39)), i + 2 < n, u[i + 1] == c, u[i + 2] == c {
                var end = i + 3
                while end < n, !(u[end] == c && end + 2 < n && u[end + 1] == c && u[end + 2] == c) {
                    if u[end] == 92 { end += 1 }
                    end += 1
                }
                end = min(n, end + 3)
                out.append(token(i, end, .string)); i = end; continue
            }
            if g.quotes.contains(c) || g.longQuotes.contains(c) {
                if g.lifetimes, c == 39, !((i + 2 < n && u[i + 2] == 39) || (i + 1 < n && u[i + 1] == 92)) { i += 1; continue }
                let long = g.longQuotes.contains(c)
                var end = i + 1
                while end < n, u[end] != c, long || !isNewline(u[end]) {
                    if u[end] == 92, end + 1 < n, long || !isNewline(u[end + 1]) { end += 1 }
                    end += 1
                }
                end = min(n, end)
                if end < n, u[end] == c { end += 1 }
                var kind = Kind.string
                if g.colonKeys, !g.keysNeedBrace {
                    var next = end
                    while next < n, isSpace(u[next]) { next += 1 }
                    if next < n, u[next] == 58 { kind = .attribute }
                }
                out.append(token(i, end, kind)); i = end; continue
            }

            if isDigit(c) || (c == 46 && i + 1 < n && isDigit(u[i + 1]) && (i == 0 || !isWord(u[i - 1]))) {
                var end = i + 1
                while end < n {
                    let d = u[end]
                    if isDigit(d) || d == 95 || (d >= 65 && d <= 90) || (d >= 97 && d <= 122) { end += 1 }
                    else if d == 46, end + 1 < n, isDigit(u[end + 1]) { end += 1 }
                    else if d == 43 || d == 45, u[end - 1] == 101 || u[end - 1] == 69, end + 1 < n, isDigit(u[end + 1]),
                            !(i + 1 < n && (u[i + 1] == 120 || u[i + 1] == 88)) { end += 1 }
                    else { break }
                }
                out.append(token(i, end, .number)); i = end; continue
            }

            if isWordStart(c) || (g.dollarInWords && c == 36) {
                var end = i + 1
                while end < n, isWord(u[end]) || g.wordExtras.contains(u[end]) || (g.dollarInWords && u[end] == 36) { end += 1 }
                while end > i + 1, g.wordExtras.contains(u[end - 1]) { end -= 1 }
                var next = end
                while next < n, isSpace(u[next]) { next += 1 }
                let follows: UInt16 = next < n ? u[next] : 0
                let word = String(decoding: u[i..<end], as: UTF16.self)
                let colonKey = g.colonKeys && follows == 58 && (g.keysNeedBrace ? depth > 0 : next + 1 >= n || isSpace(u[next + 1]) || isNewline(u[next + 1]))
                if g.keywords.contains(g.foldKeywords ? word.lowercased() : word) { out.append(token(i, end, .keyword)) }
                else if colonKey || (g.equalsKeys && opensLine && follows == 61) { out.append(token(i, end, .attribute)) }
                else if g.calls, end < n, u[end] == 40 { out.append(token(i, end, .call)) }
                else if g.capitalTypes, c >= 65, c <= 90 { out.append(token(i, end, isConstant(u[i..<end]) ? .number : .type)) }
                i = end; continue
            }

            if g.keysNeedBrace {
                if c == 123 { depth += 1 } else if c == 125 { depth = max(0, depth - 1) }
            }
            i += 1
        }
        return out
    }

    /// Unified and `*** Begin Patch` diffs: whole lines by their first character.
    private static func diff(_ u: [UInt16]) -> [Token] {
        var out: [Token] = []
        let headers: [[UInt16]] = ["+++", "---", "@@", "diff ", "index ", "*** "].map { Array($0.utf16) }
        var i = 0
        while i < u.count {
            let end = lineEnd(u, from: i)
            if end > i {
                if headers.contains(where: { has($0, in: u, at: i) }) { out.append(token(i, end, .meta)) }
                else if u[i] == 43 { out.append(token(i, end, .added)) }
                else if u[i] == 45 { out.append(token(i, end, .removed)) }
            }
            i = end + 1
        }
        return out
    }

    /// HTML and XML: tag names, attribute names, quoted values and comments.
    private static func markup(_ u: [UInt16]) -> [Token] {
        var out: [Token] = []
        let n = u.count
        let open = Array("<!--".utf16), close = Array("-->".utf16)
        func isName(_ c: UInt16) -> Bool { isWord(c) || c == 45 || c == 58 || c == 46 }
        var i = 0
        while i < n {
            guard u[i] == 60 else { i += 1; continue }
            if has(open, in: u, at: i) {
                var end = i + open.count
                while end < n, !has(close, in: u, at: end) { end += 1 }
                end = min(n, end + close.count)
                out.append(token(i, end, .comment)); i = end; continue
            }
            var j = i + 1
            if j < n, u[j] == 33 || u[j] == 63 {
                while j < n, u[j] != 62 { j += 1 }
                out.append(token(i, min(n, j + 1), .meta)); i = min(n, j + 1); continue
            }
            if j < n, u[j] == 47 { j += 1 }
            let nameStart = j
            while j < n, isName(u[j]) { j += 1 }
            guard j > nameStart else { i += 1; continue }
            out.append(token(nameStart, j, .keyword))
            while j < n, u[j] != 62 {
                if u[j] == 34 || u[j] == 39 {
                    let quote = u[j], start = j
                    j += 1
                    while j < n, u[j] != quote { j += 1 }
                    j = min(n, j + 1)
                    out.append(token(start, j, .string))
                } else if isWordStart(u[j]) || u[j] == 64 || u[j] == 58 {
                    let start = j
                    j += 1
                    while j < n, isName(u[j]) { j += 1 }
                    out.append(token(start, j, .attribute))
                } else {
                    j += 1
                }
            }
            i = min(n, j + 1)
        }
        return out
    }
}
