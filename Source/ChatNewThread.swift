import SwiftUI

// The New Thread room: what a pane shows between its header and its composer
// until the first prompt starts the thread. The composer sits in the middle of
// the pane with the repository's name above it, the way other agent desks do,
// and a row of cycling usage elements rests at the foot. The first send moves
// the composer to the bottom of the pane, where it stays for the thread.
//
// Nothing here keeps a provider colour table. A provider the Chat knows by
// route gives its accent; one it does not takes a stable hue of its own, so a
// mark in the usage strip matches the same provider's mark wherever both draw.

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
/// is a menu over the saved folders and the folder picker. A Team lists its
/// members. The composer's model picker already names a solo model.
struct ChatNewThreadWelcome: View {
    @ObservedObject var model: ChatModel
    /// Lanes lists the members itself, under the composer.
    var roster = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let workspace = model.newThreadWorkspace
        VStack(spacing: 10) {
            TimelineView(.everyMinute) { context in
                let initial = Self.greeting(at: context.date)
                let greeting = workspace == "providerhub:no-folder" ? initial.replacingOccurrences(of: " Let’s work in", with: "") : initial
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
            if roster, let team = model.team, team.enabled, !team.members.isEmpty {
                ChatNewThreadProviderRow(members: team.members, routes: model.models)
                    .font(HubTheme.Typography.detail).foregroundStyle(Semantic.secondaryInk)
            }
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
        ChatFolderList(current: model.selected?.workspaceSelection ?? workspace, folders: model.pickerFolders,
                       projects: model.namedProjects, createProject: model.createProject, choose: model.chooseFolder, select: model.setFolder) {
            HStack(spacing: 6) {
                Text(workspace == "providerhub:no-folder" ? "Start from scratch" : workspaceName(workspace))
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
        .disabled(!model.connected || model.busy || model.branchBusy)
        .accessibilityLabel("Workspace: " + workspaceName(workspace))
        .help(chatNewThreadShortPath(workspace) + " — choose the folder tools work in")
    }

    private func workspaceName(_ path: String) -> String {
        if let project = model.project(model.selected?.projectID) { return project.name }
        if path == "providerhub:no-folder" { return "No Folder" }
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

/// The provider accents and presentations the usage elements share with the
/// rest of the Hub: active Chat routes first, then the Hub's provider
/// definitions and bundled branding catalogue so historical providers without
/// an active route still show their own icons, and a stable hue otherwise.
struct ChatUsageAccents {
    var byProvider: [String: Color] = [:]
    var presentationsByProvider: [String: ProviderPresentation] = [:]

    private static let aliases: [String: String] = [
        "openai": "codex",
        "qwen": "qwen-token-plan",
        "alibaba": "qwen-token-plan",
        "anthropic": "claude",
        "google": "gemini",
        "vibe": "mistral",
        "xai": "grok",
        "moonshot": "kimi",
        "kimi-code": "kimi",
        "xiaomi": "mimo",
    ]

    private struct BundledBranding: Decodable {
        struct Entry: Decodable {
            var displayProvider: String
            var hueKey: String
            var shortCode: String
            var logo: BrandLogo?
        }
        var fallbackHueKey: String?
        var accents: [String: String]
        var accentAliases: [String: String]?
        var providers: [String: Entry]

        func resolveAccent(_ hueKey: String) -> String {
            var current = hueKey
            var seen: Set<String> = []
            while let next = accentAliases?[current], seen.insert(current).inserted {
                current = next
            }
            if let hex = accents[current] { return hex }
            if let fallback = fallbackHueKey, let hex = accents[fallback] { return hex }
            return "#986781"
        }

        func presentations() -> [String: ProviderPresentation] {
            var result: [String: ProviderPresentation] = [:]
            for (id, entry) in providers {
                let key = id.lowercased()
                result[key] = ProviderPresentation(
                    runtimeProvider: key,
                    displayProvider: entry.displayProvider,
                    hueKey: entry.hueKey,
                    accent: resolveAccent(entry.hueKey),
                    shortCode: entry.shortCode,
                    modelLabel: nil,
                    logo: entry.logo
                )
            }
            return result
        }
    }

    /// Bundled defaults read once per launch so providers that are currently
    /// disabled in Chat still render with their own logo and accent.
    static let bundledPresentations: [String: ProviderPresentation] = {
        guard let url = Bundle.main.resourceURL?
            .appendingPathComponent("worker")
            .appendingPathComponent("provider_branding.json") else { return [:] }
        return loadBundledPresentations(from: url)
    }()

    static func loadBundledPresentations(from url: URL) -> [String: ProviderPresentation] {
        guard let data = try? Data(contentsOf: url),
              let catalogue = try? JSONDecoder().decode(BundledBranding.self, from: data) else { return [:] }
        return catalogue.presentations()
    }

    init(routes: [ChatRoute], presentations: [ProviderPresentation] = [], bundled: [String: ProviderPresentation] = Self.bundledPresentations) {
        var resolved = bundled
        var colours: [String: Color] = [:]
        for (key, presentation) in bundled {
            colours[key] = presentation.color
        }
        for presentation in presentations {
            let key = presentation.runtimeProvider.lowercased()
            guard !key.isEmpty else { continue }
            resolved[key] = presentation
            colours[key] = presentation.color
        }
        for route in routes {
            let key = route.connectionID.lowercased()
            guard !key.isEmpty else { continue }
            colours[key] = route.connectionAccent
            if let connection = route.connectionPresentation {
                resolved[key] = connection
            } else if let presentation = route.presentation,
                      presentation.runtimeProvider.isEmpty || presentation.runtimeProvider.lowercased() == key || resolved[key] == nil {
                resolved[key] = presentation
            }
            if let presentation = route.presentation {
                let brandKey = presentation.runtimeProvider.lowercased()
                if !brandKey.isEmpty {
                    if resolved[brandKey] == nil { resolved[brandKey] = presentation }
                    if colours[brandKey] == nil { colours[brandKey] = presentation.color }
                }
            }
        }
        byProvider = colours
        presentationsByProvider = resolved
    }

    func presentation(for provider: String) -> ProviderPresentation? {
        let key = provider.lowercased()
        if let direct = presentationsByProvider[key] {
            if direct.logo != nil { return direct }
            if let alias = Self.aliases[key], let aliased = presentationsByProvider[alias], aliased.logo != nil {
                var merged = direct
                merged.logo = aliased.logo
                return merged
            }
            return direct
        }
        if let alias = Self.aliases[key], let aliased = presentationsByProvider[alias] {
            return aliased
        }
        return nil
    }

    func displayName(for provider: String) -> String {
        let key = provider.lowercased()
        if let direct = presentationsByProvider[key]?.displayProvider, !direct.isEmpty {
            return direct
        }
        switch key {
        case "openai": return "OpenAI"
        case "codex": return "Codex"
        case "claude", "anthropic": return "Claude"
        case "antigravity": return "AntiGravity"
        case "gemini", "google": return "Gemini"
        case "mistral", "vibe": return "Mistral"
        case "kimi", "moonshot", "kimi-code": return "Kimi"
        case "grok", "xai": return "Grok"
        case "ollama": return "Ollama"
        case "minimax": return "MiniMax"
        case "deepseek": return "DeepSeek"
        case "cerebras": return "Cerebras"
        case "openrouter": return "OpenRouter"
        case "qwen", "qwen-token-plan": return "Qwen"
        case "mimo", "xiaomi": return "MiMo"
        case "muse": return "Muse"
        case "devin": return "Devin"
        case "devin-cli": return "Devin CLI"
        case "cursor": return "Cursor"
        case "taskwraith": return "TaskWraith"
        default: return provider.prefix(1).uppercased() + provider.dropFirst()
        }
    }

    func monogram(for provider: String) -> String {
        let key = provider.lowercased()
        if let short = presentation(for: key)?.shortCode, !short.isEmpty { return short }
        let name = displayName(for: provider)
        let parts = name.split { !$0.isLetter && !$0.isNumber }
        if parts.count >= 2 {
            return parts.prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined()
        }
        let uppers = name.filter(\.isUppercase)
        if uppers.count >= 2 { return String(uppers.prefix(2)) }
        let letters = name.filter { $0.isLetter || $0.isNumber }
        return String(letters.prefix(2)).uppercased()
    }

    func color(for provider: String) -> Color {
        let key = provider.lowercased()
        if let known = byProvider[key] { return known }
        if let presentation = presentationsByProvider[key] { return presentation.color }
        if let alias = Self.aliases[key] {
            if let known = byProvider[alias] { return known }
            if let presentation = presentationsByProvider[alias] { return presentation.color }
        }
        // A stable hue from the id's characters, so a provider keeps its
        // colour from one launch to the next.
        var hash: UInt64 = 5_381
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 33 }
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
    /// Every provider contributing to the filtered figure, largest share first.
    var providers: [ChatUsageSlice]
    /// Every provider available to filter in this figure, largest share first.
    /// Keeps an active filtered provider visible even if this window has none.
    var availableProviders: [ChatUsageSlice]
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

    private static func buckets(_ element: ChatUsageElement, snapshot: HubModelUsageSnapshot) -> [HubModelUsageBucket] {
        switch element {
        case .heatmapYear: snapshot.days
        case .heatmapQuarter: snapshot.twoHours
        case .chartYear: snapshot.weeks
        case .chartQuarter: snapshot.last90Days
        }
    }

    /// The collapsed line can skip sorting and stacking every provider.
    static func periodTokens(_ element: ChatUsageElement, snapshot: HubModelUsageSnapshot, filter: ChatUsageFilter) -> Double {
        buckets(element, snapshot: snapshot).reduce(0) { $0 + filter.tokens(in: $1) }
    }

    /// The series for `element` from a snapshot's buckets, which run oldest
    /// first with today last.
    static func make(_ element: ChatUsageElement, snapshot: HubModelUsageSnapshot, filter: ChatUsageFilter, now: Date) -> ChatUsageSeries {
        let buckets = buckets(element, snapshot: snapshot)
        // Every figure keeps each bucket's providers, largest first, so a
        // tile takes its dominant provider's colour and a bar stacks them.
        let stacks = buckets.map { chatUsageSlices($0).filter { filter.providerID == nil || $0.provider == filter.providerID } }
        let values = buckets.map { filter.tokens(in: $0) }
        var totalsByProvider: [String: Double] = [:]
        for bucket in buckets {
            for (provider, tokens) in bucket.tokensByProvider where tokens > 0 {
                totalsByProvider[provider, default: 0] += tokens
            }
        }
        var available = totalsByProvider.map { ChatUsageSlice(provider: $0.key, tokens: $0.value) }
        available.sort { $0.tokens == $1.tokens ? $0.provider < $1.provider : $0.tokens > $1.tokens }
        if let active = filter.providerID, !active.isEmpty, !available.contains(where: { $0.provider == active }) {
            available.append(ChatUsageSlice(provider: active, tokens: 0))
        }
        let filteredProviders = filter.providerID.map { id in
            available.filter { $0.provider == id && $0.tokens > 0 }
        } ?? available
        let todayStart = floor(now.timeIntervalSince1970 / day) * day
        // Today and the six days before it make the week; today and the
        // twenty-nine before it, the month. Both end on today's bucket.
        let weekStart = todayStart - 6 * day
        let monthStart = todayStart - 29 * day
        func tokens(since start: TimeInterval) -> Double {
            snapshot.days.filter { $0.start.timeIntervalSince1970 >= start }.reduce(0) { $0 + filter.tokens(in: $1) }
        }
        return ChatUsageSeries(element: element, values: values, stacks: stacks,
                               providers: filteredProviders, availableProviders: available,
                               today: snapshot.days.last.map { filter.tokens(in: $0) } ?? 0,
                               week: tokens(since: weekStart), month: tokens(since: monthStart),
                               startsAt: buckets.first?.start)
    }
}

// MARK: - Usage strip

/// The usage elements at the foot of the New Thread room, on TaskWraith's
/// pattern: one figure at a time that steps through the four on its own and
/// by hand, a header of window totals, and standalone clickable provider
/// icons that narrow every figure to one provider.
struct ChatUsageStrip: View {
    @ObservedObject var store: HubModelUsageStore
    var routes: [ChatRoute]
    /// Provider presentations from the Hub's provider definitions, so providers
    /// with usage history but no active Chat route still show their own icons.
    var presentations: [ProviderPresentation] = []
    /// The element showing and the provider filter. The room keeps them, so
    /// a new thread reopens where the last one left off.
    @Binding var element: ChatUsageElement
    @Binding var filter: ChatUsageFilter
    @AppStorage("chatUsageExpanded") private var expanded = false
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
        let accents = ChatUsageAccents(routes: routes, presentations: presentations)
        if expanded {
            let series = ChatUsageSeries.make(element, snapshot: store.snapshot, filter: filter, now: now)
            figures(series, accents: accents)
                .onDisappear { hovering = false }
        } else {
            let title = filter.providerID.map { accents.displayName(for: $0) + " usage" } ?? "Model usage"
            let total = ChatUsageSeries.periodTokens(element, snapshot: store.snapshot, filter: filter)
            Button {
                now = Date()
                expanded = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    Text(title).font(HubTheme.Typography.detail).lineLimit(1)
                    Text("\(chatUsageCount(total)) tokens · \(element.periodDays)D")
                        .font(HubTheme.Typography.detail).lineLimit(1).fixedSize()
                }
                .foregroundStyle(Semantic.secondaryInk)
                .frame(minHeight: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(chatUsageCount(total)) tokens over \(element.periodDays) days")
            .accessibilityHint("Show usage charts and filters")
            .help("Show usage charts and filters")
        }
    }

    private func figures(_ series: ChatUsageSeries, accents: ChatUsageAccents) -> some View {
        // No container or capsule chips: the figure and its controls sit
        // standalone on the reading column beneath the composer.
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
                HStack(alignment: .top, spacing: 8) {
                    if !series.availableProviders.isEmpty {
                        ChatUsageProviderLayout(spacing: 4, lineSpacing: 4) {
                            ForEach(series.availableProviders) { slice in
                                ChatUsageProviderButton(
                                    slice: slice,
                                    accents: accents,
                                    selected: filter.providerID == slice.provider,
                                    dimmed: filter.providerID != nil && filter.providerID != slice.provider
                                ) {
                                    // Clicking the chosen icon again returns to every provider.
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                                        filter = filter.providerID == slice.provider ? .all : .provider(slice.provider)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Spacer(minLength: 0)
                    }
                    activeCount(series)
                }
                sweepingFigure(series, accents: accents)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    usageTitle(element.title)
                    Spacer(minLength: 4)
                    periodTotal(series)
                    Menu {
                        Button { filter = .all } label: {
                            if filter == .all { Label("All providers", systemImage: "checkmark") }
                            else { Text("All providers") }
                        }
                        ForEach(series.availableProviders) { slice in
                            let name = accents.displayName(for: slice.provider)
                            Button { filter = .provider(slice.provider) } label: {
                                if filter.providerID == slice.provider { Label(name, systemImage: "checkmark") }
                                else { Text(name) }
                            }
                        }
                    } label: {
                        if let active = filter.providerID {
                            ChatUsageProviderMark(providerID: active, accents: accents, size: 13)
                        } else {
                            Image(systemName: "line.3.horizontal.decrease.circle")
                        }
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
        Button { expanded = false } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                Text(text).font(HubTheme.Typography.rowTitle).lineLimit(1)
            }
            .foregroundStyle(Semantic.ink).frame(minHeight: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Hide usage charts and filters")
        .accessibilityHint("Hide usage charts and filters")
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

    private func activeCount(_ series: ChatUsageSeries) -> some View {
        let count = series.activeDays
        return Text("\(count) active \(element.unit(count))")
            .font(HubTheme.Typography.detail)
            .foregroundStyle(Semantic.secondaryInk)
            .lineLimit(1)
            .fixedSize()
            .frame(height: 22, alignment: .center)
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
        ChatUsageFigureLayout(compact: compact) {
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

}

/// A standalone provider mark for the usage filter row: the provider's logo
/// when known, or a crisp accent monogram when no logo asset is registered.
private struct ChatUsageProviderMark: View {
    var providerID: String
    var accents: ChatUsageAccents
    var size: CGFloat = 16

    var body: some View {
        if let presentation = accents.presentation(for: providerID), presentation.logo != nil {
            ChatProviderIcon(presentation: presentation, size: size)
        } else {
            let monogram = accents.monogram(for: providerID)
            Text(monogram)
                .font(.system(size: monogram.count <= 2 ? size * 0.62 : size * 0.5, weight: .bold, design: .rounded))
                .foregroundStyle(accents.color(for: providerID))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(minWidth: size)
                .frame(height: size)
        }
    }
}

/// One clickable, containerless provider icon in the usage filter row.
private struct ChatUsageProviderButton: View {
    var slice: ChatUsageSlice
    var accents: ChatUsageAccents
    var selected: Bool
    var dimmed: Bool
    var action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    private var accent: Color { accents.color(for: slice.provider) }
    private var displayName: String { accents.displayName(for: slice.provider) }

    private var iconOpacity: Double {
        if selected { return 1 }
        if dimmed { return hovering ? 0.85 : 0.34 }
        return hovering ? 1 : 0.9
    }

    private var iconSaturation: Double {
        if selected || !dimmed { return 1 }
        return hovering ? 0.9 : 0.25
    }

    private var tooltip: String {
        let count = slice.tokens > 0 ? " · \(chatUsageCount(slice.tokens))" : ""
        let suffix = selected ? " — click to show all providers" : " — filter usage"
        return displayName + count + suffix
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                ChatUsageProviderMark(providerID: slice.provider, accents: accents, size: 16)
                    .opacity(iconOpacity)
                    .saturation(iconSaturation)
                    .scaleEffect(hovering && !reduceMotion ? 1.12 : 1)
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(accent)
                    .frame(width: 10, height: 2)
                    .opacity(selected ? 1 : 0)
            }
            .frame(minWidth: 22, minHeight: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
        .help(tooltip)
        .accessibilityLabel("Usage for " + displayName)
        .accessibilityValue(slice.tokens > 0 ? chatUsageCount(slice.tokens) + " tokens" : "No usage")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Wrap standalone provider filter icons onto extra rows when a narrow pane
/// cannot fit every provider on one line, so no provider is ever truncated.
private struct ChatUsageProviderLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil }
        let items = frames(for: subviews, width: width)
        let maxWidth = items.map(\.maxX).max() ?? 0
        let maxHeight = items.map(\.maxY).max() ?? 0
        return CGSize(width: width ?? maxWidth, height: maxHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let items = frames(for: subviews, width: bounds.width)
        for (view, frame) in zip(subviews, items) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(for subviews: Subviews, width: CGFloat?) -> [CGRect] {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            if let width, x > 0, x + size.width > width + 0.5 {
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
    func unit(_ count: Int) -> String {
        switch self {
        case .heatmapYear, .chartQuarter: count == 1 ? "day" : "days"
        case .heatmapQuarter: count == 1 ? "slot" : "slots"
        case .chartYear: count == 1 ? "week" : "weeks"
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

    /// Keep the tiles square where possible and distribute the remaining
    /// vertical space between rows so both maps reach the chart baseline.
    func rowSpacing(in size: CGSize) -> CGFloat {
        max(0, (size.height - header - CGFloat(rows) * cellSize(in: size).height) / CGFloat(rows - 1))
    }

    func cellSize(in size: CGSize) -> CGSize {
        let width = cellWidth(at: size.width)
        let height = (size.height - header - CGFloat(rows - 1) * spacing(at: size.width)) / CGFloat(rows)
        return CGSize(width: width, height: max(0, min(width, height)))
    }
}

/// Every rotation occupies the same plot. Size it for the taller heatmap so
/// the composer and the baseline stay put as a chart sweeps into view.
private struct ChatUsageFigureLayout: Layout {
    var compact: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        let height = compact ? 38 : max(112, ChatUsageHeatmapGrid.year.height(at: width), ChatUsageHeatmapGrid.quarter.height(at: width))
        return CGSize(width: width, height: height)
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
                    VStack(spacing: grid.rowSpacing(in: size)) {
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
                VStack(spacing: grid.rowSpacing(in: size)) {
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
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(series.element.title + ", peak " + chatUsageCount(peak) + " tokens")
    }
}
