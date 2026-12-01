import AppKit

/// TextKit 1 layout for the transcript, plus the few things an attribute
/// cannot draw: the rounded fill behind a bubble, a code well or a card, the
/// chip behind inline code, the bar beside a quote, the rail beside an opened
/// fold, a table's frame and a row's disclosure chevron. Each is found by its
/// attribute and measured from the lines TextKit already laid out.
final class TranscriptLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let storage = textStorage, let container = textContainers.first, glyphsToShow.length > 0 {
            let shown = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            let whole = NSRange(location: 0, length: storage.length)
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
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let container = textContainers.first, glyphsToShow.length > 0 else { return }
        let shown = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let string = storage.mutableString
        each(.disclosure, storage, shown, NSRange(location: 0, length: storage.length)) { value, run in
            guard let open = value as? NSNumber else { return }
            // Rows side by side with the same state are one run; each row
            // is a paragraph and has its own chevron.
            var location = run.location
            while location < NSMaxRange(run) {
                let row = string.paragraphRange(for: NSRange(location: location, length: 0))
                location = NSMaxRange(row)
                guard NSIntersectionRange(row, shown).length > 0 || NSLocationInRange(row.location, shown),
                      let extent = textExtent(NSRange(location: row.location, length: 1), storage) else { continue }
                let font = storage.attribute(.font, at: row.location, effectiveRange: nil) as? NSFont ?? NSFont.systemFont(ofSize: 12)
                let unit = font.pointSize / 12
                Disclosure.draw(open: open.boolValue, centre: NSPoint(x: origin.x + container.size.width - 8 * unit,
                                                                      y: origin.y + (extent.top + extent.bottom) / 2),
                                flipped: true, unit: unit)
            }
        }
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
            Theme.selection.setFill()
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
