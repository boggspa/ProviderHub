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
        VStack(spacing: 10) {
            TimelineView(.everyMinute) { context in
                let greeting = Self.greeting(at: context.date)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        Text(greeting).font(.system(size: 20, weight: .medium)).fixedSize()
                        workspacePicker(workspace, size: 23).fixedSize()
                    }
                    HStack(spacing: 2) {
                        Text(greeting).font(.system(size: 13, weight: .medium)).lineLimit(1).fixedSize()
                        workspacePicker(workspace, size: 17)
                    }
                }
                .foregroundStyle(Semantic.ink)
            }
            Group {
                if let team = model.team, team.enabled, !team.members.isEmpty {
                    ChatNewThreadProviderRow(members: team.members, routes: model.models)
                } else if let route = model.selectedRoute ?? model.models.first {
                    HStack(spacing: 7) {
                        ChatProviderIcon(presentation: route.presentation, size: 13)
                        Text(route.label).lineLimit(1)
                    }
                }
            }
            .font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
        }
        .padding(.horizontal, 20).padding(.bottom, 18)
        .frame(maxWidth: 560)
    }

    static func greeting(at date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        switch calendar.component(.hour, from: date) {
        case 5..<12: "Good morning. Let’s work in"
        case 12..<17: "Good afternoon. Let’s work in"
        case 17..<22: "Good evening. Let’s work in"
        default: "Working late? Let’s work in"
        }
    }

    private func workspacePicker(_ workspace: String, size: CGFloat) -> some View {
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
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(hovering ? Semantic.secondaryInk : Semantic.ink)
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
    }

    private func workspaceName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? chatNewThreadShortPath(path) : name
    }
}

/// The welcome lists each Team model by name through five members.
private struct ChatNewThreadProviderRow: View {
    let members: [ChatTeamMember]
    let routes: [ChatRoute]

