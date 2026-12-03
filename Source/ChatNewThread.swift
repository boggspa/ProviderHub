import SwiftUI

// The New Thread room: what a pane shows between its header and its composer
// until the first prompt starts the thread. The composer sits in the middle of
// the pane with the repository's name above it, the way other agent desks do,
// and a row of cycling usage elements rests at the foot. The first send moves
// the composer to the bottom of the pane, where it stays for the thread.
//
// Nothing here keeps a provider colour table. A provider the Chat knows by
// route gives its accent; one it does not takes a stable hue of its own, so a
// chip in the usage strip matches the same provider's mark wherever both draw.

private typealias Semantic = HubTheme.Semantic

/// A folder path with the home directory as a tilde, as the header's menus
/// write one. ChatWindow keeps its own; this file must not reach into it.
private func chatNewThreadShortPath(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

/// Where the composer sits in a pane, and what is drawn around it.
enum ChatNewThreadStage: Equatable {
    /// A chat is open and has no turns yet.
    case fresh
    /// The thread has started.
    case thread

    /// `fresh` only while nothing has been sent: the first entry, a running
    /// turn or a banked message all start the thread's own layout.
    static func stage(entries: Int, busy: Bool, scheduled: Int, connected: Bool) -> ChatNewThreadStage {
        entries == 0 && !busy && scheduled == 0 ? .fresh : .thread
    }
}

extension ChatModel {
    var newThreadStage: ChatNewThreadStage {
        ChatNewThreadStage.stage(entries: entries.count, busy: busy, scheduled: scheduled.count, connected: connected)
    }
    /// The chat is open and waiting for its first prompt.
    var isNewThread: Bool { selectedID != nil && newThreadStage == .fresh }

    /// The repository the next prompt works in, as the welcome names it.
    var newThreadWorkspace: String { selected?.workspace ?? recentFolders.first ?? NSHomeDirectory() }
}

/// The welcome above a fresh composer: the working repository's name, which
/// is a menu over the saved folders and the folder picker, then what the
/// prompt will use.
struct ChatNewThreadWelcome: View {
    @ObservedObject var model: ChatModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let workspace = model.newThreadWorkspace
        let route = model.selectedRoute ?? model.models.first
        VStack(spacing: 10) {
            Menu {
                Button("Choose Folder…") { model.chooseFolder() }
                if !model.recentFolders.isEmpty {
                    Divider()
                    ForEach(model.recentFolders, id: \.self) { folder in
                        Button { model.setFolder(folder) } label: {
                            if folder == workspace { Label(chatNewThreadShortPath(folder), systemImage: "checkmark") }
                            else { Text(chatNewThreadShortPath(folder)) }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(workspaceName(workspace))
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(hovering ? Semantic.ink : Semantic.secondaryInk)
                        .lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Semantic.secondaryInk.opacity(hovering ? 0.9 : 0.5))
                }
                .contentShape(Rectangle())
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                    .fill(hovering ? Semantic.raisedSurface : .clear))
                .onHover { hovering = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
            }
            // Plain, so the name keeps its weight and colour, as the header's
            // folder menu does.
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .disabled(!model.connected || model.busy || model.branchBusy)
            .accessibilityLabel("Working folder: " + workspaceName(workspace))
            .help(chatNewThreadShortPath(workspace) + " — choose the folder tools work in")
            if let route {
                HStack(spacing: 7) {
                    // A Team shows a mark for each member's provider; a solo
                    // chat keeps the one provider icon it always had.
                    if let team = model.team, team.enabled, !team.members.isEmpty {
                        ChatNewThreadProviderRow(routes: team.members.compactMap { member in
                            model.models.first { $0.route == member.route && $0.account == member.account }
                        })
                    } else {
                        ChatProviderIcon(presentation: route.presentation, size: 13)
                    }
                    Text(route.label)
                }
                .font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 18)
        .frame(maxWidth: 560)
    }

    private func workspaceName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? chatNewThreadShortPath(path) : name
    }
}

/// The provider icons of a Team's members, overlapped in a row, as other
/// agent desks stack avatars. Each keeps its own provider's mark.
struct ChatNewThreadProviderRow: View {
    var routes: [ChatRoute]
    var size: CGFloat = 18
    /// How far each mark stands out from under the one before it.
    var step: CGFloat = 7

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(routes.enumerated()), id: \.offset) { index, route in
                ChatProviderIcon(presentation: route.presentation, size: size)
                    .background(Circle().fill(Semantic.composerFill))
                    .overlay(Circle().strokeBorder(Semantic.composerFill, lineWidth: 1.5))
                    .zIndex(Double(routes.count - index))
                    .padding(.leading, index == 0 ? 0 : step)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Team: " + routes.map(\.label).joined(separator: ", "))
    }
}

