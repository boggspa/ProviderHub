import AppKit
import ProviderHubRemoteCore

/// One line being put together: runs of text and inline glyphs.
private struct Pen {
    let text = NSMutableAttributedString()
    var isEmpty: Bool { text.length == 0 }
    func add(_ string: String, _ font: NSFont, _ color: NSColor, _ extra: [NSAttributedString.Key: Any] = [:]) {
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        for (key, value) in extra { attributes[key] = value }
        text.append(NSAttributedString(string: string, attributes: attributes))
    }
    func add(_ glyph: NSAttributedString) { text.append(glyph) }
}

/// NSParagraphStyle compares the blocks of a table by identity, so a table
/// rendered a second time must be made of the same objects or every one of
/// its paragraphs would read as changed.
final class TableCache {
    static let shared = TableCache()
    private var tables: [String: NSTextTable] = [:]
    private var cells: [String: NSTextTableBlock] = [:]

    func table(_ id: String, columns: Int) -> NSTextTable {
        let key = id + "/" + String(columns)
        if let known = tables[key] { return known }
        let table = NSTextTable()
        table.numberOfColumns = columns
        table.layoutAlgorithm = .automaticLayoutAlgorithm
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        table.setContentWidth(100, type: .percentageValueType)
        tables[key] = table
        return table
    }

    func cell(_ id: String, table: NSTextTable, row: Int, column: Int, padX: CGFloat, padY: CGFloat) -> NSTextTableBlock {
        let key = "\(id)/\(table.numberOfColumns)/\(row)/\(column)"
        if let known = cells[key] { return known }
        let block = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
        block.setWidth(padX, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(padX, type: .absoluteValueType, for: .padding, edge: .maxX)
        block.setWidth(padY, type: .absoluteValueType, for: .padding, edge: .minY)
        block.setWidth(padY, type: .absoluteValueType, for: .padding, edge: .maxY)
        cells[key] = block
        return block
    }

    /// Only when the whole transcript is about to be replaced. Remembered
    /// Markdown holds these tables, so it goes with them.
    func removeAll() {
        tables.removeAll(); cells.removeAll()
        MarkdownRenderer.forget()
    }
}

enum TranscriptRenderer {
    typealias Attributes = [NSAttributedString.Key: Any]

    static func paragraphStyle(before: CGFloat = 0, after: CGFloat = 0, first: CGFloat = 0, head: CGFloat = 0, tail: CGFloat = 0,
                               lineSpacing: CGFloat = 0, alignment: NSTextAlignment = .left,
                               mode: NSLineBreakMode = .byWordWrapping, tabs: [NSTextTab] = []) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacingBefore = before
        style.paragraphSpacing = after
        style.firstLineHeadIndent = first
        style.headIndent = head
        style.tailIndent = tail
        style.lineSpacing = lineSpacing
        style.alignment = alignment
        style.lineBreakMode = mode
        style.tabStops = tabs
        return style
    }

    /// Ends the line and gives its paragraph a style. `inline` goes on the
    /// words only; `whole` also covers the line end, as paragraph-wide marks must.
    private static func append(_ pen: Pen, style: NSParagraphStyle, inline: Attributes = [:], whole: Attributes = [:],
                               to out: NSMutableAttributedString) {
        let start = out.length
        out.append(pen.text)
        if !inline.isEmpty, pen.text.length > 0 { out.addAttributes(inline, range: NSRange(location: start, length: pen.text.length)) }
        let font = pen.text.length > 0 ? pen.text.attribute(.font, at: pen.text.length - 1, effectiveRange: nil) as? NSFont : nil
        out.append(NSAttributedString(string: "\n", attributes: [.font: font ?? NSFont.systemFont(ofSize: 13)]))
        let range = NSRange(location: start, length: out.length - start)
        out.addAttribute(.paragraphStyle, value: style, range: range)
        if !whole.isEmpty { out.addAttributes(whole, range: range) }
    }

    /// Room either side of a chip, kerned in so the words themselves stay as
    /// written and a copy returns exactly what was sent.
    static func padChips(_ text: NSMutableAttributedString, from start: Int = 0) {
        let string = text.string as NSString
        var chips: [NSRange] = []
        text.enumerateAttribute(.chip, in: NSRange(location: start, length: text.length - start)) { value, range, _ in
            if value != nil, range.length > 0 { chips.append(range) }
        }
        for range in chips {
            guard let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { continue }
            let kern = font.pointSize * 0.3
            text.addAttribute(.kern, value: kern, range: string.rangeOfComposedCharacterSequence(at: NSMaxRange(range) - 1))
            if range.location > start {
                let before = string.rangeOfComposedCharacterSequence(at: range.location - 1)
                let unit = string.character(at: before.location)
                if unit != 0x2028, unit != 0x0A, unit != 0x09 { text.addAttribute(.kern, value: kern, range: before) }
            }
        }
    }

    /// "+2 −1" in the diff colours; nothing when a patch changed no lines.
    private static func counts(_ added: Int, _ removed: Int, _ fonts: TranscriptFonts, _ pen: Pen) {
        guard added + removed > 0 else { return }
        pen.add("  +\(added)", fonts.smallMono, Theme.added)
        pen.add(" \u{2212}\(removed)", fonts.smallMono, Theme.removed)
    }

    // MARK: Segments

