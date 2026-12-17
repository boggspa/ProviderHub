import AppKit

/// TextKit 1 layout for the transcript, plus the few things an attribute
/// cannot draw: the rounded fill behind a bubble, a code well or a card, the
/// chip behind inline code, the bar beside a quote, the rail beside an opened
/// fold, a table's frame, the hairlines either side of a notice, a row's
/// disclosure chevron and what the pointer brings out on a row. Each is found
/// by its attribute and measured from the lines TextKit already laid out.
final class TranscriptLayoutManager: NSLayoutManager {
    /// The row under the pointer, by where its paragraph starts. A tool row or
    /// a fold's header lifts and shows its disclosure; a speaker's header
    /// shows the time its section opened.
    var hovered: Int?

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let storage = textStorage, let container = textContainers.first, glyphsToShow.length > 0 {
            let shown = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            let whole = NSRange(location: 0, length: storage.length)
            if let hovered, hovered < storage.length, Self.lifts(storage, at: hovered),
               let extent = textExtent(NSRange(location: hovered, length: 1), storage) {
                // The Mac lifts a row under the pointer: a fill six points
                // past its words either side and four above and below.
                let style = storage.attribute(.paragraphStyle, at: hovered, effectiveRange: nil) as? NSParagraphStyle
                let unit = ((storage.attribute(.font, at: hovered, effectiveRange: nil) as? NSFont)?.pointSize ?? 12) / 12
                let left = (style?.firstLineHeadIndent ?? 0) - 6 * unit
                let rect = NSRect(x: origin.x + left, y: origin.y + extent.top - 4 * unit,
                                  width: container.size.width + 6 * unit - left, height: extent.bottom - extent.top + 8 * unit)
                Theme.raised.setFill()
                NSBezierPath(roundedRect: rect, xRadius: Theme.Radius.row * unit, yRadius: Theme.Radius.row * unit).fill()
            }
            each(.laneRim, storage, shown, whole) { _, range in
                guard let color = storage.attribute(.laneTint, at: range.location, effectiveRange: nil) as? NSColor,
                      let extent = textExtent(NSRange(location: range.location, length: 1), storage) else { return }
                let last = lineFragmentRect(forGlyphAt: glyphIndexForCharacter(at: NSMaxRange(range) - 1), effectiveRange: nil)
                let top = extent.top - 7
                let rect = NSRect(x: origin.x + 0.5, y: origin.y + top, width: container.size.width - 1, height: last.maxY - top - 1)
                let border = NSBezierPath(roundedRect: rect, xRadius: Theme.Radius.card, yRadius: Theme.Radius.card)
                color.setStroke()
                border.stroke()
            }
            each(.block, storage, shown, whole) { value, range in
                if let style = value as? BlockStyle { drawBlock(style, range, storage, container, origin) }
            }
            each(.tableMark, storage, shown, whole) { value, range in
                if let mark = value as? TableMark { drawTable(mark, range, storage, origin) }
            }
            each(.chip, storage, shown, whole) { value, range in
                if let fill = value as? NSColor { drawChip(fill, range, storage, container, origin) }
            }
            each(.quoteBars, storage, shown, whole) { value, range in
                guard let bars = value as? [NSNumber], let extent = textExtent(range, storage) else { return }
                Theme.selection.setFill()
                for bar in bars {
                    NSBezierPath(roundedRect: NSRect(x: origin.x + CGFloat(bar.doubleValue), y: origin.y + extent.top, width: 2.5,
                                                     height: extent.bottom - extent.top), xRadius: 1.25, yRadius: 1.25).fill()
                }
            }
            each(.rail, storage, shown, whole) { value, range in
                guard let x = value as? NSNumber, let extent = textExtent(range, storage) else { return }
                Theme.hairline.setFill()
                NSRect(x: origin.x + CGFloat(x.doubleValue), y: origin.y + extent.top - 2, width: 1, height: extent.bottom - extent.top + 4).fill()
            }
            each(.rule, storage, shown, whole) { value, range in
                guard let x = value as? NSNumber, let extent = textExtent(range, storage) else { return }
                Theme.rim.setFill()
                NSRect(x: origin.x + CGFloat(x.doubleValue), y: origin.y + ((extent.top + extent.bottom) / 2).rounded(),
                       width: container.size.width - CGFloat(x.doubleValue), height: 1).fill()
            }
            each(.divider, storage, shown, whole) { value, run in
                guard let gap = value as? NSNumber else { return }
                paragraphs(run, storage) { row in
                    guard let extent = textExtent(row, storage), let words = usedSpan(row) else { return }
                    let y = origin.y + ((extent.top + extent.bottom) / 2).rounded(), spacing = CGFloat(gap.doubleValue)
                    Theme.hairline.setFill()
                    if words.minX - spacing > 0 { NSRect(x: origin.x, y: y, width: words.minX - spacing, height: 1).fill() }
                    if words.maxX + spacing < container.size.width {
                        NSRect(x: origin.x + words.maxX + spacing, y: y, width: container.size.width - words.maxX - spacing, height: 1).fill()
                    }
                }
            }
            each(.trailRule, storage, shown, whole) { value, run in
                guard let gap = value as? NSNumber else { return }
                paragraphs(run, storage) { row in
                    guard let extent = textExtent(NSRange(location: row.location, length: 1), storage),
                          let words = usedSpan(row, firstLine: true) else { return }
                    let unit = ((storage.attribute(.font, at: row.location, effectiveRange: nil) as? NSFont)?.pointSize ?? 12) / 12
                    // Past the chevron that follows the words.
                    let start = words.maxX + 7 * unit + 3.5 * unit + CGFloat(gap.doubleValue)
                    guard start + 12 < container.size.width else { return }
                    Theme.hairline.setFill()
                    NSRect(x: origin.x + start, y: origin.y + ((extent.top + extent.bottom) / 2).rounded(),
                           width: container.size.width - start, height: 1).fill()
                }
            }
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let container = textContainers.first, glyphsToShow.length > 0 else { return }
        let shown = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let whole = NSRange(location: 0, length: storage.length)
        each(.disclosure, storage, shown, whole) { value, run in
            guard let state = value as? NSNumber else { return }
            // Rows side by side with the same state are one run; each row
            // is a paragraph and has its own chevron. As on the Mac it follows
            // the row's words: always for an open row (and a chip or a table
            // row), and otherwise once the pointer is on the row.
            paragraphs(run, storage) { row in
                guard state.intValue != 0 || row.location == hovered,
                      NSIntersectionRange(row, shown).length > 0 || NSLocationInRange(row.location, shown),
                      let extent = textExtent(NSRange(location: row.location, length: 1), storage),
                      let words = usedSpan(row, firstLine: true) else { return }
                let font = storage.attribute(.font, at: row.location, effectiveRange: nil) as? NSFont ?? NSFont.systemFont(ofSize: 12)
                let unit = font.pointSize / 12
                let x = min(words.maxX + 7 * unit + 1.75 * unit, container.size.width - 4 * unit)
                // A parked member's line is red throughout, its chevron too.
                let parked = storage.attribute(.trailRule, at: row.location, effectiveRange: nil) != nil
                Disclosure.draw(open: state.intValue == 1, centre: NSPoint(x: origin.x + x, y: origin.y + (extent.top + extent.bottom) / 2),
                                flipped: true, unit: unit, color: parked ? Theme.failure : Theme.secondaryInk)
            }
        }
        // A speaker's time, at the row's trailing edge while the pointer is on it.
        if let hovered, hovered < storage.length, hovered >= shown.location, hovered <= NSMaxRange(shown),
           let stamp = storage.attribute(.hoverStamp, at: hovered, effectiveRange: nil) as? NSAttributedString {
            let glyph = glyphIndexForCharacter(at: hovered)
            let line = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let baseline = line.minY + location(forGlyphAt: glyph).y
            let font = stamp.attribute(.font, at: 0, effectiveRange: nil) as? NSFont ?? NSFont.systemFont(ofSize: 10.5)
            let size = stamp.size()
            stamp.draw(at: NSPoint(x: origin.x + container.size.width - ceil(size.width), y: origin.y + baseline - font.ascender))
        }
    }

