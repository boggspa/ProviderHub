import SwiftUI

// What is left of each plan that shows, above Settings in the sidebar Code,
// Tasks and Lanes share. A ring fills as the plan is used, like the bars in
// Settings › Model Usage, which it opens. It is drawn when a reading changes
// and never moves by itself.

private typealias Semantic = HubTheme.Semantic

/// The container. Empty, and so absent, until a plan has answered.
struct HubPlanRings: View {
    @AppStorage(HubPlanLimits.ringsKey) private var shown = true
    @ObservedObject private var limits = HubPlanLimits.shared
    @Environment(\.hubWindow) private var hubWindow

    var body: some View {
        if shown, !limits.rings.isEmpty {
            let branding = HubModelUsageBranding(providers: hubWindow?.hub.providerDefinitions ?? [])
            let room = HubPlanArrangement.most, more = limits.rings.count > room ? limits.rings.count - room + 1 : 0
            HubPlanGrid {
                ForEach(more > 0 ? limits.rings.prefix(room - 1) : limits.rings[...]) { ring in
                    let help = ring.help(branding.displayName(for: ring.provider), now: Date())
                    button(help).contextMenu {
                        Button("Hide This Account") { Task { await limits.hide(ring) } }
                        menu
                    }
                    HubPlanDial(outer: ring.outer, inner: ring.inner, accent: branding.accent(for: ring.provider))
                        .overlay { ChatProviderIcon(presentation: branding.presentation(for: ring.provider), size: ring.inner == nil ? 13 : 9) }
                        .modifier(HubPlanPart())
                    HubPlanFigure(ring: ring).modifier(HubPlanPart())
                    caption(ring.caption)
                }
                if more > 0 {
                    button("\(more) more accounts in Model Usage")
                    Text("+\(more)").font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(Semantic.secondaryInk)
                        .frame(width: 28, height: 28).modifier(HubPlanPart())
                    caption(nil)
                    caption(nil)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row + 2, style: .continuous).fill(Semantic.raisedSurface))
            // The outline would take the clicks along its exact middle, through the rings.
            .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row + 2, style: .continuous).strokeBorder(Semantic.hairline, lineWidth: 0.5)
                .allowsHitTesting(false))
            .contextMenu { menu }
            .padding(.horizontal, 6).padding(.top, 8)
        }
    }

    private func button(_ help: String) -> some View {
        Button(action: open) { Color.clear.contentShape(Rectangle()) }
            .buttonStyle(.plain).modifier(ChatHoverFill())
            .help(help)
            .accessibilityLabel(help.replacingOccurrences(of: "\n", with: ", "))
    }

    private func caption(_ text: String?) -> some View {
        Text(text ?? "").font(.system(size: 9)).foregroundStyle(Semantic.secondaryInk)
            .lineLimit(1).truncationMode(.tail).frame(maxWidth: 46).modifier(HubPlanPart())
    }

    @ViewBuilder private var menu: some View {
        Button("Choose Accounts…", action: open)
        Button("Hide from Sidebar") { shown = false }
    }

    private func open() { hubWindow?.openSettings(.modelUsage) }
}

/// What stands on a ring's button, which takes the clicks and says it all.
private struct HubPlanPart: ViewModifier {
    func body(content: Content) -> some View { content.allowsHitTesting(false).accessibilityHidden(true) }
}

/// The rings, the flattest way that fits. Each is four views (its button, dial,
/// figure and caption) that are measured once, so neither a new reading nor a
/// sidebar being dragged has to try whole grids of them.
private struct HubPlanGrid: Layout {
    struct Cell {
        var dial, figure, caption: CGSize
        var words: CGSize { CGSize(width: max(figure.width, caption.width), height: figure.height + caption.height) }

        func size(_ beside: Bool) -> CGSize {
            beside ? CGSize(width: 4 + dial.width + 5 + words.width + 7, height: max(dial.height, words.height) + 8)
                : CGSize(width: max(dial.width, words.width) + 8, height: dial.height + 2 + words.height + 8)
        }
    }
    private static let gap: CGFloat = 1

    func makeCache(subviews: Subviews) -> [Cell] {
        stride(from: 0, to: subviews.count, by: 4).map { first in
            let sizes = (1...3).map { subviews[first + $0].sizeThatFits(.unspecified) }
            return Cell(dial: sizes[0], figure: sizes[1], caption: sizes[2].width > 0 ? sizes[2] : .zero)
        }
    }