    var body: some View {
        ChatNewThreadProviderLayout() {
            ForEach(members) { member in
                let route = routes.first { $0.id == member.choice }
                    ?? routes.first { $0.route == member.route && $0.account == member.account }
                HStack(spacing: 5) {
                    ChatProviderIcon(presentation: route?.presentation, size: 16)
                    if members.count <= 5 {
                        Text(member.label).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .help(member.label)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(member.label)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Team")
    }
}

/// Keep each provider mark beside its model name when the roster wraps.
private struct ChatNewThreadProviderLayout: Layout {
    private let spacing: CGFloat = 12
    private let lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let items = frames(for: subviews, width: width)
        return CGSize(width: width ?? items.map(\.maxX).max() ?? 0, height: items.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let items = frames(for: subviews, width: bounds.width)
        let rowWidths = Dictionary(grouping: items, by: \.minY).mapValues { $0.map(\.maxX).max() ?? 0 }
        for (view, frame) in zip(subviews, items) {
            let offset = (bounds.width - (rowWidths[frame.minY] ?? 0)) / 2
            view.place(at: CGPoint(x: bounds.minX + offset + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(for subviews: Subviews, width: CGFloat?) -> [CGRect] {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if let width, x > 0, x + size.width > width {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            let frame = CGRect(x: x, y: y, width: size.width, height: size.height)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            return frame
        }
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
    var periodDays: Int {
        switch self {
        case .heatmapYear, .chartYear: 365
        case .heatmapQuarter, .chartQuarter: 90
        }
    }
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
    var periodReadout: String { "\(chatUsageCount(total)) \(element.periodDays)D" }
    /// The tiles or bars that carry any usage, for the figure's header.
    var activeDays: Int { values.reduce(0) { $0 + ($1 > 0 ? 1 : 0) } }

    static let day: TimeInterval = 86_400

    /// The series for `element` from a snapshot's buckets, which run oldest
    /// first with today last.
    static func make(_ element: ChatUsageElement, snapshot: HubModelUsageSnapshot, filter: ChatUsageFilter, now: Date) -> ChatUsageSeries {
        let buckets: [HubModelUsageBucket]
        switch element {
        case .heatmapYear: buckets = snapshot.days
        case .heatmapQuarter: buckets = snapshot.twoHours
        case .chartYear: buckets = snapshot.weeks
        case .chartQuarter: buckets = snapshot.last90Days
        }
        // Every figure keeps each bucket's providers, largest first, so a
        // tile takes its dominant provider's colour and a bar stacks them.
        let stacks = buckets.map { chatUsageSlices($0).filter { filter.providerID == nil || $0.provider == filter.providerID } }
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
    /// Which way the last step went: 1 forward (the figure leaves to the
    /// left and the next sweeps in from the right), -1 back (the reverse).
    @State private var travel = 1

    /// How long each element shows before the next: three minutes, so a
    /// figure stays long enough to read rather than flickering past.
    static let cycle: TimeInterval = 180
    /// The gentle sweep one figure leaves by and the next arrives on.
    static let sweep: Animation = .easeInOut(duration: 0.7)
    /// The newest `now` a redraw used, so the header's day boundaries hold
    /// still between redraws within a session.
    @State private var now = Date()

    var body: some View {
        let series = ChatUsageSeries.make(element, snapshot: store.snapshot, filter: filter, now: now)
        let accents = ChatUsageAccents(routes: routes)
        // No container: the figure is a satellite of the composer, on the
        // reading column beneath it, with its heading and chips above.
        ViewThatFits(in: .vertical) {
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    usageHeader(element.title, series: series)
                    usageHeader(element.shortTitle, series: series)
                    HStack(spacing: 6) {
                        usageTitle(element.title)
                        Spacer(minLength: 4)
                        periodTotal(series)
                        stepButtons
                    }
                }
                HStack(spacing: 6) {
                    ForEach(series.providers.prefix(6)) { slice in
                        providerChip(slice, accent: accents.color(for: slice.provider))
                    }
                    if series.providers.count > 6 {
                        Text("+\(series.providers.count - 6)").font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
                    }
                    Spacer(minLength: 8)
                    Text("\(series.activeDays) active \(element.unit)")
                        .font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
                        .padding(.horizontal, 8).frame(height: 20)
                        .background(Capsule().fill(Semantic.selection))
                        .lineLimit(1)
                }
                sweepingFigure(series, accents: accents)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    usageTitle(element.title)
                    Spacer(minLength: 4)
                    periodTotal(series)
                    Menu {
                        Button("All providers") { filter = .all }
                        ForEach(series.providers) { slice in
                            Button(slice.provider) { filter = .provider(slice.provider) }
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .fixedSize().accessibilityLabel("Usage provider filter")
                    stepButtons
                }
                sweepingFigure(series, accents: accents, compact: true)
            }
        }
        .frame(maxWidth: .infinity)
        .onHover { hovering = $0 }
        .task(id: cycleToken) {
            // A tick every `cycle` seconds; a step or a hover restarts it.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.cycle))
                guard !Task.isCancelled, !hovering else { continue }
                now = Date()
                advance(1)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model usage: " + element.title)
    }

    private func usageTitle(_ text: String) -> some View {
        Text(text).font(HubTheme.Typography.rowTitle).foregroundStyle(Semantic.ink).lineLimit(1)
    }

    private func usageHeader(_ title: String, series: ChatUsageSeries) -> some View {
        HStack(spacing: 8) {
            usageTitle(title).fixedSize()
            Spacer(minLength: 8)
            totals(series).fixedSize()
            stepButtons
        }
    }

    /// The active figure’s total and the shorter windows, filtered together.
    private func totals(_ series: ChatUsageSeries) -> some View {
        HStack(spacing: 10) {
            Text(chatUsageCount(series.today) + " today")
            Text(chatUsageCount(series.week) + " 7D")
            Text(chatUsageCount(series.month) + " 30D")
            periodTotal(series)
        }
        .font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private func periodTotal(_ series: ChatUsageSeries) -> some View {
        Text(series.periodReadout)
            .font(HubTheme.Typography.detail).foregroundStyle(Semantic.ink)
            .lineLimit(1).fixedSize()
            .accessibilityLabel("\(chatUsageCount(series.total)) tokens over \(series.element.periodDays) days")
    }

    private var stepButtons: some View {
        HStack(spacing: 0) {
            stepButton("chevron.left", "Previous usage element", -1)
            stepButton("chevron.right", "Next usage element", 1)
        }
    }

    private func stepButton(_ glyph: String, _ label: String, _ direction: Int) -> some View {
        Button { advance(direction); cycleToken += 1 } label: {
            Image(systemName: glyph).font(.system(size: 9, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).help(label)
    }

    /// Steps `direction` elements along under the sweep. The direction lands
    /// in its own update first, so the outgoing figure already carries the
    /// edge it should leave by when the element changes under the animation.
    private func advance(_ direction: Int) {
        travel = direction < 0 ? -1 : 1
        DispatchQueue.main.async {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : Self.sweep) {
                element = ChatUsageElement.step(element, direction)
            }
        }
    }

    /// The figure inside a clipped frame of its own, keyed by element, so a
    /// step sweeps the old figure out past the edge, where it is removed and
    /// stops drawing, while the next sweeps in from the other side.
    private func sweepingFigure(_ series: ChatUsageSeries, accents: ChatUsageAccents, compact: Bool = false) -> some View {
        ChatUsageFigureLayout(element: series.element, compact: compact) {
            ZStack {
                ChatUsageFigure(series: series, accents: accents)
                    .id(series.element)
                    .transition(sweepTransition)
            }
        }
        .clipped()
    }

    /// Forward: in from the right, out to the left. Back: the reverse. With
    /// Reduce Motion the figures cross-fade in place instead.
    private var sweepTransition: AnyTransition {
        if reduceMotion { return .opacity }
        let arriving: Edge = travel < 0 ? .leading : .trailing
        let leaving: Edge = travel < 0 ? .trailing : .leading
        return .asymmetric(insertion: .move(edge: arriving).combined(with: .opacity),
                           removal: .move(edge: leaving).combined(with: .opacity))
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

extension ChatUsageElement {
    /// What one tile or bar counts, for the header's active count.
    var unit: String {
        switch self {
        case .heatmapYear: "days"
        case .heatmapQuarter: "slots"
        case .chartYear: "weeks"
        case .chartQuarter: "days"
        }
    }
}

private struct ChatUsageHeatmapGrid {
    static let yearMonthHeight: CGFloat = 11
    static let yearMonthGap: CGFloat = 4
    static let year = Self(columns: 53, rows: 7, gap: 2, header: yearMonthHeight + yearMonthGap)
    static let quarter = Self(columns: 90, rows: 12, gap: 1.5, header: 0)

    var columns: Int
    var rows: Int
    var gap: CGFloat
    var header: CGFloat

    func spacing(at width: CGFloat) -> CGFloat {
        min(gap, width / (2 * CGFloat(columns)))
    }

    func cellWidth(at width: CGFloat) -> CGFloat {
        (width - CGFloat(columns - 1) * spacing(at: width)) / CGFloat(columns)
    }

    func height(at width: CGFloat) -> CGFloat {
        header + CGFloat(rows - 1) * spacing(at: width) + CGFloat(rows) * cellWidth(at: width)
    }

    func cellSize(in size: CGSize) -> CGSize {
        let width = cellWidth(at: size.width)
        let height = (size.height - header - CGFloat(rows - 1) * spacing(at: size.width)) / CGFloat(rows)
        return CGSize(width: width, height: max(0, min(width, height)))
    }
}

/// Give a heatmap enough height to keep its cells square at the column width.
/// The compact strip can compress the cells vertically to fit a short pane.
private struct ChatUsageFigureLayout: Layout {
    var element: ChatUsageElement
    var compact: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        let fittingWidth = width.isFinite ? width : 0
        let height: CGFloat
        if compact {
            height = 38
        } else {
            switch element {
            case .heatmapYear: height = max(112, ChatUsageHeatmapGrid.year.height(at: fittingWidth))
            case .heatmapQuarter: height = max(104, ChatUsageHeatmapGrid.quarter.height(at: fittingWidth))
            case .chartYear, .chartQuarter: height = 60
            }
        }
        return CGSize(width: fittingWidth, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// One heatmap or chart, drawn as TaskWraith draws its External Activity
/// grid: square tiles on a calendar grid, each in the accent of the provider
/// that used most that day and shaded by how busy the day was, with the month
/// names along the top. A chart is a row of bars stacked by provider.
struct ChatUsageFigure: View {
    var series: ChatUsageSeries
    var accents: ChatUsageAccents
    private typealias Semantic = HubTheme.Semantic

    /// The month names, for the year grid's header row.
    private static let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    /// Buckets are bucketed in UTC, so the calendar that places them is too.
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }()

    var body: some View {
        GeometryReader { proxy in
            switch series.element {
            case .heatmapYear: yearHeatmap(size: proxy.size)
            case .heatmapQuarter: quarterHeatmap(size: proxy.size)
            case .chartYear, .chartQuarter: chart(size: proxy.size)
            }
        }
    }

    /// The year as a calendar: a column a week, a row a weekday, Sunday on
    /// top. The first column is padded so the oldest day lands on its
    /// weekday, and the month names sit above the weeks they start.
    private func yearHeatmap(size: CGSize) -> some View {
        let grid = ChatUsageHeatmapGrid.year
        let gap = grid.spacing(at: size.width)
        let cellSize = grid.cellSize(in: size)
        let lead = series.startsAt.map { Self.utc.component(.weekday, from: $0) - 1 } ?? 0
        let labels = monthLabels(weeks: grid.columns, lead: lead)
        return VStack(alignment: .leading, spacing: ChatUsageHeatmapGrid.yearMonthGap) {
            HStack(alignment: .top, spacing: gap) {
                ForEach(0..<grid.columns, id: \.self) { week in
                    Text(labels[week])
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(Semantic.secondaryInk)
                        .lineLimit(1).fixedSize()
                        .frame(width: cellSize.width, height: ChatUsageHeatmapGrid.yearMonthHeight, alignment: .leading)
                }
            }
            HStack(alignment: .top, spacing: gap) {
                ForEach(0..<grid.columns, id: \.self) { week in
                    VStack(spacing: gap) {
                        ForEach(0..<grid.rows, id: \.self) { day in
                            cell(week * grid.rows + day - lead, size: cellSize)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The last 90 days by two hours: a column a day, a row a two-hour slot,
    /// the oldest day on the left and the earliest slot on top.
    private func quarterHeatmap(size: CGSize) -> some View {
        let grid = ChatUsageHeatmapGrid.quarter
        let gap = grid.spacing(at: size.width)
        let cellSize = grid.cellSize(in: size)
        // The newest slot is the last value; a short history starts late.
        let start = series.values.count - grid.columns * grid.rows
        return HStack(alignment: .top, spacing: gap) {
            ForEach(0..<grid.columns, id: \.self) { column in
                VStack(spacing: gap) {
                    ForEach(0..<grid.rows, id: \.self) { row in
                        cell(start + column * grid.rows + row, size: cellSize)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One month name above each week the month starts in, unless the last
    /// name sits within three weeks, so the names never run together.
    private func monthLabels(weeks: Int, lead: Int) -> [String] {
        var labels = Array(repeating: "", count: weeks)
        guard let startsAt = series.startsAt,
              let first = Self.utc.date(byAdding: .day, value: -lead, to: startsAt) else { return labels }
        var lastMonth = 0
        var lastLabelled = -10
        for week in 0..<weeks {
            guard let date = Self.utc.date(byAdding: .day, value: 7 * week, to: first) else { continue }
            let month = Self.utc.component(.month, from: date)
            guard month != lastMonth else { continue }
            lastMonth = month
            if week - lastLabelled >= 3 {
                labels[week] = Self.monthNames[month - 1]
                lastLabelled = week
            }
        }
        return labels
    }

    /// A grid cell for the bucket at `index`, or an empty space past either
    /// end of the history.
    @ViewBuilder
    private func cell(_ index: Int, size: CGSize) -> some View {
        if series.values.indices.contains(index) {
            tile(index, size: size)
        } else {
            Color.clear.frame(width: size.width, height: size.height)
        }
    }

    /// A square in the busiest provider's accent, shaded by its share of the
    /// busiest bucket. An empty day is an outlined square, so the calendar
    /// keeps its shape.
    private func tile(_ index: Int, size: CGSize) -> some View {
        let value = series.values[index]
        let shade = series.peak > 0 ? min(0.28 + 0.72 * value / series.peak, 1) : 0
        let colour = dominantColour(index)
        let shape = RoundedRectangle(cornerRadius: 2.5, style: .continuous)
        return shape
            .fill(value > 0 ? colour.opacity(shade) : Semantic.raisedSurface)
            .overlay(shape.strokeBorder(value > 0 ? Color.clear : Semantic.hairline, lineWidth: 0.5))
            .frame(width: size.width, height: size.height)
    }

    /// The accent of the provider with the most tokens in the bucket.
    private func dominantColour(_ index: Int) -> Color {
        guard series.stacks.indices.contains(index), let top = series.stacks[index].first else {
            return Semantic.ink
        }
        return accents.color(for: top.provider)
    }

    /// A bar a week or a day, stacked by provider; an empty day is a hairline
    /// so the rhythm of the days stays visible.
    private func chart(size: CGSize) -> some View {
        let count = max(series.values.count, 1)
        let gap = min(1, size.width / (2 * CGFloat(count)))
        let width = (size.width - CGFloat(count - 1) * gap) / CGFloat(count)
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
