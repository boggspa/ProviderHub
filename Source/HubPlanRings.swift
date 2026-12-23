import SwiftUI

// What is left of each plan, above Settings in the sidebar Code, Tasks and
// Lanes share. A ring fills as the plan is used, like the bars in Settings ›
// Model Usage, which it opens. It is drawn when a reading changes and never
// moves by itself.

private typealias Semantic = HubTheme.Semantic

/// The container. Empty, and so absent, until a plan has answered. A sidebar
/// too narrow for the figures shows the rings alone.
struct HubPlanRings: View {
    @AppStorage(HubPlanLimits.ringsKey) private var shown = true
    @ObservedObject private var limits = HubPlanLimits.shared
    @Environment(\.hubWindow) private var hubWindow

    var body: some View {
        if shown, !limits.rings.isEmpty {
            ViewThatFits(in: .horizontal) {
                row(figures: true)
                row(figures: false)
            }
            .contextMenu {
                Button("Model Usage…", action: open)
                Button("Hide from Sidebar") { shown = false }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6).padding(.top, 8)
        }
    }

    private func row(figures: Bool) -> some View {
        let branding = HubModelUsageBranding(providers: hubWindow?.hub.providerDefinitions ?? [])
        return HStack(spacing: 1) {
            ForEach(limits.rings) { ring in
                HubPlanRingButton(ring: ring, name: branding.displayName(for: ring.provider), accent: branding.accent(for: ring.provider),
                                  mark: branding.presentation(for: ring.provider), figure: figures, open: open)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row + 2, style: .continuous).fill(Semantic.raisedSurface))
        // The outline would take the clicks along its exact middle, through the rings.
        .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row + 2, style: .continuous).strokeBorder(Semantic.hairline, lineWidth: 0.5)
            .allowsHitTesting(false))
    }

    private func open() { hubWindow?.openSettings(.modelUsage) }
}

private struct HubPlanRingButton: View {
    var ring: HubPlanRing
    var name: String
    var accent: Color
    var mark: ProviderPresentation?
    var figure: Bool
    var open: () -> Void

    var body: some View {
        let help = ring.help(name, now: Date())
        Button(action: open) {
            HStack(spacing: 5) {
                HubPlanDial(outer: ring.outer.used, inner: ring.inner?.used, accent: accent)
                    .overlay { ChatProviderIcon(presentation: mark, size: ring.inner == nil ? 13 : 9) }
                if figure { label.fixedSize() }
            }
            .padding(.leading, 4).padding(.trailing, figure ? 7 : 4).padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(ChatHoverFill())
        .help(help)
        .accessibilityLabel(help.replacingOccurrences(of: "\n", with: ", "))
    }

    private var label: some View {
        HStack(spacing: 2) {
            if let back = ring.back(now: Date()) {
                Image(systemName: "arrow.clockwise").font(.system(size: 8, weight: .semibold))
                Text(back)
            } else {
                Text("\(Int(ring.tightest.used.rounded()))%")
            }
        }
        .font(.system(size: 11, weight: .medium)).monospacedDigit()
        .foregroundStyle(ring.tightest.used >= HubPlanDial.tight ? Semantic.ink : Semantic.secondaryInk)
    }
}

/// The rings: a quiet track each, filled clockwise from the top by what is
/// used. One canvas, so the sidebar has one more thing to walk past, not six,
/// in each frame of an animation elsewhere in it.
struct HubPlanDial: View {
    var outer: Double
    var inner: Double?
    var accent: Color
    static let tight = 75.0
    private static let line: CGFloat = 2.5

    var body: some View {
        Canvas { context, size in
            func ring(_ used: Double, inset: CGFloat) {
                let frame = CGRect(origin: .zero, size: size).insetBy(dx: inset + Self.line / 2, dy: inset + Self.line / 2)
                context.stroke(Path(ellipseIn: frame), with: .color(Semantic.selection), lineWidth: Self.line)
                guard used > 0 else { return }
                var fill = Path()
                fill.addArc(center: CGPoint(x: frame.midX, y: frame.midY), radius: frame.width / 2, startAngle: .degrees(-90),
                            endAngle: .degrees(-90 + 3.6 * min(max(used, 2), 100)), clockwise: false)
                context.stroke(fill, with: .color(colour(used)), style: StrokeStyle(lineWidth: Self.line, lineCap: .round))
            }
            ring(outer, inset: 0)
            if let inner { ring(inner, inset: 4) }
        }
        .frame(width: 28, height: 28)
    }

    /// The bars' own colours: the provider's, amber from 75% and red from 95%.
    private func colour(_ used: Double) -> Color { used >= 95 ? Chroma.bad : used >= Self.tight ? Chroma.warn : accent }
}
