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
/// can keep a neutral track for missing readings or a fixed tint for totals.
struct ChatContextRing: View {
    var used: Int
    var limit: Int
    var accent: Color
    var size: CGFloat = 12
    var showsPressure = true

    static func fraction(used: Int, limit: Int) -> Double {
        guard limit > 0 else { return 0 }
        return min(1, max(0, Double(used) / Double(limit)))
    }
    static func tint(fraction: Double, accent: Color) -> Color {
        fraction >= 0.95 ? HubTheme.Semantic.contextCritical : fraction >= 0.8 ? HubTheme.Semantic.contextWarn : accent
    }

    var body: some View {
        let fraction = Self.fraction(used: used, limit: limit)
        let tint = showsPressure ? Self.tint(fraction: fraction, accent: accent) : accent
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

/// Reported tokens and the effective window available to this seat.
struct ChatContextUsage {
    var used: Int?
    var limit: Int?

    static func total(_ seats: [Self]) -> Self {
        let reported = seats.compactMap(\.used)
        let limits = seats.compactMap(\.limit)
        return Self(used: reported.isEmpty ? nil : reported.reduce(0, +),
                    limit: limits.count == seats.count && !limits.isEmpty ? limits.reduce(0, +) : nil)
    }

    var readout: String {
        let usedText = used.map(Self.count) ?? "—"
        if let limit { return usedText + " / " + Self.count(limit) }
        return used.map { Self.count($0) + " used" } ?? "Awaiting usage"
    }

    private static func count(_ value: Int) -> String {
        value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
    }
}

private struct ChatContextSeat: Identifiable {
    var id: String
    var name: String
    var modelName: String
    var route: ChatRoute?
    var working: Bool
    var usage: ChatContextUsage
}

struct ChatComposerContext: View {
    @ObservedObject var model: ChatModel
    @State private var showing = false
    @Environment(\.colorScheme) private var scheme

    private var seats: [ChatContextSeat] {
        if let team = model.team, team.enabled {
            let routesByID = Dictionary(model.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return team.members.map { member in
                let route = routesByID[member.choice]
                // The runtime reports the effective cap, including smaller model windows.
                let usage = ChatContextUsage(used: member.usage, limit: member.context)
                return ChatContextSeat(id: member.id, name: member.name, modelName: member.label, route: route,
                                       working: member.status == "working" || member.id == team.activeMemberID, usage: usage)
            }
        }
        guard let chat = model.selected else { return [] }
        let route = model.selectedRoute
        let usage = ChatContextUsage(used: model.tokenUsage, limit: model.contextLimit ?? route?.context)
        return [ChatContextSeat(id: chat.id, name: route?.label ?? chat.route, modelName: "", route: route,
                                working: model.busy, usage: usage)]
    }

    private var summary: (title: String, total: ChatContextUsage)? {
        if let team = model.team, team.enabled {
            guard !team.members.isEmpty else { return nil }
            let total = ChatContextUsage.total(team.members.map { ChatContextUsage(used: $0.usage, limit: $0.context) })
            return ("Team context", total)
        }
        guard model.selected != nil else { return nil }
        let usage = ChatContextUsage(used: model.tokenUsage, limit: model.contextLimit ?? model.selectedRoute?.context)
        return ("Model context", usage)
    }

    var body: some View {
        if let summary {
            let total = summary.total
            let title = summary.title
            Button { showing.toggle() } label: {
                ComposerContextButtonFace(used: total.used ?? 0, limit: total.limit ?? 0, light: scheme == .light)
                    .equatable()
            }
            .buttonStyle(.plain).modifier(ChatHoverFill())
            .accessibilityLabel(title).accessibilityValue(total.readout)
            .accessibilityHint("Show context usage by model")
            .help(title + " · " + total.readout)
            .popover(isPresented: $showing, arrowEdge: .top) {
                let seats = self.seats
                let panel = VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Text(title).font(.system(size: 13, weight: .semibold))
                        Spacer()
                        if model.team?.enabled == true {
                            Text(total.readout).font(.system(size: 12, weight: .medium))
                                .accessibilityLabel("Total reported usage " + total.readout)
                        }
                    }
                    Divider()
                    ViewThatFits(in: .vertical) {
                        memberRows(seats)
                        ScrollView { memberRows(seats) }.frame(height: 300)
                    }
                    .frame(maxHeight: 300)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14).frame(width: 330)
                #if compiler(>=6.2)
                if #available(macOS 26.0, *) {
                    panel.glassEffect(.regular, in: .rect(cornerRadius: 16))
                        .presentationBackground(.clear)
                } else {
                    panel.presentationBackground(.regularMaterial)
                }
                #else
                panel.presentationBackground(.regularMaterial)
                #endif
            }
            .onChange(of: model.selectedID) { _, _ in showing = false }
        }
    }

    private func memberRows(_ seats: [ChatContextSeat]) -> some View {
        VStack(spacing: 0) {
            ForEach(seats) { seat in
                HStack(spacing: 9) {
                    ChatProviderIcon(presentation: seat.route?.presentation, size: 18)
                    ChatContextRing(used: seat.usage.used ?? 0, limit: seat.usage.limit ?? 0, accent: seat.route?.accent ?? .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(seat.name).font(.system(size: 12, weight: seat.working ? .semibold : .regular))
                        if !seat.modelName.isEmpty, seat.modelName != seat.name {
                            Text(seat.modelName).font(HubTheme.Typography.detail).foregroundStyle(.secondary)
                        }
                    }.lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text(seat.usage.readout).font(HubTheme.Typography.detail).fixedSize()
                }
                .padding(.vertical, 5)
                .accessibilityElement(children: .combine)
                .accessibilityValue(seat.working ? "Working" : "")
                .help(seat.name + (seat.modelName == seat.name || seat.modelName.isEmpty ? "" : " · " + seat.modelName)
                      + " · " + seat.usage.readout)
            }
        }
    }
}

private struct ComposerContextButtonFace: View, Equatable {
    var used: Int
    var limit: Int
    var light: Bool
    var body: some View {
        ChatContextRing(used: used, limit: limit, accent: .white, size: 14, showsPressure: false)
            .shadow(color: light ? .black.opacity(0.65) : .clear, radius: 0.8)
            .frame(width: 26, height: 26).contentShape(Rectangle())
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