    static func render(_ key: SegmentKey, fonts: TranscriptFonts) -> NSAttributedString {
        let out = NSMutableAttributedString()
        // A reply's Markdown is fixed piece by piece as it is rendered.
        defer { if key.entries.first?.role != "assistant" || key.kind != .entry { fix(out) } }
        switch key.kind {
        case .speaker: speaker(key, fonts, out)
        case .entry:
            switch key.entries.first?.role {
            case "user": user(key, fonts, out)
            case "assistant": assistant(key, fonts, out)
            case "tool":
                toolRow(key.entries[0], brand: key.brand, live: !key.live.isEmpty, open: key.open, gap: key.gap, indent: 0, rail: nil, fonts, out)
            case "question": question(key, fonts, out)
            default: notice(key, fonts, out)
            }
        case .fold: fold(key, fonts, out)
        case .changes: changes(key, fonts, out)
        case .older:
            let pen = Pen()
            if key.flags.contains("loading") { pen.add("Loading earlier messages…", fonts.small, Theme.secondaryInk) }
            else { pen.add("Load earlier messages", fonts.small, Theme.secondaryInk, [.link: "phr:older" as NSString]) }
            append(pen, style: paragraphStyle(after: fonts.z(4), alignment: .center), to: out)
        case .thinking:
            let pen = Pen()
            pen.add("Thinking…", fonts.body, Theme.secondaryInk)
            append(pen, style: paragraphStyle(before: key.gap), to: out)
        case .invitation:
            let title = Pen(), detail = Pen()
            title.add(key.note, fonts.body, Theme.ink)
            detail.add(key.detail, fonts.small, Theme.secondaryInk)
            let inset = fonts.z(90)
            append(title, style: paragraphStyle(before: key.gap, first: inset, head: inset, tail: -inset, alignment: .center), to: out)
            append(detail, style: paragraphStyle(before: fonts.z(6), first: inset, head: inset, tail: -inset, lineSpacing: fonts.z(2), alignment: .center), to: out)
        case .opening:
            let pen = Pen()
            pen.add("Opening conversation…", fonts.small, Theme.secondaryInk)
            append(pen, style: paragraphStyle(before: key.gap, alignment: .center), to: out)
        }
        return out
    }

    /// The storage will substitute fonts for symbols the system font lacks;
    /// doing it first keeps a rendered stretch equal to what the storage holds.
    static func fix(_ out: NSMutableAttributedString, from start: Int = 0) {
        if out.length > start { out.fixAttributes(in: NSRange(location: start, length: out.length - start)) }
    }

    private static func speaker(_ key: SegmentKey, _ fonts: TranscriptFonts, _ out: NSMutableAttributedString) {
        guard let entry = key.entries.first else { return }
        let pen = Pen()
        pen.add(InlineGlyph.mark(key.brand, size: fonts.z(15), beside: fonts.speaker))
        let member = entry.memberName
        pen.add("  " + (member.isEmpty ? key.brand.label : member), fonts.speaker, Theme.ink)
        if !member.isEmpty { pen.add("  " + key.brand.label, fonts.small, Theme.secondaryInk) }
        if !key.note.isEmpty { pen.add("  " + key.note, fonts.tiny, Theme.tertiaryInk) }
        append(pen, style: paragraphStyle(before: key.gap, mode: .byTruncatingTail), to: out)
    }

    private static func user(_ key: SegmentKey, _ fonts: TranscriptFonts, _ out: NSMutableAttributedString) {
        let entry = key.entries[0]
        let padX = fonts.z(13), padY = fonts.z(8), inset = fonts.z(56)
        var gap = key.gap
        if !entry.attachments.isEmpty {
            let pen = Pen()
            for (index, file) in entry.attachments.enumerated() {
                if index > 0 { pen.add("    ", fonts.small, Theme.secondaryInk) }
                pen.add(InlineGlyph.symbol("paperclip", tint: .secondary, size: fonts.z(10.5), beside: fonts.small))
                pen.add(" " + file.name + " · " + Theme.bytes(file.size), fonts.small, Theme.secondaryInk)
            }
            append(pen, style: paragraphStyle(before: gap, first: inset, head: inset, alignment: .right, mode: .byTruncatingMiddle), to: out)
            gap = fonts.z(6)
        }
        guard !entry.text.isEmpty else { return }
        let label = key.team ? "User: " : ""
        let text = NSMutableAttributedString()
        if !label.isEmpty { text.append(NSAttributedString(string: label, attributes: [.font: fonts.bold, .foregroundColor: Theme.ink])) }
        text.append(NSAttributedString(string: entry.text, attributes: [.font: fonts.body, .foregroundColor: Theme.ink]))
        // A tag is marked only where the text still reads `@` and the name it
        // was recorded with, as the other shells draw it.
        let offset = (label as NSString).length, string = entry.text as NSString
        for (index, mention) in entry.mentions.enumerated() where index < key.accents.count {
            let name = Array(mention.name.utf16)
            guard !name.isEmpty, mention.start >= 0, mention.length == name.count + 1, mention.start <= string.length,
                  mention.length <= string.length - mention.start, string.character(at: mention.start) == 0x40,
                  Mentions.reads(string, at: mention.start + 1, name) else { continue }
            var range = string.rangeOfComposedCharacterSequences(for: NSRange(location: mention.start, length: mention.length))
            range.location += offset
            let accent = Theme.accent(key.accents[index])
            text.addAttributes([.font: Theme.font(fonts.size, .semibold), .foregroundColor: accent,
                                .chip: accent.withAlphaComponent(0.18)], range: range)
        }
        padChips(text)

        let available = max(60, key.width - inset - padX * 2), lineSpacing = fonts.z(2.5)
        let single = !entry.text.contains("\n") && ceil(text.size().width) <= available
        var head = inset + padX
        if !single {
            // The bubble hugs its longest line: measure the wrapped text, then
            // start the column that far from the right edge.
            let measured = NSMutableAttributedString(attributedString: text)
            measured.addAttribute(.paragraphStyle, value: paragraphStyle(lineSpacing: lineSpacing),
                                  range: NSRange(location: 0, length: measured.length))
            let bounds = measured.boundingRect(with: NSSize(width: available, height: .greatestFiniteMagnitude),
                                               options: [.usesLineFragmentOrigin, .usesFontLeading])
            head = max(inset + padX, key.width - padX - ceil(bounds.width) - 1)
        }
        let block = BlockStyle(id: key.id, fill: .bubble, radius: fonts.z(15), padX: padX, padTop: padY, padBottom: padY,
                               ascent: fonts.body.ascender, descent: -fonts.body.descender, hug: single)
        let start = out.length
        out.append(text)
        out.append(NSAttributedString(string: "\n", attributes: [.font: fonts.body]))
        let whole = NSRange(location: start, length: out.length - start)
        out.addAttribute(.block, value: block, range: whole)
        let combined = out.string as NSString
        var location = start
        while location < NSMaxRange(whole) {
            let paragraph = combined.paragraphRange(for: NSRange(location: location, length: 0))
            let isFirst = paragraph.location == start, isLast = NSMaxRange(paragraph) >= NSMaxRange(whole)
            out.addAttribute(.paragraphStyle, value: paragraphStyle(before: isFirst ? gap + padY : 0, after: isLast ? padY : 0, first: head, head: head,
                                                                    tail: -padX, lineSpacing: lineSpacing, alignment: single ? .right : .left),
                             range: paragraph)
            location = NSMaxRange(paragraph)
        }
    }

