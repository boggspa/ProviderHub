import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Matches HubTheme.Semantic/Radius/Spacing on macOS. Text uses native Dynamic
/// Type on the phone, while the surfaces and provider colour remain familiar.
enum CompanionTheme {
    static let surface = adaptive((0.965, 0.965, 0.97, 1), (0.095, 0.098, 0.102, 1))
    static let raised = adaptive((0, 0, 0, 0.045), (1, 1, 1, 0.045))
    static let cardFill = adaptive((0, 0, 0, 0.065), (0, 0, 0, 0.12))
    static let brand = adaptive((0.87, 0.34, 0.1, 1), (1, 0.43, 0.18, 1))
    static let cardRim = brand.opacity(0.20)
    /// An opaque writing surface with a neutral edge, lifted off the transcript:
    /// the composer and the cards docked above it.
    static let composerFill = adaptive((1, 1, 1, 1), (37 / 255, 38 / 255, 41 / 255, 1))
    static let composerRim = adaptive((0, 0, 0, 0.12), (1, 1, 1, 0.14))
    static let selection = adaptive((0, 0, 0, 0.09), (1, 1, 1, 0.09))
    static let hairline = adaptive((0, 0, 0, 0.09), (1, 1, 1, 0.07))
    static let ink = adaptive((0.11, 0.11, 0.11, 1), (0.93, 0.93, 0.93, 1))
    static let secondary = adaptive((0.11, 0.11, 0.11, 0.6), (0.93, 0.93, 0.93, 0.6))
    static let manual = adaptive((0, 0.45, 0.9, 1), (0.44, 0.71, 1, 1))
    static let gitAhead = adaptive((0.56, 0.32, 0.02, 1), (1, 0.69, 0.30, 1))
    /// YOLO's red, which is also the red of a failure.
    static let yolo = adaptive((0.86, 0.15, 0.15, 1), (0.93, 0.35, 0.35, 1))
    static let rowRadius: CGFloat = 8
    /// Code blocks, tables and the wells inside a card.
    static let blockRadius: CGFloat = 10
    static let panelRadius: CGFloat = 14
    static let gap: CGFloat = 12
    static let margin: CGFloat = 18

    /// Which fill a pane takes. The sidebar and inspector share one; the
    /// transcript is the only pane that becomes opaque.
    enum Pane {
        case sidebar
        case inspector
        case transcript
    }

    /// Glass-mode fills, mirroring HubTheme.Glass on the Mac. The side panes
    /// take one step off the material — a lighter gray on dark, a deeper one
    /// on light — and the transcript stops being glass and becomes paper:
    /// solid #121212 on dark, its light counterpart #F4F4F6 on light.
    static let glassPane = adaptive((0, 0, 0, 0.06), (1, 1, 1, 0.07))
    static let glassTranscript = adaptive((244 / 255, 244 / 255, 246 / 255, 1), (18 / 255, 18 / 255, 18 / 255, 1))

    /// The fill a pane takes under the current surface choice, read from the
    /// same `companionSurface` key the settings sheet writes. Solid keeps the
    /// flat surface the phone has always had.
    static func pane(_ pane: Pane, surfaceStyle: String) -> Color {
        guard surfaceStyle == "glass" else { return surface }
        return pane == .transcript ? glassTranscript : glassPane
    }

    /// The approval mode's name and colour, as the Mac composer footer shows them.
    static func approvalLabel(_ mode: String) -> String {
        switch mode { case "accept_edits": return "Accept Edits"; case "yolo": return "YOLO"; default: return "Manual" }
    }
    static func approvalColor(_ mode: String) -> Color {
        switch mode { case "accept_edits": return secondary; case "yolo": return yolo; default: return manual }
    }

    static func accent(_ hex: String?) -> Color {
        guard let hex, hex.count == 7, hex.hasPrefix("#"), let value = UInt32(hex.dropFirst(), radix: 16) else { return secondary }
        return Color(.sRGB, red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255,
                     blue: Double(value & 255) / 255, opacity: 1)
    }
    private static func adaptive(_ light: (Double, Double, Double, Double), _ dark: (Double, Double, Double, Double)) -> Color {
        #if os(iOS)
        Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: c.3)
        })
        #else
        Color(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(red: c.0, green: c.1, blue: c.2, alpha: c.3)
        })
        #endif
    }
}

