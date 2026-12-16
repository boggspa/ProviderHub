import AppKit
import ProviderHubRemoteCore

/// The live line under the transcript, on its reading column, as the Mac's
/// ChatActivityStrip draws it: one working speaker is a single line in the
/// transcript's own words ("Claude Opus 5.5 Running cd …"); several collapse
/// to counts by state with each member's mark, and open back to their lines.
/// A line jumps to its speaker's row. The Mac sweeps a live verb's colour;
/// here it is drawn in the accent and holds still, as the Mac draws it under
/// Reduce Motion. An upload on its way to the Mac is the last line.
final class ActivityStrip: NSView {
    var onJump: ((String) -> Void)?
    private var rows: [Activity] = []
    private var brands: [String: Presentation] = [:]
    private var note = ""
    private var zoom: CGFloat = 1
    private var expanded = false
    /// Where each line was drawn, for clicks: a row's entry, or nil for the summary.
    private var hits: [(rect: NSRect, entry: String?)] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Live activity")
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    /// `brands` is each route's look; `note` a line of the remote's own, such as an upload.
    func update(rows: [Activity], brands: [String: Presentation], note: String, zoom: CGFloat) {
        guard rows != self.rows || note != self.note || zoom != self.zoom || brands != self.brands else { return }
        if rows.isEmpty { expanded = false }
        self.rows = rows
        self.brands = brands
        self.note = note
        self.zoom = zoom
        isHidden = rows.isEmpty && note.isEmpty
        setAccessibilityValue((rows.map(\.line) + [note]).filter { !$0.isEmpty }.joined(separator: "; "))
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private var lineHeight: CGFloat { ceil(18 * zoom) }
    private var lines: Int { (rows.count > 1 ? 1 : 0) + (rows.count == 1 || expanded ? rows.count : 0) + (note.isEmpty ? 0 : 1) }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(lines) * lineHeight + CGFloat(max(0, lines - 1)) * ceil(3 * zoom) + ceil(4 * zoom) + ceil(10 * zoom))
    }

    private func brand(_ route: String) -> Presentation { brands[route] ?? Branding.presentation(route: route) }

    override func draw(_ dirtyRect: NSRect) {
        dirtyRect.within(bounds).paint(Theme.paper)
        hits.removeAll()
        var y = ceil(4 * zoom)
        if rows.count > 1 {
            summary(at: y)
            y += lineHeight + ceil(3 * zoom)
        }
        if rows.count == 1 || expanded {
            for row in rows {
                line(row, at: y)
                y += lineHeight + ceil(3 * zoom)
            }
        }
        if !note.isEmpty {
            let text = NSAttributedString(string: note, attributes: [.font: Theme.font(11.5 * zoom), .foregroundColor: Theme.secondaryInk])
            text.draw(with: NSRect(x: 0, y: y + (lineHeight - text.size().height) / 2, width: bounds.width, height: lineHeight),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    /// Mark, name, verb, then what it acts on in code or plain words, cut in the middle.
    private func line(_ row: Activity, at y: CGFloat) {
        let look = brand(row.route)
        let mark = 13 * zoom, gap = 6 * zoom
        ProviderMark.draw(look, in: NSRect(x: 0, y: y + (lineHeight - mark) / 2, width: mark, height: mark))
        var x = mark + gap
        let name = NSAttributedString(string: row.name, attributes: [.font: Theme.font(11.5 * zoom, .semibold), .foregroundColor: Theme.ink])
        let verb = NSAttributedString(string: row.description.verb, attributes: [
            .font: Theme.font(11.5 * zoom, .medium), .foregroundColor: row.description.live ? look.accent : Theme.secondaryInk])
        for part in [name, verb] {
            part.draw(at: NSPoint(x: x, y: y + (lineHeight - part.size().height) / 2))
            x += ceil(part.size().width) + gap
        }
        if !row.description.subject.isEmpty {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            let font = row.description.code ? Theme.mono(11 * zoom) : Theme.font(11.5 * zoom)
            let subject = NSAttributedString(string: row.description.subject, attributes: [.font: font, .foregroundColor: Theme.secondaryInk, .paragraphStyle: style])
            subject.draw(with: NSRect(x: x, y: y + (lineHeight - subject.size().height) / 2, width: max(0, bounds.width - x), height: lineHeight),
                         options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        hits.append((NSRect(x: 0, y: y, width: bounds.width, height: lineHeight), row.entryID.isEmpty ? "" : row.entryID))
    }

    /// Keep the distinct verbs for a small team where they fit. Every member
    /// keeps their full activity in the expanded rows and accessibility value.
    private func summary(at y: CGFloat) {
        let chevron = Symbols.tinted(expanded ? "chevron.down" : "chevron.right", size: 9 * zoom, weight: .bold, color: Theme.secondaryInk)
        let box = 28 * zoom
        chevron.draw(in: NSRect(x: (box - chevron.size.width) / 2, y: y + (lineHeight - chevron.size.height) / 2,
                                width: chevron.size.width, height: chevron.size.height),
                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        var x = box + 4 * zoom
        let mark = 13 * zoom
        let buckets = ActivityBucket.group(rows)
        let font = Theme.font(11.5 * zoom, .medium)
        func width(_ buckets: [ActivityBucket]) -> CGFloat {
            buckets.reduce(CGFloat.zero) { sum, bucket in
                let title = "\(bucket.people.count) \(bucket.title)" as NSString
                return sum + ceil(title.size(withAttributes: [.font: font]).width) + CGFloat(bucket.people.count) * (mark + 2 * zoom) + 12 * zoom
            }
        }
        hits.append((NSRect(x: 0, y: y, width: bounds.width, height: lineHeight), nil))
        // Four or more members share the overview's states, still with each
        // member's mark beside its count; only a line too narrow even for
        // that falls back to the counts alone.
        var shown = buckets
        if rows.count >= 4 || x + width(buckets) > bounds.width {
            shown = ActivityBucket.overviewGroups(buckets)
            if x + width(shown) > bounds.width {
                let text = NSAttributedString(string: ActivityBucket.overview(buckets), attributes: [.font: font, .foregroundColor: Theme.ink])
                text.draw(with: NSRect(x: x, y: y + (lineHeight - text.size().height) / 2, width: max(0, bounds.width - x), height: lineHeight),
                          options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                return
            }
        }
        for bucket in shown {
            for person in bucket.people {
                ProviderMark.draw(brand(person.route), in: NSRect(x: x, y: y + (lineHeight - mark) / 2, width: mark, height: mark))
                x += mark + 2 * zoom
            }
            x += 2 * zoom
            let tone = bucket.live ? bucket.people.first.map { brand($0.route).accent } ?? Theme.ink : Theme.secondaryInk
            let text = NSAttributedString(string: "\(bucket.people.count) \(bucket.title)", attributes: [.font: font, .foregroundColor: tone])
            text.draw(at: NSPoint(x: x, y: y + (lineHeight - text.size().height) / 2))
            x += ceil(text.size().width) + 10 * zoom
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = hits.first(where: { $0.rect.contains(point) }) else { return }
        if let entry = hit.entry {
            if !entry.isEmpty { onJump?(entry) }
        } else {
            expanded.toggle()
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard rows.count > 1 else { return false }
        expanded.toggle()
        invalidateIntrinsicContentSize()
        needsDisplay = true
        return true
    }
}