    private static func assistant(_ key: SegmentKey, _ fonts: TranscriptFonts, _ out: NSMutableAttributedString) {
        let entry = key.entries[0]
        let reply = ChatReplySources.split(entry.text)
        if ChatReplySources.isBlank(reply.body) {
            let pen = Pen()
            pen.add("Thinking…", fonts.body, Theme.secondaryInk)
            append(pen, style: paragraphStyle(before: key.gap), to: out)
        } else {
            MarkdownRenderer.render(reply.body, id: key.id, gap: key.gap, lenient: entry.isLive || !key.live.isEmpty,
                                    copied: key.flags.first, fonts: fonts, into: out)
        }
        let rest = out.length
        defer { fix(out, from: ChatReplySources.isBlank(reply.body) ? 0 : rest) }
        guard !reply.links.isEmpty else { return }
        let pen = Pen()
        pen.add(InlineGlyph.symbol("magnifyingglass", tint: .secondary, size: fonts.z(10), beside: fonts.smallMedium))
        pen.add(" \(reply.links.count) " + (reply.links.count == 1 ? "source" : "sources"), fonts.smallMedium, Theme.ink)
        var hosts: [String] = []
        for link in reply.links where !hosts.contains(link.host) { hosts.append(link.host) }
        pen.add("  " + hosts.prefix(3).joined(separator: " · "), fonts.small, Theme.secondaryInk)
        append(pen, style: paragraphStyle(before: fonts.z(8), tail: -fonts.z(20), mode: .byTruncatingTail),
               inline: [.link: "phr:sources:" + entry.id as NSString], whole: [.disclosure: key.open ? 1 : 0], to: out)
        guard key.open else { return }
        for link in reply.links {
            let row = Pen()
            if let url = URL(string: link.url) { row.add(link.title.isEmpty ? link.host : link.title, fonts.small, Theme.link, [.link: url]) }
            else { row.add(link.title, fonts.small, Theme.ink) }
            row.add("  " + link.host, fonts.tiny, Theme.tertiaryInk)
            append(row, style: paragraphStyle(before: fonts.z(4), first: fonts.z(18), head: fonts.z(18), mode: .byTruncatingTail),
                   whole: [.rail: fonts.z(7)], to: out)
        }
    }

    /// One tool call in the Mac's phrasing: its glyph in the speaker's accent,
    /// a verb, what it acted on and any quieter context.
    private static func toolRow(_ entry: RemoteEntry, brand: Presentation, live: Bool, open: Bool, gap: CGFloat, indent: CGFloat,
                                rail: CGFloat?, _ fonts: TranscriptFonts, _ out: NSMutableAttributedString) {
        let item = TranscriptItem(entry: entry)
        let display = ChatToolDisplay.describe(tool: item.tool, summary: item.summary ?? item.text, live: live && entry.detail == "Running…")
        let pen = Pen()
        pen.add(InlineGlyph.tool(ChatToolDisplay.glyph(item.tool), accentHex: brand.accentHex, size: fonts.z(15), beside: fonts.verb))
        pen.add("  " + display.verb, fonts.verb, Theme.ink)
        if !display.subject.isEmpty { pen.add("  " + display.subject, display.code ? fonts.smallMono : fonts.small, Theme.secondaryInk) }
        if !display.context.isEmpty { pen.add("  " + display.context, fonts.small, Theme.tertiaryInk) }
        if entry.isError {
            pen.add("  ", fonts.small, Theme.failure)
            pen.add(InlineGlyph.symbol("exclamationmark.triangle.fill", tint: .failure, size: fonts.z(10), beside: fonts.verb))
        }
        if entry.tool == "apply_patch" {
            if let counted = ChatPatchStats.count(entry.detail.isEmpty ? entry.text : entry.detail) {
                counts(counted.added, counted.removed, fonts, pen)
            }
            if entry.changedFiles.count > 1 { pen.add("  \(entry.changedFiles.count) files", fonts.small, Theme.secondaryInk) }
        }
        var whole: Attributes = [.disclosure: open ? 1 : 0]
        if let rail { whole[.rail] = rail }
        let tip = display.command ?? (item.summary ?? item.text).components(separatedBy: "\n").first ?? ""
        append(pen, style: paragraphStyle(before: gap, first: indent, head: indent, tail: -fonts.z(20), mode: .byTruncatingMiddle),
               inline: [.link: "phr:tool:" + entry.id as NSString, .toolTip: String(tip.prefix(400))], whole: whole, to: out)
        if open { toolDetail(entry, display: display, indent: indent, rail: rail, fonts, out) }
    }

