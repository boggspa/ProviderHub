import AppKit
import SwiftUI

private struct ChatBlackboardPinKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

private struct ChatReactKey: EnvironmentKey {
    static let defaultValue: ((String) -> Void)? = nil
}

private struct ChatWorkspaceKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

/// Links a model writes to files and folders: a path relative to the
/// workspace, an absolute path, a tilde path or a file URL. NSTextView hands
/// every link to NSWorkspace.open, which cannot open a URL that has no scheme
/// and answers with Finder's "The application can't be opened. -50". These
/// are resolved against the workspace and opened as files instead; web links
/// are left to the system.
enum ChatFileLink {
    static let meshExtensions: Set<String> = [
        "glb", "gltf", "obj", "usdz", "usd", "usda", "usdc", "stl", "ply", "dae", "scn"
    ]

    static func isMeshFile(_ path: String) -> Bool {
        meshExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// Installed by the desktop app to preview 3D meshes locally without requiring
    /// SceneKit in standalone TextKit test targets.
    static var meshOpener: ((URL) -> Bool)?

    /// The file URL a link stands for, or nil for a link the system should open.
    static func resolve(_ link: Any, workspace: String?) -> URL? {
        let text: String
        let url: URL?
        if let value = link as? URL { url = value; text = value.absoluteString }
        else if let value = link as? String { text = value; url = URL(string: value) }
        else { return nil }
        if let scheme = url?.scheme?.lowercased() {
            if scheme == "file", let url { return url.standardizedFileURL }
            return nil
        }
        // The URL's path is already decoded and leaves a line fragment
        // ("Foo.swift#L42") or query behind; raw text only when the link
        // did not parse as a URL at all (a path with spaces, say).
        var path = url.map(\.path).flatMap { $0.isEmpty ? nil : $0 } ?? (text.removingPercentEncoding ?? text)
        if path.hasPrefix("~") { path = (path as NSString).expandingTildeInPath }
        if !path.hasPrefix("/") {
            let root = workspace?.isEmpty == false ? workspace! : NSHomeDirectory()
            path = (root as NSString).appendingPathComponent(path)
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    /// Open a file link: a file in its default app, a folder in Finder, and a
    /// path that no longer exists by revealing its nearest existing ancestor,
    /// so the user still lands where the agent pointed. False means the link
    /// is not a file link and the system should handle it.
    @discardableResult
    static func open(_ link: Any, workspace: String?) -> Bool {
        guard let url = resolve(link, workspace: workspace) else { return false }
        var isDirectory: ObjCBool = false
        var existing = url
        while !FileManager.default.fileExists(atPath: existing.path, isDirectory: &isDirectory) {
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { return true }
            existing = parent
        }
        if existing == url, !isDirectory.boolValue {
            if isMeshFile(url.path), let meshOpener, meshOpener(url) { return true }
            if NSWorkspace.shared.open(url) { return true }
        }
        NSWorkspace.shared.activateFileViewerSelecting([existing])
        return true
    }
}

/// The six iMessage tapbacks, offered in a message's context menu. Members may
/// use any single emoji; these are the user's quick picks. Declared here, next
/// to the menu that offers them, so the text view compiles on its own in the
/// transcript and composer test targets.
let chatReactionTapbacks = ["❤️", "👍", "👎", "😂", "‼️", "❓"]

extension EnvironmentValues {
    var chatBlackboardPin: (() -> Void)? {
        get { self[ChatBlackboardPinKey.self] }
        set { self[ChatBlackboardPinKey.self] = newValue }
    }
    /// The user's reaction on the entry this text belongs to, by emoji.
    var chatReact: ((String) -> Void)? {
        get { self[ChatReactKey.self] }
        set { self[ChatReactKey.self] = newValue }
    }
    /// The workspace a transcript's file links are relative to.
    var chatWorkspace: String? {
        get { self[ChatWorkspaceKey.self] }
        set { self[ChatWorkspaceKey.self] = newValue }
    }
}

/// Transcript prose as a native, non-editable NSTextView, so reading behaves
/// like any Mac document: drag to select, double-click a word, triple-click a
/// paragraph, ⌘C, links that open on click, and the system right-click menu
/// (Copy, Look Up, Translate, Share, Services…) with **Copy Message** added
/// for the whole entry. SwiftUI's selectable Text could not offer this: the
/// row's own context menu replaced the system one.
///
/// TextKit 1 is used for both drawing and measuring, so the height SwiftUI
/// is given is exactly the height the text view lays out. Inline Markdown
/// arrives as SwiftUI presentation intents and is mapped to real fonts here.
struct ChatSelectableText: NSViewRepresentable {
    var text: AttributedString
    var font: NSFont
    var color: NSColor
    /// A fence's language when the text is source code, empty when the fence
    /// named none. Code takes its colour from `ChatCodeHighlight`, never
    /// wraps, and fills the width it is offered, so a diff line's band and a
    /// selection reach the edges of the block.
    var code: String?
    /// Room inside the view on both sides of every line of code.
    var gutter: CGFloat = 0
    /// The whole entry for **Copy Message**; nil leaves the item out.
    var message: String?
    /// A swatch after each `#RRGGBB` colour code; code blocks show none.
    var swatches = true
    @Environment(\.chatBlackboardPin) private var blackboardPin
    @Environment(\.chatReact) private var react
    @Environment(\.chatWorkspace) private var workspace

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TextView { Self.makeTextView() }

    static func makeTextView() -> TextView {
        let view = TextView(usingTextLayoutManager: false)
        view.textContainer?.replaceLayoutManager(ChatLayoutManager())
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.drawsBackground = false
        view.allowsUndo = false
        view.isAutomaticLinkDetectionEnabled = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        return view
    }

    func updateNSView(_ view: TextView, context: Context) {
        let attributed = context.coordinator.attributed(for: self)
        if view.textContainer?.lineFragmentPadding != gutter { view.textContainer?.lineFragmentPadding = gutter }
        if view.textStorage?.isEqual(to: attributed) == false { view.textStorage?.setAttributedString(attributed) }
        view.message = message
        view.blackboardPin = blackboardPin
        view.react = react
        view.workspace = workspace
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TextView, context: Context) -> CGSize? {
        _ = context.coordinator.attributed(for: self)
        let offered = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        guard code == nil else {
            // Laid out at its own width, so no line wraps; then as wide as
            // the block when the block is wider.
            let size = context.coordinator.size(width: 10_000)
            return CGSize(width: max(size.width, offered ?? 0), height: size.height)
        }
        return context.coordinator.size(width: offered ?? 10_000)
    }

    /// Owns a private TextKit 1 stack for measuring, so sizing never touches
    /// the displayed view's layout or selection.
    final class Coordinator {
        private var source: (text: AttributedString, font: NSFont, color: NSColor, swatches: Bool, code: String?, gutter: CGFloat)?
        private var converted = NSAttributedString()
        /// A rule runs across the column, so its block takes the full width.
        private var fillsWidth = false
        private let storage = NSTextStorage()
        private let layout = ChatLayoutManager()
        private let container = NSTextContainer()
        private struct Measurement {
            let widths: ClosedRange<CGFloat>
            let size: CGSize
        }
        private var measured: [Measurement] = []
        var cachedMeasurementCount: Int { measured.count }

        init() {
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
        }

        func attributed(for view: ChatSelectableText) -> NSAttributedString {
            if let source, source.text == view.text, source.font == view.font, source.color === view.color,
               source.swatches == view.swatches, source.code == view.code, source.gutter == view.gutter { return converted }
            source = (view.text, view.font, view.color, view.swatches, view.code, view.gutter)
            converted = view.code.map { ChatCodeInk.attributed(String(view.text.characters), language: $0, font: view.font, color: view.color) }
                ?? ChatSelectableText.attributed(view.text, font: view.font, color: view.color, swatches: view.swatches)
            container.lineFragmentPadding = view.gutter
            fillsWidth = false
            converted.enumerateAttribute(.chatRule, in: NSRange(location: 0, length: converted.length)) { value, _, stop in
                if value != nil { fillsWidth = true; stop.pointee = true }
            }
            storage.setAttributedString(converted)
            measured.removeAll(keepingCapacity: true)
            return converted
        }

        /// The laid-out size at a width: the full height, and the longest line
        /// rather than the whole width, so a short message keeps a short bubble.
        func size(width: CGFloat) -> CGSize {
            if let hit = measured.last(where: { $0.widths.contains(width) }) { return hit.size }
            container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            var used = layout.usedRect(for: container)
            // A leading mention indents the first line to make room for its
            // chip. The used rect's width excludes that origin; maxX keeps it.
            let fittedWidth = fillsWidth ? width : min(width, ceil(used.maxX))
            var widths = width...width
            if fittedWidth < width {
                // SwiftUI allocates the returned width. Measure height there,
                // too, so tightening the bubble cannot add an uncounted line.
                container.size = CGSize(width: fittedWidth, height: .greatestFiniteMagnitude)
                layout.ensureLayout(for: container)
                let fitted = layout.usedRect(for: container)
                if fitted == used, layout.numberOfGlyphs > 0 {
                    var firstLine = NSRange()
                    _ = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: &firstLine)
                    widths = fittedWidth...(firstLine.length == layout.numberOfGlyphs ? .infinity : width)
                }
                used = fitted
            }
            let size = CGSize(width: fittedWidth, height: ceil(used.maxY))
            if measured.count == 8 { measured.removeFirst() }
            measured.append(Measurement(widths: widths, size: size))
            return size
        }
    }

    /// A line's box as a multiple of its point size, on whole points so
    /// every baseline lands on a pixel: 1.38 for prose, less for headings,
    /// more for code.
    static func lineHeight(_ font: NSFont, _ multiple: CGFloat = 1.38) -> CGFloat {
        (font.pointSize * multiple).rounded()
    }

    /// Inline Markdown as real fonts and attributes: strong, emphasis, code
    /// chips, strikethrough and links; block styles become heading fonts,
    /// hanging list indents, quotes and rules. Unparsed text keeps the base
    /// font and colour. Colour codes get swatches, drawn beside the text
    /// rather than added to it, so selection and copy return what was written.
    static func attributed(_ text: AttributedString, font: NSFont, color: NSColor, swatches: Bool = true) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let size = font.pointSize
        let chip = NSColor(HubTheme.Semantic.raisedSurface)
        var headings: [Int: NSFont] = [:]
        for run in text.runs {
            let block = run[ChatBlockStyleAttribute.self]
            var base = font
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color]
            switch block?.kind {
            case .heading(let level)?:
                if headings[level] == nil {
                    let scaled = NSFont(descriptor: font.fontDescriptor, size: size * (level == 1 ? 1.38 : level == 2 ? 1.2 : 1.08)) ?? font
                    headings[level] = semibold(scaled)
                }
                base = headings[level]!
            case .quote?:
                attributes[.foregroundColor] = NSColor(HubTheme.Semantic.secondaryInk)
                attributes[.chatQuoteBar] = HubTheme.Semantic.nsQuoteBar
            case .rule?:
                attributes[.foregroundColor] = NSColor.clear
                attributes[.chatRule] = NSColor(HubTheme.Semantic.hairline)
            default: break
            }
            if let block { attributes[.chatBlockStyle] = ChatBlockStyleBox(block) }
            var runFont = base
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                runFont = .monospacedSystemFont(ofSize: base.pointSize * 0.92, weight: .regular)
                attributes[.chatCodeChip] = chip
            }
            if let accent = run[ChatMentionAttribute.self] {
                runFont = semibold(runFont)
                attributes[.foregroundColor] = ChatMentionStyle.ink(accent.color)
                attributes[.chatCodeChip] = ChatMentionStyle.fill(accent.color)
            }
            if intent.contains(.stronglyEmphasized) { runFont = bold(runFont) }
            if intent.contains(.emphasized) {
                let italic = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask)
                if italic.fontDescriptor.symbolicTraits.contains(.italic) { runFont = italic } else { attributes[.obliqueness] = 0.18 }
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            attributes[.font] = runFont
            result.append(NSAttributedString(string: String(text[run.range].characters), attributes: attributes))
        }
        guard result.length > 0 else { return result }
        let string = result.string as NSString
        let whole = NSRange(location: 0, length: result.length)
        ChatLayoutManager.padChips(result)
        if swatches { ChatLayoutManager.markSwatches(result, ChatHexColor.find(in: text)) }

