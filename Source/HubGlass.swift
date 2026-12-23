import AppKit
import SwiftUI

extension View {
    /// Tonal container treatment; callers keep their existing geometry.
    func hubCard(cornerRadius: CGFloat, accent: Color? = nil) -> some View {
        background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(HubTheme.Semantic.cardFill))
        .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(accent.map { $0.opacity(0.22) } ?? HubTheme.Semantic.cardRim, lineWidth: 0.5))
    }

    /// The pane treatment for the window's Glass/Solid choice. In Glass mode
    /// the side panes take one step off the glass and the transcript goes
    /// solid; in Solid mode the opaque window background already separates
    /// them, so the modifier paints nothing and the pane keeps its own look.
    func hubGlassPane(_ pane: HubGlassPane) -> some View {
        modifier(HubGlassPaneModifier(pane: pane))
    }
}

/// Which Glass-mode fill a pane takes. The sidebar and inspector share one;
/// the transcript is the only pane that becomes opaque.
enum HubGlassPane {
    case sidebar
    case inspector
    case transcript
}

/// The surface style the panes resolve against, injected once per window from
/// the same `@AppStorage` key the settings page writes, so a change redraws
/// every pane without each of them reading UserDefaults.
private struct HubSurfaceStyleKey: EnvironmentKey {
    static let defaultValue = HubTheme.WindowStyle.Mode.glass
}

extension EnvironmentValues {
    var hubSurfaceStyle: HubTheme.WindowStyle.Mode {
        get { self[HubSurfaceStyleKey.self] }
        set { self[HubSurfaceStyleKey.self] = newValue }
    }
}

private struct HubGlassPaneModifier: ViewModifier {
    let pane: HubGlassPane
    @Environment(\.hubSurfaceStyle) private var style
    @Environment(\.chatHues) private var hues

    /// One structural path for both styles: only the fill changes, so toggling
    /// Glass/Solid keeps the pane's identity and the state it owns (scroll
    /// position, open folds, loaded history) instead of rebuilding it.
    func body(content: Content) -> some View {
        content.background(fill)
    }

    private var fill: Color {
        // A chosen transcript colour is opaque in both styles: in Glass it
        // replaces the paper, and the side panes stay glass.
        if pane == .transcript, let custom = hues.transcriptFill { return custom }
        guard style == .glass else { return .clear }
        return pane == .transcript ? HubTheme.Glass.transcript : HubTheme.Glass.pane
    }
}

extension View {
    /// What a window's part stands on: glass under its veil, or the Solid
    /// window. Also firms the text styles the system picks near Dynamic's turn.
    func hubWindowBackdrop(_ style: HubTheme.WindowStyle.Mode) -> some View {
        modifier(HubSystemInk()).background { HubWindowBackdrop(style: style).ignoresSafeArea() }
    }
}

extension ChatHueSurface {
    /// Colours the user chose for Chat fade and firm with the app's own.
    static func followDaylight() {
        fadedFill = { light, dark in
            HubDaylight.shared.daylight.map { Color(nsColor: HubDaylight.surface(light: light, dark: dark, daylight: $0)) }
        }
        // Read, not glanced at: it asks for more than a mark does.
        firmedText = { HubDaylight.tint($0, dark: $1, level: HubDaylight.shared.level, standing: 3.5) }
    }
}

/// Its own view, so the fade at dawn and dusk redraws this and not the window.
private struct HubWindowBackdrop: View {
    let style: HubTheme.WindowStyle.Mode
    var body: some View {
        if style == .glass { VibrancyBackground().overlay(HubTheme.Semantic.glassScrim) }
        else { HubTheme.Semantic.window }
    }
}

/// `.primary` and its quieter steps are the system's own and know nothing of
/// the hour. Near the turn they are asked for as Increase Contrast shows them;
/// the rest of the day this leaves the environment as it found it.
private struct HubSystemInk: ViewModifier {
    func body(content: Content) -> some View {
        let firming = HubDaylight.shared.firming
        content.transformEnvironment(\._colorSchemeContrast) { if firming { $0 = .increased } }
    }
}

/// Window vibrancy behind the shell: the desktop shows through the glass.
/// The material follows the effective appearance (HubTheme.Appearance): HUD
/// glass on dark, popover glass on light, so the window re-tints on a change
/// without any SwiftUI state.
struct VibrancyBackground: NSViewRepresentable {
    final class AppearanceGlass: NSVisualEffectView {
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            material = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .hudWindow : .popover
        }
    }
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = AppearanceGlass()
        view.blendingMode = .behindWindow; view.state = .active
        view.viewDidChangeEffectiveAppearance()
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