    /// A tool row or a fold's header: the rows the Mac lifts under the pointer.
    static func lifts(_ storage: NSTextStorage, at location: Int) -> Bool {
        guard let state = storage.attribute(.disclosure, at: location, effectiveRange: nil) as? NSNumber, state.intValue != 2,
              let link = storage.attribute(.link, at: location, effectiveRange: nil) as? String else { return false }
        return link.hasPrefix("phr:tool:") || link.hasPrefix("phr:fold:")
    }

    /// Each paragraph of a run, by its full range.
    private func paragraphs(_ run: NSRange, _ storage: NSTextStorage, _ body: (NSRange) -> Void) {
        let string = storage.mutableString
        var location = run.location
        while location < NSMaxRange(run) {
            let row = string.paragraphRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(row)
            body(row)
        }
    }

    /// Where a range's words start and end across its lines (or its first
    /// line only), in container coordinates.
    private func usedSpan(_ range: NSRange, firstLine: Bool = false) -> (minX: CGFloat, maxX: CGFloat)? {
        guard let container = textContainers.first, let characters = textStorage?.mutableString else { return nil }
        let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        var span: (minX: CGFloat, maxX: CGFloat)?
        var index = glyphs.location
        while index < NSMaxRange(glyphs) {
            var line = NSRange()
            let used = lineFragmentUsedRect(forGlyphAt: index, effectiveRange: &line)
            // A line's used rect counts the space and line end after its
            // words; measure to its last mark.
            var last = min(NSMaxRange(line), NSMaxRange(glyphs)) - 1
            while last > line.location, [0x0A, 0x20, 0x2028].contains(characters.character(at: characterIndexForGlyph(at: last))) { last -= 1 }
            let maxX = min(used.maxX, boundingRect(forGlyphRange: NSRange(location: last, length: 1), in: container).maxX)
            span = (min(span?.minX ?? used.minX, used.minX), max(span?.maxX ?? maxX, maxX))
            if firstLine { break }
            index = NSMaxRange(line)
        }
        return span
    }