/// One of the usage elements the New Thread room cycles through. Each is a
/// small figure of the same history Limit Counter keeps.
enum ChatUsageElement: String, CaseIterable, Identifiable {
    /// One tile for each of the last 365 days.
    case heatmapYear = "heatmapYear"
    /// One tile for each two hours of the last 90 days.
    case heatmapQuarter = "heatmapQuarter"
    /// One bar for each week of the last year.
    case chartYear = "chartYear"
    /// One bar for each day of the last 90 days.
    case chartQuarter = "chartQuarter"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .heatmapYear: "365 day usage heatmap"
        case .heatmapQuarter: "90 day usage heatmap"
        case .chartYear: "365 day usage chart"
        case .chartQuarter: "90 day usage chart"
        }
    }
    var shortTitle: String {
        switch self {
        case .heatmapYear: "Year · days"
        case .heatmapQuarter: "90 days · 2h"
        case .chartYear: "Year · weeks"
        case .chartQuarter: "90 days · days"
        }
    }
}

/// A compact token count: 1.2K, 3.4M, 5.6B.
func chatUsageCount(_ value: Double) -> String {
    let magnitude = abs(value)
    switch magnitude {
    case 1_000_000_000...: return String(format: "%.1fB", value / 1_000_000_000)
    case 1_000_000...: return String(format: "%.1fM", value / 1_000_000)
    case 1_000...: return String(format: "%.1fK", value / 1_000)
    default: return String(Int(value.rounded()))
    }
}

/// One day's or week's usage, split by provider so each keeps its own
/// colour inside the tile or bar.
struct ChatUsageSlice: Identifiable, Equatable {
    var provider: String
    var tokens: Double
    var id: String { provider }
}

/// The tokens in one bucket, largest provider first, as the slices of a tile.
func chatUsageSlices(_ bucket: HubModelUsageBucket) -> [ChatUsageSlice] {
    bucket.tokensByProvider
        .filter { $0.value > 0 }
        .map { ChatUsageSlice(provider: $0.key, tokens: $0.value) }
        .sorted { $0.tokens == $1.tokens ? $0.provider < $1.provider : $0.tokens > $1.tokens }
}

/// The provider accents the usage elements share with the rest of the Hub:
/// the accent of a provider the Chat knows by route, otherwise a hue that is
/// stable for the provider's id.
struct ChatUsageAccents {
    var byProvider: [String: Color] = [:]

    init(routes: [ChatRoute]) {
        for route in routes {
            byProvider[route.connectionID] = route.connectionAccent
        }
    }

    func color(for provider: String) -> Color {
        if let known = byProvider[provider] { return known }
        // A stable hue from the id's characters, so a provider keeps its
        // colour from one launch to the next.
        var hash: UInt64 = 5_381
        for byte in provider.utf8 { hash = (hash ^ UInt64(byte)) &* 33 }
        let hue = Double(hash % 360)
        return Color(hue: hue / 360, saturation: 0.62, brightness: 0.92)
    }
}

// MARK: - Usage series

/// Which providers the usage elements count. `all` adds every provider
/// together; one provider shows its own share of each tile and bar.
enum ChatUsageFilter: Equatable {
    case all
    case provider(String)

    var providerID: String? { if case .provider(let id) = self { return id }; return nil }