    /// How many lines of output an opened row shows before it says how many more there are.
    static let detailLines = 14

    private static func toolDetail(_ entry: RemoteEntry, display: ChatToolDisplay, indent: CGFloat, rail: CGFloat?,
                                   _ fonts: TranscriptFonts, _ out: NSMutableAttributedString) {
        let padX = fonts.z(10), padY = fonts.z(8)
        let pen = Pen()
        var font = fonts.smallMono
        if entry.tool == "todo_write", let todos = ChatTodoChecklist.parse(entry.detail) {
            font = fonts.small
            for (index, todo) in todos.enumerated() {
                if index > 0 { pen.add("\u{2028}", font, Theme.ink) }
                checklistItem(todo, fonts, into: pen)
            }
        } else {
            var lines: [(String, NSColor)] = []
            if let command = display.command {
                lines += command.components(separatedBy: "\n").map { ($0, Theme.ink) }
            }
            let detail = entry.detail.isEmpty ? (display.command == nil ? entry.text : "") : entry.detail
            let rows = detail.isEmpty ? [] : detail.components(separatedBy: "\n")
            let patch = rows.contains { $0.hasPrefix("@@") || $0.hasPrefix("+++ ") || $0.hasPrefix("--- ") || $0.hasPrefix("*** ") }
            lines += rows.map { ($0, patch ? diffColor($0) : (display.command == nil ? Theme.ink : Theme.secondaryInk)) }
            if lines.isEmpty { lines = [("No output.", Theme.tertiaryInk)] }
            for (index, line) in lines.prefix(detailLines).enumerated() {
                if index > 0 { pen.add("\u{2028}", font, Theme.ink) }
                pen.add(String(line.0.prefix(400)), font, line.1)
            }
            if lines.count > detailLines {
                pen.add("\u{2028}… \(lines.count - detailLines) more lines", font, Theme.tertiaryInk)
            }
        }
        let block = BlockStyle(id: "detail-" + entry.id, fill: .well, radius: fonts.z(8), padX: padX, padTop: padY, padBottom: padY,
                               ascent: font.ascender, descent: -font.descender)
        var whole: Attributes = [.block: block]
        if let rail { whole[.rail] = rail }
        append(pen, style: paragraphStyle(before: fonts.z(5) + padY, after: padY, first: indent + padX, head: indent + padX, tail: -padX,
                                          lineSpacing: fonts.z(1.5), mode: .byCharWrapping), whole: whole, to: out)
    }

    private static func checklistItem(_ todo: ChatTodoItem, _ fonts: TranscriptFonts, into pen: Pen) {
        let done = todo.status == .completed, doing = todo.status == .inProgress
        pen.add(done ? "✓  " : doing ? "◐  " : "○  ", fonts.small, done || !doing ? Theme.secondaryInk : Theme.ink)
        var extra: Attributes = [:]
        if done { extra[.strikethroughStyle] = NSUnderlineStyle.single.rawValue; extra[.strikethroughColor] = Theme.tertiaryInk }
        pen.add(todo.content, doing ? fonts.smallMedium : fonts.small, done ? Theme.secondaryInk : Theme.ink, extra)
        if !todo.owner.isEmpty { pen.add("  " + todo.owner, fonts.tiny, Theme.tertiaryInk) }
    }

    static func diffColor(_ line: String) -> NSColor {
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("@@") || line.hasPrefix("*** ") || line.hasPrefix("diff ") {
            return Theme.secondaryInk
        }
        if line.hasPrefix("+") { return Theme.added }
        if line.hasPrefix("-") { return Theme.removed }
        return Theme.ink
    }

    /// A run of tool calls under one "Worked" line, opened in place.
    private static func fold(_ key: SegmentKey, _ fonts: TranscriptFonts, _ out: NSMutableAttributedString) {
        let items = key.entries.map(TranscriptItem.init)
        let summary = ChatToolFoldSummary.collect(items)
        let live = !key.live.isEmpty
        let pen = Pen()
        for glyph in summary.glyphs {
            pen.add(InlineGlyph.tool(glyph, accentHex: key.brand.accentHex, size: fonts.z(15), beside: fonts.verb))
            pen.add(" ", fonts.tiny, Theme.ink)
        }
        pen.add(" " + (live ? "Working" : "Worked"), fonts.verb, Theme.ink)
        pen.add("  · " + summary.activity + (summary.files > 0 ? " · \(summary.files) " + (summary.files == 1 ? "file" : "files") : ""),
                fonts.small, Theme.secondaryInk)
        if let counted = summary.stats { counts(counted.added, counted.removed, fonts, pen) }
        if summary.failed {
            pen.add("  ", fonts.small, Theme.failure)
            pen.add(InlineGlyph.symbol("exclamationmark.triangle.fill", tint: .failure, size: fonts.z(10), beside: fonts.verb))
        }
        if !key.open, live, !summary.latest.isEmpty { pen.add("   " + summary.latest, fonts.small, Theme.tertiaryInk) }
        append(pen, style: paragraphStyle(before: key.gap, tail: -fonts.z(20), mode: .byTruncatingTail),
               inline: [.link: "phr:fold:" + key.id as NSString], whole: [.disclosure: key.open ? 1 : 0], to: out)
        guard key.open else { return }
        for entry in key.entries {
            toolRow(entry, brand: key.brand, live: key.live.contains(entry.id), open: key.openTools.contains(entry.id),
                    gap: fonts.z(5), indent: fonts.z(20), rail: fonts.z(7), fonts, out)
        }
    }