/// The one reading column: the transcript, the live strip, the cards docked
/// above the composer and the composer share it. 760 points at the default
/// text size, growing with Dynamic Type, with a phone's narrower margins.
struct CompanionColumn: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 760
    func body(content: Content) -> some View {
        content.frame(maxWidth: width).padding(.horizontal, sizeClass == .compact ? 16 : 20).frame(maxWidth: .infinity)
    }
}

/// The one level of elevation, for the composer and the cards docked above
/// it: the writing surface, a one-point rim and a soft shadow under both.
struct CompanionElevation: ViewModifier {
    var cornerRadius: CGFloat
    var rim = CompanionTheme.composerRim
    var lineWidth: CGFloat = 1
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let dark = scheme == .dark
        content
            .background(shape.fill(CompanionTheme.composerFill)
                .shadow(color: .black.opacity(dark ? 0.30 : 0.10), radius: dark ? 6 : 7, y: dark ? 3 : 4))
            .overlay(shape.strokeBorder(rim, lineWidth: lineWidth))
    }
}

/// Feedback for the few taps that commit something. The package's Mac build,
/// which exists for its tests, has none.
enum CompanionHaptic {
    case light, selection, success, warning
    func play() {
        #if os(iOS)
        switch self {
        case .light: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .selection: UISelectionFeedbackGenerator().selectionChanged()
        case .success: UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .warning: UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
        #endif
    }
}

enum CompanionClipboard {
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

extension View {
    func companionCard(cornerRadius: CGFloat, accent: Color? = nil) -> some View {
        background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(CompanionTheme.cardFill))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(accent.map { $0.opacity(0.22) } ?? CompanionTheme.cardRim, lineWidth: 0.5))
    }

    /// An iPad pointer settles on what it can press, in that control's shape.
    func companionHover(cornerRadius: CGFloat = CompanionTheme.rowRadius) -> some View {
        #if os(iOS)
        contentShape(.hoverEffect, RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)).hoverEffect(.highlight)
        #else
        self
        #endif
    }

    /// A long press on a message offers its whole text. What lifts is the
    /// message's start on an opaque card: left to the system, a long reply is
    /// lifted whole, shrunk to fit the screen with the transcript showing
    /// through it.
    func companionCopyMenu(_ text: String) -> some View {
        contextMenu {
            Button { CompanionClipboard.copy(text) } label: { Label("Copy", systemImage: "doc.on.doc") }
        } preview: {
            // Its own height first: squeezed into the cap, every paragraph would truncate to a line.
            padding(14).frame(maxWidth: 320, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: 280, alignment: .top).clipped().background(CompanionTheme.composerFill)
        }
    }

    /// A sheet's title sits in its bar, leaving the sheet's height to its content.
    @ViewBuilder func companionInlineTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}

extension RemoteChat {
    var displayModel: String { modelLabel.flatMap { $0.isEmpty ? nil : $0 } ?? "Assistant" }
    var displayProvider: String { providerLabel.flatMap { $0.isEmpty ? nil : $0 } ?? displayModel }
    var providerAccent: Color { CompanionTheme.accent(accent) }
    /// The run, a steer, a branch or a side chat, as the Mac's rail counts it.
    var running: Bool { active ?? busy }
    /// The chat is stopped until its person answers: an approval, or a Team's question.
    var waiting: Bool { pendingApproval || status == "needs_input" }
    /// How a chat that is neither ready nor running stands, for the rail's
    /// second line. Ready says nothing and a run is the spinner's to say.
    var standing: String? {
        if pendingApproval { return "Needs approval" }
        switch status {
        case "needs_input": return "Needs your answer"
        case "stopped": return "Stopped"
        case "interrupted": return "Interrupted"
        case "limit_reached": return "Limit reached"
        case "error": return "Failed"
        default: return nil
        }
    }
}