        // Rhythm, in two passes: what each paragraph is, then its room
        // against its neighbours. A blank line is the gap between two
        // paragraphs, not a line of text, and a heading counts the gap
        // already beside it: about one body size above and a third below.
        var paragraphs: [(range: NSRange, style: ChatBlockStyle?, blank: Bool)] = []
        var location = 0
        while location < string.length {
            var end = 0, contentsEnd = 0
            string.getParagraphStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            let style = (result.attribute(.chatBlockStyle, at: location, effectiveRange: nil) as? ChatBlockStyleBox)?.style
            let blank = string.rangeOfCharacter(from: ChatLayoutManager.ink, range: NSRange(location: location, length: contentsEnd - location)).location == NSNotFound
            paragraphs.append((NSRange(location: location, length: end - location), style, blank))
            location = end
        }
        let gap = (size * 0.6).rounded(), third = (size / 3).rounded(), quarter = (size * 0.25).rounded()
        var gapAbove: CGFloat = 0, headingAbove = false
        for (index, paragraph) in paragraphs.enumerated() {
            if paragraph.blank {
                gapAbove = headingAbove ? third : gap
                headingAbove = false
                result.addAttribute(.chatLineHeight, value: NSNumber(value: Double(gapAbove)), range: paragraph.range)
                continue
            }
            var line = lineHeight(font), before: CGFloat = 0, after: CGFloat = 0
            switch paragraph.style?.kind {
            case .heading(let level)?:
                line = lineHeight(headings[level] ?? font, 1.25)
                if index > 0 { before = max(0, size.rounded() - gapAbove) }
                if index + 1 < paragraphs.count, !paragraphs[index + 1].blank { after = third }
                headingAbove = true
            case .item?:
                if index > 0, gapAbove == 0 { before = quarter }
                headingAbove = false
            default: headingAbove = false
            }
            gapAbove = 0
            result.addAttribute(.chatLineHeight, value: NSNumber(value: Double(line)), range: paragraph.range)
            let lead = (result.attribute(.chatCodeChip, at: paragraph.range.location, effectiveRange: nil) == nil ? nil
                : result.attribute(.font, at: paragraph.range.location, effectiveRange: nil) as? NSFont).map(ChatLayoutManager.chipPadding) ?? 0
            if paragraph.style != nil || lead > 0 {
                result.addAttribute(.paragraphStyle, value: paragraphStyle(paragraph.style, size: size, lead: lead, before: before, after: after),
                                    range: paragraph.range)
            }
        }
        result.removeAttribute(.chatBlockStyle, range: whole)
        return result
    }

    private static func paragraphStyle(_ style: ChatBlockStyle?, size: CGFloat, lead: CGFloat, before: CGFloat, after: CGFloat) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        if let style {
            paragraph.firstLineHeadIndent = style.first * size
            paragraph.headIndent = style.content * size
            switch style.kind {
            case .item:
                paragraph.tabStops = [NSTextTab(textAlignment: .right, location: style.marker * size),
                                      NSTextTab(textAlignment: .left, location: style.content * size)]
            case .quote:
                paragraph.firstLineHeadIndent = size * 0.9
                paragraph.headIndent = size * 0.9
            case .heading, .continuation, .rule: break
            }
        }
        paragraph.firstLineHeadIndent += lead
        paragraph.paragraphSpacingBefore = before
        paragraph.paragraphSpacing = after
        return paragraph
    }

    static func semibold(_ font: NSFont) -> NSFont {
        if font.familyName == NSFont.systemFont(ofSize: font.pointSize).familyName {
            return .systemFont(ofSize: font.pointSize, weight: .semibold)
        }
        let descriptor = font.fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold.rawValue]])
        if let weighted = NSFont(descriptor: descriptor, size: font.pointSize), weighted.fontName != font.fontName { return weighted }
        return bold(font)
    }

    /// Bold that also works for the bundled variable fonts, whose bold face
    /// the font manager cannot always find by trait.
    private static func bold(_ font: NSFont) -> NSFont {
        let converted = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        if converted.fontDescriptor.symbolicTraits.contains(.bold) { return converted }
        let descriptor = font.fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.bold.rawValue]])
        if let weighted = NSFont(descriptor: descriptor, size: font.pointSize), weighted.fontName != font.fontName { return weighted }
        return .systemFont(ofSize: font.pointSize, weight: .bold)
    }

    final class TextView: NSTextView {
        var message: String?
        var blackboardPin: (() -> Void)?
        var react: ((String) -> Void)?
        /// Where a relative file link points; nil falls back to the home folder.
        var workspace: String?
        /// Injectable so tests never touch the user's clipboard.
        var pasteboard = NSPasteboard.general

        override func clicked(onLink link: Any, at charIndex: Int) {
            if ChatFileLink.open(link, workspace: workspace) { return }
            super.clicked(onLink: link, at: charIndex)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            // A copy: the system may hand back a shared default menu, and
            // inserting into that would add the item again on every click.
            let menu = (super.menu(for: event)?.copy() as? NSMenu) ?? NSMenu()
            guard message != nil else { return menu }
            let item = NSMenuItem(title: "Copy Message", action: #selector(copyMessage(_:)), keyEquivalent: "")
            item.target = self
            let copy = menu.items.firstIndex { $0.action == #selector(NSText.copy(_:)) }
            menu.insertItem(item, at: copy.map { $0 + 1 } ?? 0)
            if react != nil {
                // The six tapbacks as a submenu, like iMessage's long press.
                let submenu = NSMenu(title: "React")
                for emoji in chatReactionTapbacks {
                    let choice = NSMenuItem(title: emoji, action: #selector(reactWith(_:)), keyEquivalent: "")
                    choice.target = self
                    choice.representedObject = emoji
                    submenu.addItem(choice)
                }
                let parent = NSMenuItem(title: "React", action: nil, keyEquivalent: "")
                parent.submenu = submenu
                menu.addItem(parent)
            }
            if blackboardPin != nil {
                let pin = NSMenuItem(title: "Pin to Blackboard", action: #selector(pinToBlackboard(_:)), keyEquivalent: "")
                pin.target = self
                menu.addItem(pin)
            }
            return menu
        }

        @objc func pinToBlackboard(_ sender: Any?) { blackboardPin?() }

        @objc func reactWith(_ sender: Any?) {
            guard let emoji = (sender as? NSMenuItem)?.representedObject as? String else { return }
            react?(emoji)
        }

        @objc func copyMessage(_ sender: Any?) {
            guard let message else { return }
            pasteboard.clearContents()
            pasteboard.setString(message, forType: .string)
        }
    }
}

extension NSAttributedString.Key {
    /// Fill colour for an inline code chip, or a member tag's tinted chip.
    static let chatCodeChip = NSAttributedString.Key("ProviderHub.chatCodeChip")
    /// Colour of a blockquote's leading bar.
    static let chatQuoteBar = NSAttributedString.Key("ProviderHub.chatQuoteBar")
    /// Colour of a thematic break drawn across its line.
    static let chatRule = NSAttributedString.Key("ProviderHub.chatRule")
    /// A colour code, as 0xRRGGBB; its swatch is drawn after the code.
    static let chatHexSwatch = NSAttributedString.Key("ProviderHub.chatHexSwatch")
    /// The height, in points, of each line the text is laid out on.
    static let chatLineHeight = NSAttributedString.Key("ProviderHub.chatLineHeight")
    /// Colour of a band across the whole line: a diff's added or removed line.
    static let chatLineFill = NSAttributedString.Key("ProviderHub.chatLineFill")
    /// Carries a block style to the paragraph pass; removed before display.
    fileprivate static let chatBlockStyle = NSAttributedString.Key("ProviderHub.chatBlockStyle")
}

extension HubTheme.Semantic {
    /// A blockquote's bar: plainly there, and quieter than the text beside it.
    static let nsQuoteBar = dynamicNS(light: NSColor.black.withAlphaComponent(0.2), dark: NSColor.white.withAlphaComponent(0.22))
    /// The bands behind a diff's added and removed lines, faint enough that
    /// the line's own green or red text still carries the meaning.
    static let nsAddedLine = dynamicNS(light: NSColor(srgbRed: 0.18, green: 0.63, blue: 0.26, alpha: 0.14),
                                       dark: NSColor(srgbRed: 0.18, green: 0.63, blue: 0.26, alpha: 0.18))
    static let nsRemovedLine = dynamicNS(light: NSColor(srgbRed: 0.97, green: 0.32, blue: 0.29, alpha: 0.12),
                                         dark: NSColor(srgbRed: 0.97, green: 0.32, blue: 0.29, alpha: 0.16))
}

/// Syntax colour for the transcript's text views. Each token kind is one
/// dynamic light and dark colour, so a coloured block follows the appearance
/// without being built again. A block's tokens are kept, so only a block
/// whose text changed, the one still streaming, is scanned again.
enum ChatCodeInk {
    static let colors: [ChatCodeHighlight.Kind: NSColor] = Dictionary(uniqueKeysWithValues: ChatCodeHighlight.Kind.allCases.map { kind in
        (kind, HubTheme.Semantic.dynamicNS(light: rgb(ChatCodeHighlight.colour(kind, dark: false)),
                                           dark: rgb(ChatCodeHighlight.colour(kind, dark: true))))
    })

    private static func rgb(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    private final class Scan: NSObject {
        let tokens: [ChatCodeHighlight.Token]
        init(_ tokens: [ChatCodeHighlight.Token]) { self.tokens = tokens }
    }

    /// Bounded by the code it holds, in UTF-16 units.
    private static let scans: NSCache<NSString, Scan> = {
        let cache = NSCache<NSString, Scan>()
        cache.countLimit = 256
        cache.totalCostLimit = 2_000_000
        return cache
    }()

    static func tokens(_ code: String, language: String) -> [ChatCodeHighlight.Token] {
        // Plain output names no language: nothing to scan, nothing to keep.
        guard !language.isEmpty else { return [] }
        let key = (language + "\n" + code) as NSString
        if let known = scans.object(forKey: key) { return known.tokens }
        let tokens = ChatCodeHighlight.tokens(code, language: language)
        scans.setObject(Scan(tokens), forKey: key, cost: key.length)
        return tokens
    }

    /// Source as one monospaced run: the ink, each token's colour over it,
    /// and a band behind a diff's added and removed lines.
    static func attributed(_ code: String, language: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let result = NSMutableAttributedString(string: code, attributes: [
            .font: font, .foregroundColor: color,
            .chatLineHeight: NSNumber(value: Double(ChatSelectableText.lineHeight(font, 1.45)))])
        for token in tokens(code, language: language) where NSMaxRange(token.range) <= result.length {
            result.addAttribute(.foregroundColor, value: colors[token.kind] ?? color, range: token.range)
            if token.kind == .added { result.addAttribute(.chatLineFill, value: HubTheme.Semantic.nsAddedLine, range: token.range) }
            if token.kind == .removed { result.addAttribute(.chatLineFill, value: HubTheme.Semantic.nsRemovedLine, range: token.range) }
        }
        return result
    }
}

private final class ChatBlockStyleBox: NSObject {
    let style: ChatBlockStyle
    init(_ style: ChatBlockStyle) { self.style = style }
}

/// A member tag's look, shared by the composer and the transcript: semibold
/// text in the member's provider accent on a chip of the same hue. The text is
/// pulled toward the ink so every accent stays legible in either appearance,
/// on the composer and on a message bubble alike.
enum ChatMentionStyle {
    static func ink(_ accent: NSColor) -> NSColor {
        let rgb = accent.usingColorSpace(.sRGB) ?? accent
        return HubTheme.Semantic.dynamicNS(light: rgb.blended(withFraction: 0.25, of: .black) ?? rgb,
                                           dark: rgb.blended(withFraction: 0.4, of: .white) ?? rgb)
    }

    static func fill(_ accent: NSColor) -> NSColor {
        let rgb = accent.usingColorSpace(.sRGB) ?? accent
        return HubTheme.Semantic.dynamicNS(light: rgb.withAlphaComponent(0.14), dark: rgb.withAlphaComponent(0.26))
    }

    static func attributes(_ accent: NSColor, font: NSFont) -> [NSAttributedString.Key: Any] {
        [.font: ChatSelectableText.semibold(font), .foregroundColor: ink(accent), .chatCodeChip: fill(accent)]
    }
}

/// TextKit 1 layout that draws the transcript's block decorations behind
/// the text: a diff line's band, rounded code chips (one per line fragment
/// when a chip wraps), a blockquote's bar and a rule's hairline; and a
/// colour code's swatch in front of it, in room kerned after the code. The
/// stock typesetter breaks the lines; this class only gives each one the
/// height its text asks for. The measuring stack and the view both use it,
/// so they agree on every height.
final class ChatLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    static func chipPadding(_ font: NSFont) -> CGFloat { font.pointSize * 0.22 }
    /// Anything that marks the page; a line holding none of it is blank.
    static let ink = CharacterSet.whitespacesAndNewlines.inverted

    override init() {
        super.init()
        delegate = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    /// `chatLineHeight` is the line's box. The room it adds to the font's
    /// own line is split above and below the glyphs, and the spacing the
    /// typesetter proposed around the line is kept. Only a blank line may be
    /// shorter than its font: a tall fallback glyph keeps the room it needs.
    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in textContainer: NSTextContainer, forGlyphRange glyphRange: NSRange) -> Bool {
        guard let storage = textStorage, glyphRange.length > 0 else { return false }
        let characters = characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        guard let height = storage.attribute(.chatLineHeight, at: characters.location, effectiveRange: nil) as? NSNumber else { return false }
        let extra = CGFloat(height.doubleValue) - lineFragmentUsedRect.pointee.height
        if extra == 0 || (extra < 0 && storage.mutableString.rangeOfCharacter(from: Self.ink, options: [], range: characters).location != NSNotFound) {
            return false
        }
        lineFragmentRect.pointee.size.height += extra
        lineFragmentUsedRect.pointee.size.height += extra
        baselineOffset.pointee += (extra / 2).rounded(.down)
        return true
    }

    /// Room around each chip, so its fill never touches its neighbours.
    static func padChips(_ text: NSMutableAttributedString) {
        let string = text.string as NSString
        var chips: [NSRange] = []
        text.enumerateAttribute(.chatCodeChip, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value != nil { chips.append(range) }
        }
        for range in chips {
            guard let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { continue }
            let kern = chipPadding(font) + font.pointSize * 0.08
            text.addAttribute(.kern, value: kern, range: string.rangeOfComposedCharacterSequence(at: NSMaxRange(range) - 1))
            if range.location > 0, ![9, 10].contains(string.character(at: range.location - 1)) {
                text.addAttribute(.kern, value: kern, range: string.rangeOfComposedCharacterSequence(at: range.location - 1))
            }
        }
    }

    /// Room after each colour code for its swatch, on top of any chip padding.
    static func markSwatches(_ text: NSMutableAttributedString, _ colors: [ChatHexColor]) {
        let string = text.string as NSString
        for color in colors where color.range.length > 0 && NSMaxRange(color.range) <= text.length {
            guard let font = text.attribute(.font, at: color.range.location, effectiveRange: nil) as? NSFont else { continue }
            let last = string.rangeOfComposedCharacterSequence(at: NSMaxRange(color.range) - 1)
            let kern = (text.attribute(.kern, at: last.location, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
            text.addAttribute(.chatHexSwatch, value: NSNumber(value: color.rgb), range: color.range)
            text.addAttribute(.kern, value: kern + ChatHexSwatch.advance(font.pointSize), range: last)
        }
    }

    /// Swatches draw over the selection, like the glyphs beside them.
    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, storage.length > 0, let context = NSGraphicsContext.current?.cgContext else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let all = NSRange(location: 0, length: storage.length)
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        storage.enumerateAttribute(.chatHexSwatch, in: characters) { value, range, _ in
            guard let rgb = value as? NSNumber else { return }
            var code = range
            _ = storage.attribute(.chatHexSwatch, at: range.location, longestEffectiveRange: &code, in: all)
            // Once, with the code's last character, wherever the redraw is cut.
            let last = NSMaxRange(code) - 1
            guard NSLocationInRange(last, characters), let font = storage.attribute(.font, at: last, effectiveRange: nil) as? NSFont else { return }
            let glyph = glyphIndexForCharacter(at: last)
            guard glyph < numberOfGlyphs else { return }
            let fragment = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let at = location(forGlyphAt: glyph)
            var end = fragment.minX + at.x + font.advancement(forCGGlyph: cgGlyph(at: glyph)).width
            if storage.attribute(.chatCodeChip, at: last, effectiveRange: nil) != nil { end += Self.chipPadding(font) }
            let size = font.pointSize, side = ChatHexSwatch.side(size)
            let foot = fragment.minY + at.y + ChatHexSwatch.drop(size)
            let square = CGRect(x: origin.x + end + ChatHexSwatch.lead(size), y: origin.y + foot - side, width: side, height: side)
            ChatHexSwatch.draw(ChatHexColor(range: code, rgb: rgb.uint32Value), in: square, dark: dark, context: context)
        }
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let storage = textStorage, storage.length > 0 {
            let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            let all = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.chatLineFill, in: characters) { value, range, _ in
                guard let color = value as? NSColor else { return }
                color.setFill()
                enumerateLineFragments(forGlyphRange: glyphRange(forCharacterRange: range, actualCharacterRange: nil)) { rect, _, _, _, _ in
                    NSBezierPath.fill(rect.offsetBy(dx: origin.x, dy: origin.y))
                }
            }
            storage.enumerateAttribute(.chatQuoteBar, in: characters) { value, range, _ in
                guard let color = value as? NSColor, let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return }
                color.setFill()
                // Square ends, so the bar of a quote that runs over several lines has no seams.
                enumerateLineFragments(forGlyphRange: glyphRange(forCharacterRange: range, actualCharacterRange: nil)) { rect, _, _, _, _ in
                    NSBezierPath.fill(NSRect(x: origin.x + rect.minX, y: origin.y + rect.minY, width: max(2, (font.pointSize / 6.5).rounded()),
                                             height: rect.height))
                }
            }
            storage.enumerateAttribute(.chatRule, in: characters) { value, range, _ in
                guard let color = value as? NSColor else { return }
                color.setFill()
                enumerateLineFragments(forGlyphRange: glyphRange(forCharacterRange: range, actualCharacterRange: nil)) { rect, _, _, _, _ in
                    NSBezierPath.fill(NSRect(x: origin.x + rect.minX, y: origin.y + rect.midY.rounded(.down), width: rect.width, height: 1))
                }
            }
            storage.enumerateAttribute(.chatCodeChip, in: characters) { value, range, _ in
                guard let color = value as? NSColor else { return }
                var chip = range
                _ = storage.attribute(.chatCodeChip, at: range.location, longestEffectiveRange: &chip, in: all)
                drawChip(chip, color: color, origin: origin)
            }
        }
        // Selection paints over the chips.
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    private func drawChip(_ characters: NSRange, color: NSColor, origin: NSPoint) {
        guard let storage = textStorage, let font = storage.attribute(.font, at: characters.location, effectiveRange: nil) as? NSFont else { return }
        let glyphs = glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
        let string = storage.string as NSString
        let pad = Self.chipPadding(font), lift = font.pointSize * 0.06, radius = font.pointSize / 3
        color.setFill()
        var glyph = glyphs.location
        while glyph < NSMaxRange(glyphs) {
            var line = NSRange()
            let fragment = lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
            let segment = NSIntersectionRange(line, glyphs)
            guard segment.length > 0 else { break }
            glyph = NSMaxRange(segment)
            let finalSegment = NSMaxRange(segment) == NSMaxRange(glyphs)
            // A wrapped segment ends at the break; trailing spaces there are
            // laid out past the line and must not stretch the fill.
            var last = NSMaxRange(segment) - 1
            while !finalSegment, last > segment.location,
                  let scalar = UnicodeScalar(string.character(at: characterIndexForGlyph(at: last))),
                  CharacterSet.whitespacesAndNewlines.contains(scalar) { last -= 1 }
            let start = location(forGlyphAt: segment.location), end = location(forGlyphAt: last)
            var minX = fragment.minX + start.x
            var maxX = fragment.minX + end.x + font.advancement(forCGGlyph: cgGlyph(at: last)).width
            if segment.location == glyphs.location { minX -= pad }
            if finalSegment { maxX += pad }
            minX = max(minX, fragment.minX)
            guard maxX > minX else { continue }
            let baseline = fragment.minY + start.y
            let rect = NSRect(x: origin.x + minX, y: origin.y + baseline - font.ascender - lift,
                              width: maxX - minX, height: font.ascender - font.descender + lift * 2)
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
    }
}