    /// What a Team's turn did to files: one row per file, opened to its diff.
    private static func changes(_ key: SegmentKey, _ fonts: TranscriptFonts, _ out: NSMutableAttributedString) {
        var changes = ChatTurnChanges.collect(key.entries.map(TranscriptItem.init))
        if key.summary != .null {
            changes.files = key.summary["files"].rows.map { row in
                ChatTurnChanges.File(path: row["path"].text, members: row["members"].rows.map(\.text), added: row["added"].int,
                                     removed: row["removed"].int, diff: row["diff"].text)
            }
        }
        let files = key.flags.contains("all") ? changes.files : Array(changes.files.prefix(6))
        let padX = fonts.z(12), padY = fonts.z(9)
        let block = BlockStyle(id: key.id, fill: .card, radius: fonts.z(10), padX: padX, padTop: padY, padBottom: padY,
                               ascent: fonts.verb.ascender, descent: -fonts.small.descender)
        let start = out.length
        let header = Pen()
        header.add(InlineGlyph.tool("apply_patch", accentHex: "", size: fonts.z(14), beside: fonts.verb))
        header.add("  " + (changes.files.count == 1 ? "1 file changed" : "\(changes.files.count) files changed"), fonts.verb, Theme.ink)
        header.add("  this turn", fonts.small, Theme.secondaryInk)
        counts(changes.added, changes.removed, fonts, header)
        append(header, style: paragraphStyle(before: key.gap + padY, first: padX, head: padX, tail: -padX, mode: .byTruncatingTail), to: out)
        for file in files {
            let open = key.flags.contains(key.id + "|" + file.path)
            let row = Pen()
            row.add((file.path as NSString).lastPathComponent, fonts.smallMono, Theme.ink)
            let folder = (file.path as NSString).deletingLastPathComponent
            if !folder.isEmpty { row.add("  " + folder, fonts.smallMono, Theme.tertiaryInk) }
            if !file.members.isEmpty { row.add("  " + file.members.joined(separator: ", "), fonts.small, Theme.secondaryInk) }
            counts(file.added, file.removed, fonts, row)
            append(row, style: paragraphStyle(before: fonts.z(7), first: padX, head: padX, tail: -(padX + fonts.z(20)), mode: .byTruncatingMiddle),
                   inline: [.link: "phr:change:" + key.id + "|" + file.path as NSString], whole: [.disclosure: open ? 1 : 0], to: out)
            guard open else { continue }
            let body = Pen()
            if file.diff.isEmpty { body.add("No textual diff was recorded for this file.", fonts.small, Theme.secondaryInk) }
            else {
                let lines = file.diff.components(separatedBy: "\n")
                for (index, line) in lines.prefix(60).enumerated() {
                    if index > 0 { body.add("\u{2028}", fonts.smallMono, Theme.ink) }
                    body.add(String(line.prefix(400)), fonts.smallMono, diffColor(line))
                }
                if lines.count > 60 { body.add("\u{2028}… \(lines.count - 60) more lines", fonts.smallMono, Theme.tertiaryInk) }
            }
            append(body, style: paragraphStyle(before: fonts.z(5), first: padX + fonts.z(10), head: padX + fonts.z(10), tail: -padX,
                                               lineSpacing: fonts.z(1.5), mode: .byCharWrapping), to: out)
        }
        if changes.files.count > files.count {
            let more = Pen()
            more.add("Show \(changes.files.count - files.count) more", fonts.small, Theme.secondaryInk, [.link: "phr:changes-all:" + key.id as NSString])
            append(more, style: paragraphStyle(before: fonts.z(7), first: padX, head: padX, tail: -padX), to: out)
        }
        let whole = NSRange(location: start, length: out.length - start)
        out.addAttribute(.block, value: block, range: whole)
        // The last paragraph keeps the card's bottom padding clear of what follows.
        let last = (out.string as NSString).paragraphRange(for: NSRange(location: out.length - 1, length: 0))
        if let style = (out.attribute(.paragraphStyle, at: last.location, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
            style.paragraphSpacing = padY
            out.addAttribute(.paragraphStyle, value: style, range: last)
        }
    }

    /// Notices read as quiet centred lines; a Team checkpoint names its
    /// speaker, and a member whose requests kept failing gets one red line.
    private static func notice(_ key: SegmentKey, _ fonts: TranscriptFonts, _ out: NSMutableAttributedString) {
        let entry = key.entries[0]
        let pen = Pen()
        guard entry.role == "notice" else {
            pen.add(entry.text, fonts.small, entry.isError ? Theme.failure : Theme.secondaryInk)
            append(pen, style: paragraphStyle(before: key.gap, lineSpacing: fonts.z(2)), to: out)
            return
        }
        let member = key.note.isEmpty ? nil : key.note
        switch ChatNotice.style(entry.text) {
        case .failure: pen.add(ChatNotice.failureLine(entry.text, member: member), fonts.small, Theme.failure)
        case .checkpoint: pen.add(ChatNotice.checkpointLine(entry.text, member: member), fonts.small, Theme.secondaryInk)
        default: pen.add(entry.text, fonts.small, entry.isError ? Theme.failure : Theme.secondaryInk)
        }
        let inset = fonts.z(40)
        append(pen, style: paragraphStyle(before: key.gap, first: inset, head: inset, tail: -inset, lineSpacing: fonts.z(2), alignment: .center), to: out)
    }

    /// A question's record in the transcript. While it is pending its
    /// controls are the card docked above the composer.
    private static func question(_ key: SegmentKey, _ fonts: TranscriptFonts, _ out: NSMutableAttributedString) {
        guard let question = key.entries[0].question else { return }
        let pending = question.status == "pending"
        let padX = fonts.z(12), padY = fonts.z(10)
        let block = BlockStyle(id: key.id, fill: .card, radius: fonts.z(10), padX: padX, padTop: padY, padBottom: padY,
                               ascent: fonts.smallMedium.ascender, descent: -fonts.tiny.descender)
        let start = out.length
        let head = Pen()
        head.add(question.asker + (pending ? " asks" : " asked"), fonts.smallMedium, key.brand.accent)
        append(head, style: paragraphStyle(before: key.gap + padY, first: padX, head: padX, tail: -padX), to: out)
        for item in question.questions {
            let line = Pen()
            line.add(item.question, fonts.body, Theme.ink)
            append(line, style: paragraphStyle(before: fonts.z(6), first: padX, head: padX, tail: -padX, lineSpacing: fonts.z(2.5)), to: out)
            if let values = question.answers[item.id], !values.isEmpty {
                let answer = Pen()
                answer.add("✓  " + values.joined(separator: "; "), fonts.smallMedium, key.brand.accent)
                append(answer, style: paragraphStyle(before: fonts.z(3), first: padX, head: padX, tail: -padX), to: out)
            }
        }
        let state = Pen()
        state.add(pending ? (question.mode == "wait" ? "Waiting for you · answer below" : "Answer when ready · below")
                  : question.status == "answered" ? "Answered" : question.status == "dismissed" ? "Dismissed · no answer sent" : "Cancelled · no answer sent",
                  fonts.tiny, Theme.secondaryInk)
        append(state, style: paragraphStyle(before: fonts.z(6), after: padY, first: padX, head: padX, tail: -padX), to: out)
        out.addAttribute(.block, value: block, range: NSRange(location: start, length: out.length - start))
    }
}

/// Markdown blocks as attributed text. The layout manager draws what an
/// attribute cannot: the well behind code, the chip behind inline code, the
/// bar beside a quote and the frame of a table.
struct MarkdownRenderer {
    let fonts: TranscriptFonts
    /// The entry's id and the section's number; blocks number from it so each
    /// has a stable identity.
    let id: String
    /// The block whose Copy link reads "Copied" for a moment.
    let copied: String?
    let out: NSMutableAttributedString
    private var count = 0
    private var previous = Kind.none

