import SwiftUI

private struct ChatAnimationsActiveKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    var chatAnimationsActive: Bool {
        get { self[ChatAnimationsActiveKey.self] }
        set { self[ChatAnimationsActiveKey.self] = newValue }
    }
}

/// The desktop's live wording, driven only by the newest row in the current
/// contribution. Historical tool calls never keep a member looking active.
struct ChatActivityDescription: Equatable {
    var verb: String
    var subject = ""
    var code = false
    var live = true

    static func describe(status: String, kind: String = "", tool: String? = nil, summary: String? = nil,
                         runningTool: Bool = false, streaming: Bool = false, reason: String = "",
                         stopping: Bool = false, transition: String? = nil) -> Self {
        if let transition, !transition.isEmpty { return Self(verb: transition) }
        if stopping { return Self(verb: "Stopping…") }
        if status == "waiting" { return Self(verb: "Waiting", subject: reason, live: false) }
        if status == "continuing" { return Self(verb: "Continuing…") }
        if kind == "tool", runningTool {
            let display = ChatToolDisplay.describe(tool: tool, summary: summary, live: true)
            return Self(verb: display.verb, subject: display.subject, code: display.code)
        }
        if kind == "assistant", streaming { return Self(verb: "Replying…") }
        return Self(verb: "Thinking…")
    }
}

/// One member inside a collapsed activity count. The icon is chosen by route;
/// the name stays in the accessible label so identical provider marks do not
/// erase who is in the group.
struct ChatActivityParticipant: Equatable, Identifiable {
    var id: String
    var name: String
    var route: String
}

/// Live rows that share a state, in the order the rows were given (roster order).
struct ChatActivityBucket: Equatable, Identifiable {
    var title: String
    var participants: [ChatActivityParticipant]
    var live: Bool
    var id: String { title }
    var count: Int { participants.count }

    var accessibilityLabel: String {
        let names = participants.map(\.name).filter { !$0.isEmpty }.joined(separator: ", ")
        return names.isEmpty ? "\(count) \(title)" : "\(count) \(title), \(names)"
    }
}

/// Counts for the collapsed strip. A shell is "Running a command"; every other
/// tool keeps its own live verb, so an edit or a read is not a command.
enum ChatActivityBuckets {
    struct Row: Equatable {
        var id: String
        var name: String
        var route: String
        var verb: String
        var live: Bool
    }

    static func group(_ rows: [Row]) -> [ChatActivityBucket] {
        var titles: [String] = []
        var grouped: [String: (live: Bool, people: [ChatActivityParticipant])] = [:]
        for row in rows {
            let title = title(for: row.verb)
            var current = grouped[title] ?? (live: false, people: [])
            if grouped[title] == nil { titles.append(title) }
            current.live = current.live || row.live
            current.people.append(ChatActivityParticipant(id: row.id, name: row.name, route: row.route))
            grouped[title] = current
        }
        return titles.compactMap { title in
            grouped[title].map { ChatActivityBucket(title: title, participants: $0.people, live: $0.live) }
        }
    }

    /// Large teams share one line. Keep explicit transitions such as Stop
    /// visible even if other members are still working.
    static func overview(_ buckets: [ChatActivityBucket]) -> String {
        overviewGroups(buckets).map { "\($0.count) \($0.title)" }.joined(separator: " · ")
    }

    /// The overview's states with who is in each, in roster order, so the
    /// line can draw each member's provider mark beside its count.
    static func overviewGroups(_ buckets: [ChatActivityBucket]) -> [ChatActivityBucket] {
        let order = ["working", "waiting", "stopping", "interrupting for your update"]
        var groups: [String: ChatActivityBucket] = [:]
        for bucket in buckets {
            let title: String
            switch bucket.title {
            case "Waiting": title = "waiting"
            case "Stopping": title = "stopping"
            case "Interrupting for your update": title = "interrupting for your update"
            default: title = "working"
            }
            var group = groups[title] ?? ChatActivityBucket(title: title, participants: [], live: false)
            group.participants += bucket.participants
            group.live = group.live || bucket.live
            groups[title] = group
        }
        return order.compactMap { groups[$0] }
    }

    /// "Running" is only the live shell phrasing from `ChatToolDisplay`.
    static func title(for verb: String) -> String {
        switch verb {
        case "Running", "Ran", "Running a command", "Ran a command":
            return "Running a command"
        case "Interrupting for your update…":
            return "Interrupting for your update"
        default:
            return verb.hasSuffix("…") ? String(verb.dropLast()) : verb
        }
    }
}