    /// The tokens one bucket counts under this filter.
    func tokens(in bucket: HubModelUsageBucket) -> Double {
        providerID.map { bucket.tokensByProvider[$0] ?? 0 } ?? bucket.tokensByProvider.values.reduce(0, +)
    }
}

/// The history one element draws: one value per tile or bar, oldest first,
/// with the window totals the strip's header shows.
struct ChatUsageSeries: Equatable {
    var element: ChatUsageElement
    var values: [Double]
    /// One value per bar, split by provider, so a stacked bar keeps each
    /// provider's colour. Empty for a heatmap, whose tiles take one shade.
    var stacks: [[ChatUsageSlice]] = []
    /// Every provider in the figure, largest share first, for the chips.
    var providers: [ChatUsageSlice]
    var today: Double
    var week: Double
    var month: Double
    /// When the first tile or bar starts, so a calendar heatmap can place
    /// its oldest day on the right weekday.
    var startsAt: Date?
    var peak: Double { values.max() ?? 0 }
    var total: Double { values.reduce(0, +) }

    static let day: TimeInterval = 86_400

    /// The series for `element` from a snapshot's buckets, which run oldest
    /// first with today last.
    static func make(_ element: ChatUsageElement, snapshot: HubModelUsageSnapshot, filter: ChatUsageFilter, now: Date) -> ChatUsageSeries {
        let buckets: [HubModelUsageBucket]
        var stacks: [[ChatUsageSlice]] = []
        switch element {
        case .heatmapYear: buckets = snapshot.days
        case .heatmapQuarter: buckets = snapshot.twoHours
        case .chartYear:
            buckets = snapshot.weeks
            stacks = buckets.map { chatUsageSlices($0).filter { filter.providerID == nil || $0.provider == filter.providerID } }
        case .chartQuarter:
            buckets = snapshot.last90Days
            stacks = buckets.map { chatUsageSlices($0).filter { filter.providerID == nil || $0.provider == filter.providerID } }
        }
        let values = buckets.map { filter.tokens(in: $0) }
        var providers: [String: Double] = [:]
        for bucket in buckets {
            for (provider, tokens) in bucket.tokensByProvider where tokens > 0 && (filter.providerID == nil || provider == filter.providerID) {
                providers[provider, default: 0] += tokens
            }
        }
        var chips: [ChatUsageSlice] = []
        for (provider, tokens) in providers { chips.append(ChatUsageSlice(provider: provider, tokens: tokens)) }
        chips.sort { $0.tokens == $1.tokens ? $0.provider < $1.provider : $0.tokens > $1.tokens }
        let todayStart = floor(now.timeIntervalSince1970 / day) * day
        // Today and the six days before it make the week; today and the
        // twenty-nine before it, the month. Both end on today's bucket.
        let weekStart = todayStart - 6 * day
        let monthStart = todayStart - 29 * day
        func tokens(since start: TimeInterval) -> Double {
            snapshot.days.filter { $0.start.timeIntervalSince1970 >= start }.reduce(0) { $0 + filter.tokens(in: $1) }
        }
        return ChatUsageSeries(element: element, values: values, stacks: stacks, providers: chips,
                               today: snapshot.days.last.map { filter.tokens(in: $0) } ?? 0,
                               week: tokens(since: weekStart), month: tokens(since: monthStart),
                               startsAt: buckets.first?.start)
    }
}

// MARK: - Usage strip

/// The usage elements at the foot of the New Thread room, on TaskWraith's
/// pattern: one figure at a time that steps through the four on its own and
/// by hand, a header of window totals, and the providers as chips in their
/// own accents that narrow every figure to one provider.
struct ChatUsageStrip: View {
    @ObservedObject var store: HubModelUsageStore
    var routes: [ChatRoute]
    /// The element showing and the provider filter. The room keeps them, so
    /// a new thread reopens where the last one left off.
    @Binding var element: ChatUsageElement
    @Binding var filter: ChatUsageFilter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// While the pointer rests on the strip, cycling waits.
    @State private var hovering = false
    /// Restarted by each manual step, so the figure just chosen keeps its turn.
    @State private var cycleToken = 0