    private enum Kind: UInt8 { case none, paragraph, heading, list, boxed }
    private struct Marker { var text: String; var column: CGFloat; var numbered: Bool }
    private static let bullets = ["•", "◦", "▪"]

    /// A finished section of a reply and what it drew. A streaming reply
    /// changes only its last section, so every update would otherwise read
    /// and draw the whole reply again.
    private struct Remembered: Hashable {
        var source: String
        var id: String
        var previous: Kind
        var lead: CGFloat
        var copied: String?
        var zoom: CGFloat
    }
    private static var remembered: [Remembered: (text: NSAttributedString, last: Kind)] = [:]
    static func forget() { remembered.removeAll() }

    private init(fonts: TranscriptFonts, id: String, copied: String?, out: NSMutableAttributedString) {
        self.fonts = fonts; self.id = id; self.copied = copied; self.out = out
    }

    /// A reply's Markdown into `out`. `gap` is the space above its first block.
    static func render(_ source: String, id: String, gap: CGFloat, lenient: Bool, copied: String?, fonts: TranscriptFonts,
                       into out: NSMutableAttributedString) {
        let sections = Markdown.sections(source)
        var previous = Kind.none
        for (index, section) in sections.enumerated() {
            let sectionID = id + "#" + String(index), live = lenient && index == sections.count - 1
            let key = Remembered(source: section, id: sectionID, previous: previous, lead: index == 0 ? gap : -1,
                                 copied: copied.flatMap { $0.hasPrefix(sectionID + ".") ? $0 : nil }, zoom: fonts.zoom)
            if !live, let known = remembered[key] {
                out.append(known.text); previous = known.last
                continue
            }
            let piece = NSMutableAttributedString()
            var renderer = MarkdownRenderer(fonts: fonts, id: sectionID, copied: key.copied, out: piece)
            renderer.previous = previous
            renderer.emit(Markdown.parse(section, lenient: live), lead: index == 0 ? gap : nil, indent: 0, quotes: [], color: Theme.ink,
                          marker: nil, depth: 0)
            TranscriptRenderer.fix(piece)
            previous = renderer.previous
            // The section still being written changes with every delta; only settled ones are kept.
            if !live {
                if remembered.count > 2000 { remembered.removeAll() }
                remembered[key] = (NSAttributedString(attributedString: piece), previous)
            }
            out.append(piece)
        }
    }