/// Shared with the Mac's shimmer: it updates just its own label, respects
/// Reduce Motion, and does not make the transcript redraw on every frame.
struct ChatSharedShimmerText: View {
    var label: Text
    var active: Bool
    var accent: Color
    var base: Color = .secondary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatAnimationsActive) private var animationsActive
    var body: some View {
        if active, !reduceMotion, animationsActive {
            label.foregroundStyle(base)
                .overlay { Sweep(accent: accent) }.mask(label).accessibilityLabel(label)
        } else { label.foregroundStyle(active ? accent : base) }
    }

    /// Animate only the gradient's translation. Each live member can keep a
    /// sweep in flight without a timeline calling its label body every frame.
    private struct Sweep: View {
        var accent: Color
        @State private var running = false

        var body: some View {
            GeometryReader { geometry in
                let width = geometry.size.width
                LinearGradient(colors: [.clear, accent, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: width * 0.7)
                    .offset(x: running ? width : -width * 0.7)
                    .animation(.linear(duration: 1.6).repeatForever(autoreverses: false), value: running)
            }
            .onAppear { running = true }
            .onDisappear { running = false }
        }
    }
}

extension ChatSharedShimmerText {
    init(text: String, active: Bool, accent: Color, base: Color = .secondary) {
        self.init(label: Text(text), active: active, accent: accent, base: base)
    }
}

struct ChatSharedActivityLabel<Mark: View>: View {
    var name: String
    var verb: String
    var subject: String
    var code: Bool
    var live: Bool
    var accent: Color
    var ink: Color
    var secondary: Color
    var scale: CGFloat = 1
    var truncatesVerb = false
    var formattedVerb: AttributedString? = nil
    @ViewBuilder var mark: () -> Mark
    var body: some View {
        HStack(spacing: 6 * scale) {
            mark()
            Text(name).font(.system(size: 11.5 * scale, weight: .semibold)).foregroundStyle(ink).lineLimit(1).fixedSize()
            ChatSharedShimmerText(label: formattedVerb.map { Text($0) } ?? Text(verb), active: live, accent: accent, base: secondary)
                // A fixed SwiftUI font weight overrides Markdown emphasis.
                .font(.system(size: 11.5 * scale, weight: formattedVerb == nil ? .medium : nil))
                .lineLimit(truncatesVerb ? 1 : nil)
                .fixedSize(horizontal: !truncatesVerb, vertical: true)
            if !subject.isEmpty {
                Text(subject).font(.system(size: (code ? 11 : 11.5) * scale, design: code ? .monospaced : .default))
                    .foregroundStyle(secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }.contentShape(Rectangle())
    }
}

/// The collapsed team row: a count per state, and one provider icon per member
/// in that state. Four or more members share the overview's states (working,
/// waiting, stopping), still with every member's icon beside its count; a
/// narrow width scrolls that line instead of dropping a member.
struct ChatSharedActivitySummary<Mark: View>: View {
    var buckets: [ChatActivityBucket]
    var expanded: Bool
    var ink: Color
    var secondary: Color
    var scale: CGFloat = 1
    var accent: (ChatActivityParticipant) -> Color
    var onToggle: () -> Void
    @ViewBuilder var mark: (ChatActivityParticipant) -> Mark

    var body: some View {
        HStack(alignment: .center, spacing: 4 * scale) {
            Button(action: onToggle) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9 * scale, weight: .bold))
                    .foregroundStyle(secondary)
                    .frame(width: 28 * scale, height: 28 * scale)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "Hide individual activity" : "Show individual activity")
            if buckets.reduce(0, { $0 + $1.count }) >= 4 {
                fittedOverview
            } else {
                ViewThatFits(in: .horizontal) {
                    chips(buckets)
                    fittedOverview
                }
            }
        }
    }

    private var fittedOverview: some View {
        ViewThatFits(in: .horizontal) {
            overview
            ScrollView(.horizontal, showsIndicators: false) { overview }
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// "[marks] 2 working · [marks] 2 waiting": the counts the line has room
    /// for, each with the provider icon of every member it counts.
    private var overview: some View {
        let groups = ChatActivityBuckets.overviewGroups(buckets)
        return Button(action: onToggle) {
            HStack(spacing: 6 * scale) {
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                    if index > 0 {
                        Text("·").font(.system(size: 11.5 * scale, weight: .medium)).foregroundStyle(secondary)
                    }
                    bucketLabel(group)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(groups.map(\.accessibilityLabel).joined(separator: ", "))
        .accessibilityHint(expanded ? "Hide individual activity" : "Show individual activity")
    }

    private func bucketLabel(_ bucket: ChatActivityBucket) -> some View {
        HStack(spacing: 4 * scale) {
            HStack(spacing: 2 * scale) {
                ForEach(bucket.participants) { person in
                    mark(person).accessibilityHidden(true)
                }
            }
            ChatSharedShimmerText(text: "\(bucket.count) \(bucket.title)", active: bucket.live,
                accent: bucket.participants.first.map(accent) ?? ink, base: secondary)
                .font(.system(size: 11.5 * scale, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func chips(_ buckets: [ChatActivityBucket]) -> some View {
        HStack(spacing: 10 * scale) {
            ForEach(buckets) { bucket in
                Button(action: onToggle) { bucketLabel(bucket) }
                .buttonStyle(.plain)
                .accessibilityLabel(bucket.accessibilityLabel)
            }
        }
    }
}