    /// How long each element shows before the next.
    static let cycle: TimeInterval = 10
    /// The newest `now` a redraw used, so the header's day boundaries hold
    /// still between redraws within a session.
    @State private var now = Date()

    var body: some View {
        let series = ChatUsageSeries.make(element, snapshot: store.snapshot, filter: filter, now: now)
        let accents = ChatUsageAccents(routes: routes)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(element.title).font(HubTheme.Typography.rowTitle).foregroundStyle(Semantic.ink).lineLimit(1)
                Spacer(minLength: 8)
                totals(series)
                stepButtons
            }
            if !series.providers.isEmpty {
                HStack(spacing: 6) {
                    ForEach(series.providers.prefix(6)) { slice in
                        providerChip(slice, accent: accents.color(for: slice.provider))
                    }
                    if series.providers.count > 6 {
                        Text("+\(series.providers.count - 6)").font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
                    }
                }
            }
            ChatUsageFigure(series: series, accents: accents)
                .frame(height: element == .heatmapYear ? 40 : element == .heatmapQuarter ? 72 : 54)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.panel, style: .continuous).fill(Semantic.raisedSurface))
        .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.panel, style: .continuous)
            .strokeBorder(Semantic.hairline, lineWidth: 1))
        .frame(maxWidth: 680)
        .onHover { hovering = $0 }
        .task(id: cycleToken) {
            // A tick every `cycle` seconds; a step or a hover restarts it.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.cycle))
                guard !Task.isCancelled, !hovering else { continue }
                now = Date()
                element = ChatUsageElement.after(element)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model usage: " + element.title)
    }

    /// The tokens of the last day, week and month, as Limit Counter heads
    /// its activity.
    private func totals(_ series: ChatUsageSeries) -> some View {
        HStack(spacing: 10) {
            Text(chatUsageCount(series.today) + " today").foregroundStyle(Semantic.ink)
            Text(chatUsageCount(series.week) + " 7D")
            Text(chatUsageCount(series.month) + " 30D")
        }
        .font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private var stepButtons: some View {
        HStack(spacing: 0) {
            stepButton("chevron.left", "Previous usage element", -1)
            stepButton("chevron.right", "Next usage element", 1)
        }
    }

    private func stepButton(_ glyph: String, _ label: String, _ direction: Int) -> some View {
        Button { element = ChatUsageElement.step(element, direction); cycleToken += 1 } label: {
            Image(systemName: glyph).font(.system(size: 9, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).help(label)
    }

    private func providerChip(_ slice: ChatUsageSlice, accent: Color) -> some View {
        let selected = filter.providerID == slice.provider
        return Button {
            // The chosen chip again returns to every provider.
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                filter = selected ? .all : .provider(slice.provider)
            }
        } label: {
            HStack(spacing: 5) {
                Circle().fill(accent).frame(width: 6, height: 6)
                Text(slice.provider).font(HubTheme.Typography.detail)
                    .foregroundStyle(selected ? accent : Semantic.secondaryInk).lineLimit(1)
            }
            .padding(.horizontal, 8).frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? accent.opacity(0.16) : Semantic.selection))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? accent.opacity(0.55) : Color.clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Usage for " + slice.provider)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension ChatUsageElement {
    /// The element `direction` places away, wrapping round the four.
    static func step(_ element: ChatUsageElement, _ direction: Int) -> ChatUsageElement {
        let all = allCases
        guard let index = all.firstIndex(of: element) else { return element }
        return all[(index + direction + all.count) % all.count]
    }

    static func after(_ element: ChatUsageElement) -> ChatUsageElement { step(element, 1) }
}

// MARK: - Figure

/// One heatmap or chart. A heatmap is a grid of tiles shaded by their share
/// of the busiest one; a chart is a row of bars, each stacked by provider in
/// that provider's accent.
struct ChatUsageFigure: View {
    var series: ChatUsageSeries
    var accents: ChatUsageAccents
    private typealias Semantic = HubTheme.Semantic

    var body: some View {
        GeometryReader { proxy in
            switch series.element {
            case .heatmapYear: yearHeatmap(size: proxy.size)
            case .heatmapQuarter: quarterHeatmap(size: proxy.size)
            case .chartYear, .chartQuarter: chart(size: proxy.size)
            }
        }
    }

    /// The year as a calendar: a column a week, a row a weekday, as GitHub
    /// and Limit Counter draw it. The first column is padded so the oldest
    /// day lands on its weekday.
    private func yearHeatmap(size: CGSize) -> some View {
        let gap: CGFloat = 2
        let columns = 53
        let side = min((size.width - CGFloat(columns - 1) * gap) / CGFloat(columns), (size.height - 6 * gap) / 7)
        // Sunday is the first row, the calendar's own first weekday.
        let lead = series.startsAt.map { Calendar(identifier: .gregorian).component(.weekday, from: $0) - 1 } ?? 0
        let weeks = min(columns, Int(ceil(Double(lead + series.values.count) / 7)))
        return HStack(alignment: .top, spacing: gap) {
            ForEach(0..<weeks, id: \.self) { week in
                VStack(spacing: gap) {
                    ForEach(0..<7, id: \.self) { day in
                        let index = week * 7 + day - lead
                        if index >= 0 && index < series.values.count {
                            tile(series.values[index], side: side)
                        } else {
                            Color.clear.frame(width: side, height: side)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The last 90 days by two hours: a row a day, a tile a two-hour slot,
    /// the newest day at the bottom.
    private func quarterHeatmap(size: CGSize) -> some View {
        let gap: CGFloat = 1
        let columns = 12
        let rows = 90
        let side = min((size.width - CGFloat(columns - 1) * gap) / CGFloat(columns),
                       (size.height - CGFloat(rows - 1) * gap) / CGFloat(rows))
        let values = Array(series.values.suffix(rows * columns))
        return VStack(alignment: .leading, spacing: gap) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: gap) {
                    ForEach(0..<columns, id: \.self) { column in
                        let index = row * columns + column
                        if index < values.count {
                            tile(values[index], side: side)
                        } else {
                            Color.clear.frame(width: side, height: side)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tile(_ value: Double, side: CGFloat) -> some View {
        // Four steps of one ink, as a contribution graph shades its days.
        let opacity: Double = value <= 0 ? 0 : series.peak <= 0 ? 0 : min(0.25 + 0.75 * value / series.peak, 1)
        return RoundedRectangle(cornerRadius: 1.5, style: .continuous)
            .fill(value <= 0 ? Semantic.raisedSurface : Semantic.ink.opacity(opacity))
            .frame(width: side, height: side)
    }

    /// A bar a week or a day, stacked by provider; an empty day is a hairline
    /// so the rhythm of the days stays visible.
    private func chart(size: CGSize) -> some View {
        let gap: CGFloat = 1
        let count = max(series.values.count, 1)
        let width = max((size.width - CGFloat(count - 1) * gap) / CGFloat(count), 1)
        let peak = series.peak
        return HStack(alignment: .bottom, spacing: gap) {
            ForEach(Array(series.values.enumerated()), id: \.offset) { index, value in
                let height = peak <= 0 || value <= 0 ? 0 : max(size.height * value / peak, 1.5)
                if value <= 0 {
                    Rectangle().fill(Semantic.hairline).frame(width: width, height: 1)
                } else if series.stacks.indices.contains(index), !series.stacks[index].isEmpty {
                    VStack(spacing: 0) {
                        ForEach(series.stacks[index]) { slice in
                            Rectangle().fill(accents.color(for: slice.provider))
                                .frame(width: width, height: max(height * slice.tokens / value, 0.5))
                        }
                    }
                    .frame(height: height, alignment: .bottom)
                } else {
                    Rectangle().fill(Semantic.ink.opacity(0.7)).frame(width: width, height: height)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(series.element.title + ", peak " + chatUsageCount(peak) + " tokens")
    }
}