    private func kind(_ block: Markdown.Block) -> Kind {
        switch block {
        case .paragraph: return .paragraph
        case .heading: return .heading
        case .list: return .list
        default: return .boxed
        }
    }

    /// The space above a block, from what it follows.
    private func spacing(before block: Markdown.Block) -> CGFloat {
        let size = fonts.size, next = kind(block)
        if previous == .heading { return size * 0.5 }
        if case .heading(let level, _) = block { return size * (level <= 2 ? 1.3 : 1.05) }
        if next == .boxed || previous == .boxed { return size * 0.85 }
        if next == .list || previous == .list { return size * 0.6 }
        return size * 0.75
    }

    private mutating func emit(_ blocks: [Markdown.Block], lead: CGFloat?, indent: CGFloat, quotes: [CGFloat], color: NSColor,
                               marker: Marker?, depth: Int) {
        var pending = marker
        for (index, block) in blocks.enumerated() {
            var before = index == 0 ? lead ?? spacing(before: block) : spacing(before: block)
            // A list item that opens with a block other than text still shows its marker.
            if let waiting = pending, !isText(block) {
                paragraph([], font: fonts.body, color: color, before: before, indent: indent, quotes: quotes, marker: waiting)
                pending = nil; before = fonts.size * 0.3
            }
            switch block {
            case .paragraph(let inlines):
                paragraph(inlines, font: fonts.body, color: color, before: before, indent: indent, quotes: quotes, marker: pending)
            case .heading(let level, let inlines):
                paragraph(inlines, font: fonts.headings[min(level, 3) - 1], color: color, before: before, indent: indent, quotes: quotes, marker: pending)
            case .code(let language, let text):
                code(language: language, text: text, before: before, indent: indent, quotes: quotes)
            case .quote(let inner):
                let bar = indent + fonts.z(1)
                previous = .none
                emit(inner, lead: before, indent: indent + fonts.size * 0.95, quotes: quotes + [bar], color: Theme.secondaryInk, marker: nil, depth: depth)
            case .list(let ordered, let start, let tight, let items):
                var width = fonts.size * 1.5
                if ordered {
                    let widest = NSAttributedString(string: "\(start + items.count - 1).", attributes: [.font: fonts.body]).size().width
                    width = max(fonts.size * 1.75, ceil(widest) + fonts.size * 0.6)
                }
                for (number, item) in items.enumerated() {
                    let text = ordered ? "\(start + number)." : Self.bullets[min(depth, Self.bullets.count - 1)]
                    previous = .none
                    emit(item, lead: number == 0 ? before : fonts.size * (tight ? 0.3 : 0.65), indent: indent + width, quotes: quotes, color: color,
                         marker: Marker(text: text, column: indent, numbered: ordered), depth: depth + 1)
                }
            case .table(let header, let alignments, let rows):
                table(header: header, alignments: alignments, rows: rows, before: before, indent: indent, quotes: quotes, color: color)
            case .rule:
                let start = out.length
                out.append(NSAttributedString(string: " \n", attributes: [.font: Theme.font(fonts.size * 0.5)]))
                let range = NSRange(location: start, length: 2)
                out.addAttribute(.paragraphStyle, value: TranscriptRenderer.paragraphStyle(before: before, first: indent, head: indent), range: range)
                out.addAttribute(.rule, value: indent, range: range)
                mark(quotes, range)
            }
            pending = nil
            previous = kind(block)
        }
    }

    private func isText(_ block: Markdown.Block) -> Bool {
        switch block { case .paragraph, .heading: return true; default: return false }
    }

    private func mark(_ quotes: [CGFloat], _ range: NSRange) {
        if !quotes.isEmpty { out.addAttribute(.quoteBars, value: quotes.map { NSNumber(value: Double($0)) } as NSArray, range: range) }
    }

    private func paragraph(_ inlines: [Markdown.Inline], font: NSFont, color: NSColor, before: CGFloat, indent: CGFloat,
                           quotes: [CGFloat], marker: Marker?) {
        let start = out.length
        var style = TranscriptRenderer.paragraphStyle(before: before, first: indent, head: indent, lineSpacing: fonts.z(font === fonts.body ? 2.5 : 1.5))
        if let marker {
            // A right tab ends the marker just before the text, so "9." and
            // "10." line up on their full stops and the item hangs under its words.
            let gap = fonts.size * 0.45
            style = TranscriptRenderer.paragraphStyle(before: before, first: marker.column, head: indent, lineSpacing: fonts.z(2.5),
                tabs: [NSTextTab(textAlignment: .right, location: indent - gap, options: [:]),
                       NSTextTab(textAlignment: .left, location: indent, options: [:])])
            out.append(NSAttributedString(string: "\t" + marker.text + "\t",
                                          attributes: [.font: fonts.body, .foregroundColor: marker.numbered ? color : Theme.secondaryInk]))
        }
        let content = out.length
        inline(inlines, base: font, color: color)
        TranscriptRenderer.padChips(out, from: content)
        out.append(NSAttributedString(string: "\n", attributes: [.font: font]))
        let range = NSRange(location: start, length: out.length - start)
        out.addAttribute(.paragraphStyle, value: style, range: range)
        mark(quotes, range)
    }

