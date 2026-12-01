import AppKit
import SwiftUI

// State-driven accents for the Chat harness: the approval mode's colour, a
// context ring, a provider-hued working shimmer and patch line counts, then
// the chrome the composer and the cards docked above it share. Every colour
// is a dynamic HubTheme.Semantic token or the route accent ChatModel already
// resolves, so nothing here keeps a palette of its own.

/// Approval mode is state the user should read at a glance: Manual asks first
/// (blue), Accept Edits sits in between (neutral), YOLO runs tools without
/// prompts (red). Unknown modes read as Manual, the runtime's default.
enum ChatApprovalAccent {
    static func color(_ mode: String) -> Color {
        switch mode {
        case "yolo": return HubTheme.Semantic.approvalYolo
        case "accept_edits": return HubTheme.Semantic.approvalAcceptEdits
        default: return HubTheme.Semantic.approvalManual
        }
    }
}

/// Folders whose YOLO choice has been confirmed once. Keyed by the resolved
/// path so aliases of one folder share the answer; stored with the other Chat
/// preferences and never sent to the worker.
enum ChatYoloAcknowledgement {
    static let defaultsKey = "chatYoloAcknowledgedWorkspaces"
    static func contains(_ workspace: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []).contains(ChatWorkspaceGroup.identity(workspace))
    }
    static func record(_ workspace: String) {
        var list = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        let key = ChatWorkspaceGroup.identity(workspace)
        guard !list.contains(key) else { return }
        list.append(key); UserDefaults.standard.set(list, forKey: defaultsKey)
    }
}

/// Context used, as a 12pt ring with a 2pt stroke beside the token readout.
/// It wears the provider accent until pressure builds, then amber from 80%
/// and red from 95%, the thresholds TaskWraith's context wheel uses. Callers
/// hide it when the limit is unknown; a ring with no ceiling is decoration.
struct ChatContextRing: View {
    var used: Int
    var limit: Int
    var accent: Color
    var size: CGFloat = 12

    static func fraction(used: Int, limit: Int) -> Double {
        guard limit > 0 else { return 0 }
        return min(1, max(0, Double(used) / Double(limit)))
    }
    static func tint(fraction: Double, accent: Color) -> Color {
        fraction >= 0.95 ? HubTheme.Semantic.contextCritical : fraction >= 0.8 ? HubTheme.Semantic.contextWarn : accent
    }

    var body: some View {
        let fraction = Self.fraction(used: used, limit: limit)
        let tint = Self.tint(fraction: fraction, accent: accent)
        ZStack {
            Circle().stroke(tint.opacity(0.22), lineWidth: 2)
            Circle().trim(from: 0, to: fraction)
                .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A status word that sweeps the provider hue through its glyphs while work
/// is active, the way Codex Desktop and TaskWraith mark "Working". Reduce
/// Motion gets the static accent instead, and idle text keeps the caller's
/// base colour. The sweep is one small TimelineView scoped to this text; the
/// transcript and model loop never redraw for it.
struct ChatShimmerText: View {
    var text: String
    var active: Bool
    var accent: Color
    var base: Color = HubTheme.Semantic.secondaryInk
    var body: some View {
        ChatSharedShimmerText(text: text, active: active, accent: accent, base: base)
    }
}

/// `+12 −3` in the Git indicator's colours and monospace, so a patch row and
/// the header count the same way.
struct ChatPatchStatsLabel: View {
    var stats: ChatPatchStats
    var size: CGFloat = 11
    var body: some View {
        ChatSharedPatchStatsLabel(stats: stats, size: size)
    }
}

// MARK: - Docked chrome

/// Chat's one level of elevation, for the composer and the cards docked above
/// it: a soft shadow under an opaque fill. Put it on the fill, never on the
/// content, so typing does not redraw a shadow.
private struct ChatElevation: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let dark = scheme == .dark
        return content.shadow(color: .black.opacity(dark ? 0.30 : 0.10), radius: dark ? 12 : 14, y: dark ? 3 : 4)
    }
}

/// A card docked above the composer because the chat waits on the user: an
/// approval, a pending question. The card tint sits on an opaque copy of the
/// paper, since a see-through fill would cast no shadow, inside a rim in the
/// waiting-on-you blue.
private struct ChatDockedCard: ViewModifier {
    @Environment(\.hubSurfaceStyle) private var style
    @Environment(\.chatHues) private var hues
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: HubTheme.Radius.panel, style: .continuous)
        return content.background {
            shape.fill(paper).chatElevation()
                .overlay(shape.fill(HubTheme.Semantic.cardFill))
                .overlay(shape.strokeBorder(HubTheme.Semantic.approvalManual.opacity(0.45), lineWidth: 1))
        }
    }
    /// What the transcript pane is painted with (HubGlass.swift).
    private var paper: Color {
        hues.transcriptFill ?? (style == .glass ? HubTheme.Glass.transcript : Color(nsColor: .windowBackgroundColor))
    }
}

extension View {
    func chatElevation() -> some View { modifier(ChatElevation()) }
    func chatDockedCard() -> some View { modifier(ChatDockedCard()) }
}

/// The buttons on a docked card or an empty state. The primary one is drawn
/// as the composer's send button is, ink under a label in the surface colour,
/// so it inverts with the appearance; its quiet partner is an outline.
struct ChatButtonStyle: ButtonStyle {
    var primary = false
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, primary: primary) }

    private struct Face: View {
        let configuration: Configuration
        let primary: Bool
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
            configuration.label
                .font(.system(size: 12, weight: .medium)).lineLimit(1)
                .foregroundStyle(primary ? HubTheme.Semantic.surface : HubTheme.Semantic.ink)
                .padding(.horizontal, 12).frame(height: 26)
                .background {
                    if primary { shape.fill(HubTheme.Semantic.ink) }
                    else {
                        shape.fill(configuration.isPressed ? HubTheme.Semantic.selection : .clear)
                            .overlay(shape.strokeBorder(HubTheme.Semantic.composerRim, lineWidth: 1))
                    }
                }
                .opacity(enabled ? (primary && configuration.isPressed ? 0.8 : 1) : 0.35)
                .contentShape(Rectangle())
        }
    }
}