    /// Every run of `key` that touches the shown characters, with its whole
    /// range: a fill is drawn complete even when one line of it is dirty.
    private func each(_ key: NSAttributedString.Key, _ storage: NSTextStorage, _ shown: NSRange, _ whole: NSRange,
                      _ body: (Any, NSRange) -> Void) {
        var location = shown.location
        let end = min(NSMaxRange(shown), storage.length)
        while location < end {
            var run = NSRange()
            let value = storage.attribute(key, at: location, longestEffectiveRange: &run, in: whole)
            if let value { body(value, run) }
            location = max(NSMaxRange(run), location + 1)
        }
    }

    /// The top of the first line's letters and the bottom of the last line's,
    /// in container coordinates. Measured from the baselines, because the
    /// space a paragraph asks for above and below is inside its line rects.
    private func textExtent(_ range: NSRange, _ storage: NSTextStorage) -> (top: CGFloat, bottom: CGFloat)? {
        let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        var lastLine = NSRange()
        let first = lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        let last = lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: &lastLine)
        let firstFont = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont ?? NSFont.systemFont(ofSize: 13)
        let lastFont = storage.attribute(.font, at: NSMaxRange(range) - 1, effectiveRange: nil) as? NSFont ?? firstFont
        return (first.minY + location(forGlyphAt: glyphs.location).y - firstFont.ascender,
                last.minY + location(forGlyphAt: lastLine.location).y - lastFont.descender)
    }

    private func drawBlock(_ style: BlockStyle, _ range: NSRange, _ storage: NSTextStorage, _ container: NSTextContainer, _ origin: NSPoint) {
        let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return }
        var lastLine = NSRange()
        let first = lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        let last = lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: &lastLine)
        let top = first.minY + location(forGlyphAt: glyphs.location).y - style.ascent - style.padTop
        let bottom = last.minY + location(forGlyphAt: lastLine.location).y + style.descent + style.padBottom
        var left: CGFloat, right: CGFloat
        if style.hug {
            let used = lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            left = used.minX - style.padX; right = used.maxX + style.padX
        } else {
            let paragraph = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            left = (paragraph?.headIndent ?? 0) - style.padX
            right = container.size.width + (paragraph?.tailIndent ?? 0) + style.padX
        }
        let rect = NSRect(x: origin.x + left, y: origin.y + top, width: right - left, height: bottom - top)
        let radius = min(style.radius, rect.height / 2)
        switch style.fill {
        case .bubble:
            // Your message: a chosen bubble colour, or the selection tint on the paper.
            Theme.bubble.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        case .well:
            Theme.card.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        case .card:
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            Theme.card.setFill()
            path.fill()
            Theme.rim.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        if !style.label.isEmpty {
            NSAttributedString(string: style.label, attributes: [.font: NSFont.systemFont(ofSize: style.labelSize),
                                                                 .foregroundColor: Theme.secondaryInk])
                .draw(at: NSPoint(x: rect.minX + style.padX, y: rect.minY + style.padTop - 1))
        }
    }

    private func drawChip(_ fill: NSColor, _ range: NSRange, _ storage: NSTextStorage, _ container: NSTextContainer, _ origin: NSPoint) {
        guard let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return }
        let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let pad = font.pointSize * 0.22, trim = font.pointSize * 0.08, radius = font.pointSize * 0.3
        fill.setFill()
        enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
            let glyph = self.glyphIndex(for: NSPoint(x: rect.minX + 1, y: rect.midY), in: container)
            let line = self.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let baseline = line.minY + self.location(forGlyphAt: glyph).y
            let chip = NSRect(x: origin.x + rect.minX - pad, y: origin.y + baseline - font.ascender - 1,
                              width: rect.width + pad - trim, height: font.ascender - font.descender + 2.5)
            NSBezierPath(roundedRect: chip, xRadius: radius, yRadius: radius).fill()
        }
    }

    /// The frame of a table: a rounded outline, a filled header row and rules
    /// between rows and columns. The cells are an NSTextTable's, which lays
    /// them out but can only draw square boxes.
    private func drawTable(_ mark: TableMark, _ range: NSRange, _ storage: NSTextStorage, _ origin: NSPoint) {
        let string = storage.mutableString
        var rows: [Int: (top: CGFloat, bottom: CGFloat)] = [:], columns: [Int: CGFloat] = [:], frame = NSRect.null
        var location = range.location
        while location < NSMaxRange(range) {
            let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
            if let style = storage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle,
               let cell = style.textBlocks.last as? NSTextTableBlock {
                let rect = boundsRect(for: cell, glyphRange: glyphRange(forCharacterRange: paragraph, actualCharacterRange: nil))
                if rect.width > 0, rect.height > 0 {
                    frame = frame.union(rect)
                    let known = rows[cell.startingRow]
                    rows[cell.startingRow] = (min(known?.top ?? rect.minY, rect.minY), max(known?.bottom ?? rect.maxY, rect.maxY))
                    columns[cell.startingColumn] = min(columns[cell.startingColumn] ?? rect.minX, rect.minX)
                }
            }
            location = NSMaxRange(paragraph)
        }
        guard !frame.isNull, frame.width > 1, frame.height > 1 else { return }
        frame = frame.offsetBy(dx: origin.x, dy: origin.y)
        let outline = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: mark.radius, yRadius: mark.radius)
        NSGraphicsContext.saveGraphicsState()
        outline.addClip()
        if let header = rows[0] {
            Theme.raised.setFill()
            NSRect(x: frame.minX, y: origin.y + header.top, width: frame.width, height: header.bottom - header.top).fill()
        }
        Theme.hairline.setFill()
        for (row, extent) in rows where row > 0 {
            NSRect(x: frame.minX, y: (origin.y + extent.top).rounded(), width: frame.width, height: 1).fill()
        }
        for (column, x) in columns where column > 0 {
            NSRect(x: (origin.x + x).rounded(), y: frame.minY, width: 1, height: frame.height).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        Theme.rim.setStroke()
        outline.lineWidth = 1
        outline.stroke()
    }
}