    private func inline(_ inlines: [Markdown.Inline], base: NSFont, color: NSColor, bold: Bool = false, italic: Bool = false,
                        strike: Bool = false, link: URL? = nil, pending: Bool = false) {
        func attributes(_ font: NSFont) -> TranscriptRenderer.Attributes {
            var result: TranscriptRenderer.Attributes = [.font: font, .foregroundColor: link != nil || pending ? Theme.link : color]
            if strike { result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link { result[.link] = link }
            return result
        }
        for item in inlines {
            switch item {
            case .text(let text):
                out.append(NSAttributedString(string: text, attributes: attributes(fonts.variant(base, bold: bold, italic: italic))))
            case .code(let code):
                var result = attributes(base === fonts.body ? fonts.inlineCode : Theme.mono(base.pointSize * 0.94))
                result[.chip] = Theme.selection
                out.append(NSAttributedString(string: code, attributes: result))
            case .strong(let inner):
                inline(inner, base: base, color: color, bold: true, italic: italic, strike: strike, link: link, pending: pending)
            case .emphasis(let inner):
                inline(inner, base: base, color: color, bold: bold, italic: true, strike: strike, link: link, pending: pending)
            case .strike(let inner):
                inline(inner, base: base, color: color, bold: bold, italic: italic, strike: true, link: link, pending: pending)
            case .link(let label, let address):
                // Only web links open; anything else keeps its words and is not a link.
                let url = URL(string: address).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
                inline(label, base: base, color: color, bold: bold, italic: italic, strike: strike, link: url ?? link,
                       pending: pending || address.isEmpty)
            case .lineBreak:
                out.append(NSAttributedString(string: "\u{2028}", attributes: [.font: base]))
            }
        }
    }

    private mutating func code(language: String, text: String, before: CGFloat, indent: CGFloat, quotes: [CGFloat]) {
        count += 1
        let blockID = id + "." + String(count)
        let padX = fonts.z(12), padY = fonts.z(9)
        let block = BlockStyle(id: blockID, fill: .well, radius: fonts.z(Theme.Radius.code), padX: padX, padTop: padY, padBottom: padY,
                               ascent: fonts.codeLabel.ascender, descent: -fonts.code.descender, label: language, labelSize: fonts.codeLabel.pointSize)
        let start = out.length
        // The language is drawn in the well's corner; the line itself is the Copy link.
        out.append(NSAttributedString(string: copied == blockID ? "Copied" : "Copy", attributes: [
            .font: fonts.codeLabel, .foregroundColor: Theme.secondaryInk, .link: "phr:copy:" + blockID as NSString, .payload: text as NSString]))
        out.append(NSAttributedString(string: "\n", attributes: [.font: fonts.codeLabel]))
        out.addAttribute(.paragraphStyle, value: TranscriptRenderer.paragraphStyle(before: before + padY, after: fonts.z(5), first: indent + padX,
                                                                                    head: indent + padX, tail: -padX, alignment: .right),
                         range: NSRange(location: start, length: out.length - start))
        let body = out.length
        out.append(NSAttributedString(string: text + "\n", attributes: [.font: fonts.code, .foregroundColor: Theme.ink]))
        for token in ChatCodeHighlight.tokens(text, language: language) {
            if let colour = Theme.syntax[token.kind] {
                out.addAttribute(.foregroundColor, value: colour, range: NSRange(location: body + token.range.location, length: token.range.length))
            }
        }
        let lines = NSRange(location: body, length: out.length - body)
        out.addAttribute(.paragraphStyle, value: TranscriptRenderer.paragraphStyle(first: indent + padX, head: indent + padX, tail: -padX,
                                                                                    lineSpacing: fonts.z(1.5)), range: lines)
        let last = (out.string as NSString).paragraphRange(for: NSRange(location: out.length - 1, length: 0))
        out.addAttribute(.paragraphStyle, value: TranscriptRenderer.paragraphStyle(after: padY, first: indent + padX, head: indent + padX, tail: -padX,
                                                                                    lineSpacing: fonts.z(1.5)), range: last)
        let whole = NSRange(location: start, length: out.length - start)
        out.addAttribute(.block, value: block, range: whole)
        mark(quotes, whole)
    }

    private mutating func table(header: [[Markdown.Inline]], alignments: [Markdown.Alignment], rows: [[[Markdown.Inline]]],
                                before: CGFloat, indent: CGFloat, quotes: [CGFloat], color: NSColor) {
        count += 1
        let tableID = id + "." + String(count) + "@" + String(Double(fonts.zoom))
        let grid = TableCache.shared.table(tableID, columns: header.count)
        grid.setWidth(before, type: .absoluteValueType, for: .margin, edge: .minY)
        grid.setWidth(indent, type: .absoluteValueType, for: .margin, edge: .minX)
        let start = out.length
        for (rowIndex, row) in ([header] + rows).enumerated() {
            for (column, cell) in row.enumerated() where column < header.count {
                let cellStart = out.length
                let font = rowIndex == 0 ? Theme.font(fonts.size, .semibold) : fonts.body
                inline(cell, base: font, color: color)
                TranscriptRenderer.padChips(out, from: cellStart)
                out.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                let style = TranscriptRenderer.paragraphStyle(lineSpacing: fonts.z(2))
                switch column < alignments.count ? alignments[column] : .left {
                case .left: style.alignment = .left
                case .center: style.alignment = .center
                case .right: style.alignment = .right
                }
                style.textBlocks = [TableCache.shared.cell(tableID, table: grid, row: rowIndex, column: column, padX: fonts.z(10), padY: fonts.z(7))]
                out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: cellStart, length: out.length - cellStart))
            }
        }
        let whole = NSRange(location: start, length: out.length - start)
        out.addAttribute(.tableMark, value: TableMark(id: tableID, radius: fonts.z(Theme.Radius.row)), range: whole)
        mark(quotes, whole)
    }
}