    /// The columns share what the width leaves over, or lacks.
    private func fit(_ cells: [Cell], _ width: CGFloat?) -> (way: HubPlanArrangement, columns: [CGFloat], rows: [CGFloat]) {
        let ways = HubPlanArrangement.all(for: cells.count)
        for way in ways {
            let across = way.rows[0].count, gaps = Self.gap * CGFloat(across - 1)
            let columns = (0..<across).map { column in way.rows.filter { $0.count > column }.map { cells[$0.lowerBound + column].size(way.beside).width }.max() ?? 0 }
            let spare = (width ?? columns.reduce(gaps, +)) - columns.reduce(gaps, +)
            guard spare >= 0 || way == ways.last else { continue }
            return (way, columns.map { $0 + spare / CGFloat(across) }, way.rows.map { row in cells[row].map { $0.size(way.beside).height }.max() ?? 0 })
        }
        return (HubPlanArrangement(beside: true, rows: []), [], [])
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [Cell]) -> CGSize {
        let (_, columns, rows) = fit(cache, proposal.width.flatMap { $0.isFinite ? $0 : nil })
        return CGSize(width: columns.reduce(Self.gap * CGFloat(max(columns.count - 1, 0)), +), height: rows.reduce(Self.gap * CGFloat(max(rows.count - 1, 0)), +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [Cell]) {
        let (way, columns, rows) = fit(cache, bounds.width)
        var y = bounds.minY
        for (row, height) in zip(way.rows, rows) {
            var x = bounds.minX
            for (index, width) in zip(row, columns) {
                let cell = cache[index]
                func place(_ offset: Int, _ x: CGFloat, _ y: CGFloat, _ anchor: UnitPoint, _ size: CGSize) {
                    subviews[index * 4 + offset].place(at: CGPoint(x: x, y: y), anchor: anchor, proposal: ProposedViewSize(size))
                }
                place(0, x, y, .topLeading, CGSize(width: width, height: height))
                let caption = CGSize(width: min(cell.caption.width, width), height: cell.caption.height)
                if way.beside {
                    let words = x + 4 + cell.dial.width + 5, top = y + (height - cell.words.height) / 2
                    place(1, x + 4, y + height / 2, .leading, cell.dial)
                    place(2, words, top, .topLeading, cell.figure)
                    place(3, words, top + cell.figure.height, .topLeading, caption)
                } else {
                    let middle = x + width / 2, top = y + 4 + cell.dial.height + 2
                    place(1, middle, y + 4, .top, cell.dial)
                    place(2, middle, top, .top, cell.figure)
                    place(3, middle, top + cell.figure.height, .top, caption)
                }
                x += width + Self.gap
            }
            y += height + Self.gap
        }
    }
}

/// The window closest to its limit, or when a spent plan comes back.
private struct HubPlanFigure: View {
    var ring: HubPlanRing

    var body: some View {
        HStack(spacing: 2) {
            if let back = ring.back(now: Date()) {
                Image(systemName: "arrow.clockwise").font(.system(size: 8, weight: .semibold))
                Text(back)
            } else {
                Text("\(ring.tightest)%")
            }
        }
        .font(.system(size: 10.5, weight: .medium)).monospacedDigit().fixedSize()
        .foregroundStyle(ring.tightest >= 60 ? Semantic.ink : Semantic.secondaryInk)
    }
}

/// The rings: a quiet track each, filled clockwise from the top by what is
/// used, through the meters' colours. One canvas, so the sidebar has one more
/// thing to walk past, not six, in each frame of an animation elsewhere in it.
struct HubPlanDial: View {
    /// Percent used.
    var outer: Int
    var inner: Int?
    var accent: Color
    private static let line: CGFloat = 2.5

    var body: some View {
        Canvas { context, size in
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            func ring(_ percent: Int, inset: CGFloat) {
                let radius = size.width / 2 - inset - Self.line / 2
                func circle(_ centre: CGPoint, _ radius: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
                }
                context.stroke(circle(centre, radius), with: .color(Semantic.selection), lineWidth: Self.line)
                guard percent > 0 else { return }
                let used = Double(min(max(percent, 2), 100)) / 100
                var fill = Path()
                fill.addArc(center: centre, radius: radius, startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * used), clockwise: false)
                // The gradient spans the filled part of the turn, so its stops shrink with it.
                let stops = HubPlanSeverity.stops(used, accent).map { Gradient.Stop(color: $0.color, location: $0.location * used) }
                context.stroke(fill, with: .conicGradient(Gradient(stops: stops), center: centre, angle: .degrees(-90)),
                               style: StrokeStyle(lineWidth: Self.line, lineCap: .butt))
                // It also starts over at the top, so the round ends are drawn in their own colours, the leading one last.
                for (turn, colour) in [(0, accent), (used, HubPlanSeverity.colour(used, accent))] {
                    let angle = CGFloat(turn * 360 - 90) * .pi / 180
                    context.fill(circle(CGPoint(x: centre.x + radius * cos(angle), y: centre.y + radius * sin(angle)), Self.line / 2), with: .color(colour))
                }
            }
            ring(outer, inset: 0)
            if let inner { ring(inner, inset: 4) }
        }
        .frame(width: 28, height: 28)
    }
}
