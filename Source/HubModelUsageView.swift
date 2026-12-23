import AppKit
import SwiftUI

// Model Usage page for Settings: displays Limit Counter and local Provider Hub
// telemetry through HubModelUsageStore. Includes window KPI cards, active plan
// quota meters, an interactive activity heatmap/bar strip with provider filter
// chips, and a grouped provider & model tally table with estimated API-equivalent
// spend.

private typealias UsageSemantic = HubTheme.Semantic

// MARK: - Formatting & aggregation helpers (tested directly)

enum HubModelUsageFormatting {
    static func tokens(_ value: Double, suffix: String = "") -> String {
        guard value.isFinite, value > 0 else { return "—" }
        let formatted: String
        if value >= 1_000_000_000 {
            formatted = String(format: value >= 100_000_000_000 ? "%.1fB" : "%.2fB", value / 1_000_000_000)
        } else if value >= 1_000_000 {
            formatted = String(format: value >= 100_000_000 ? "%.0fM" : "%.1fM", value / 1_000_000)
        } else if value >= 1_000 {
            formatted = String(format: value >= 100_000 ? "%.0fK" : "%.1fK", value / 1_000)
        } else {
            formatted = String(Int(value.rounded()))
        }
        return suffix.isEmpty ? formatted : "\(formatted) \(suffix)"
    }

    static func cost(_ usd: Double?) -> String {
        guard let usd, usd.isFinite, usd > 0 else { return "—" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        let body = formatter.string(from: NSNumber(value: usd)) ?? String(format: "%.2f", usd)
        return "~$" + body
    }

    static func requests(_ count: Int) -> String {
        guard count > 0 else { return "0" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: count)) ?? String(count)
    }

    static func resetLabel(_ date: Date?) -> String {
        guard let date else { return "" }
        let formatter = DateFormatter()
        formatter.dateFormat = "dd/MM HH:mm"
        return "Resets " + formatter.string(from: date)
    }

    static func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM"
        return formatter.string(from: date)
    }

    static func monthLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM"
        return formatter.string(from: date)
    }

    /// Logarithmic tile intensity matching TaskWraith's UsageHeatmap / DailyActivityHeatmap:
    /// `log10(tokens + 1) / log10(peak + 1)` clamped to `[0.18, 1.0]` for active buckets.
    static func logIntensity(tokens: Double, peak: Double) -> Double {
        guard tokens.isFinite, tokens > 0, peak.isFinite, peak > 0 else { return 0 }
        let maxWeight = log10(peak + 1)
        guard maxWeight > 0 else { return 0 }
        let weight = log10(tokens + 1)
        return min(1.0, max(0.18, weight / maxWeight))
    }

    /// Active day count for a bucket sequence under an optional provider filter.
    static func activeBucketCount(_ buckets: [HubModelUsageBucket], provider: String?) -> Int {
        buckets.reduce(0) { count, bucket in
            let tokens: Double
            if let provider {
                tokens = bucket.tokensByProvider[provider] ?? 0
            } else {
                tokens = bucket.tokensByProvider.values.reduce(0, +)
            }
            return count + (tokens > 0 ? 1 : 0)
        }
    }

    /// Total tokens across a bucket sequence under an optional provider filter.
    static func bucketTotal(_ buckets: [HubModelUsageBucket], provider: String?) -> Double {
        buckets.reduce(0) { total, bucket in
            if let provider {
                return total + (bucket.tokensByProvider[provider] ?? 0)
            }
            return total + bucket.tokensByProvider.values.reduce(0, +)
        }
    }
}

struct HubModelUsageProviderGroup: Identifiable {
    let providerID: String
    let displayName: String
    let rows: [HubModelUsageRow]
    let totals: [HubModelUsageWindow: HubModelUsageTotals]
    var id: String { providerID }

    var sortScore: Double {
        let q = totals[.quarter]?.tokens ?? 0
        if q > 0 { return q }
        return totals[.year]?.tokens ?? 0
    }
}

struct HubModelUsageTableData {
    let groups: [HubModelUsageProviderGroup]
    let grandTotals: [HubModelUsageWindow: HubModelUsageTotals]
    let totalRequests90d: Int
    let totalRequests365d: Int
    let unpricedTokens90d: Double

    static func build(
        rows: [HubModelUsageRow],
        filter: String,
        displayName: (String) -> String
    ) -> HubModelUsageTableData {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var byProvider: [String: [HubModelUsageRow]] = [:]
        for row in rows {
            let providerLabel = displayName(row.providerID)
            if !query.isEmpty {
                let matches = row.model.lowercased().contains(query)
                    || row.providerID.lowercased().contains(query)
                    || providerLabel.lowercased().contains(query)
                guard matches else { continue }
            }
            byProvider[row.providerID, default: []].append(row)
        }

        var grand: [HubModelUsageWindow: HubModelUsageTotals] = [:]
        var groups: [HubModelUsageProviderGroup] = []

        for (providerID, providerRows) in byProvider {
            var groupTotals: [HubModelUsageWindow: HubModelUsageTotals] = [:]
            let sortedRows = providerRows.sorted { lhs, rhs in
                let lq = lhs.windows[.quarter]?.tokens ?? 0
                let rq = rhs.windows[.quarter]?.tokens ?? 0
                if lq != rq { return lq > rq }
                let ly = lhs.windows[.year]?.tokens ?? 0
                let ry = rhs.windows[.year]?.tokens ?? 0
                if ly != ry { return ly > ry }
                return lhs.model.localizedCaseInsensitiveCompare(rhs.model) == .orderedAscending
            }
            for row in sortedRows {
                for window in HubModelUsageWindow.allCases {
                    guard let value = row.windows[window], value.tokens > 0 || value.requests > 0 else { continue }
                    accumulate(value, into: &groupTotals[window, default: HubModelUsageTotals()])
                    accumulate(value, into: &grand[window, default: HubModelUsageTotals()])
                }
            }
            groups.append(HubModelUsageProviderGroup(
                providerID: providerID,
                displayName: displayName(providerID),
                rows: sortedRows,
                totals: groupTotals
            ))
        }

        groups.sort { lhs, rhs in
            if lhs.sortScore != rhs.sortScore { return lhs.sortScore > rhs.sortScore }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        return HubModelUsageTableData(
            groups: groups,
            grandTotals: grand,
            totalRequests90d: grand[.quarter]?.requests ?? 0,
            totalRequests365d: grand[.year]?.requests ?? 0,
            unpricedTokens90d: grand[.quarter]?.unpricedTokens ?? 0
        )
    }

    private static func accumulate(_ value: HubModelUsageTotals, into target: inout HubModelUsageTotals) {
        target.tokens += value.tokens
        target.input += value.input
        target.output += value.output
        target.requests += value.requests
        target.unpricedTokens += value.unpricedTokens
        target.inferredTokens += value.inferredTokens
        if let usd = value.estimatedUSD {
            target.estimatedUSD = (target.estimatedUSD ?? 0) + usd
        }
    }
}

enum HubModelUsageActivityMode: String, CaseIterable, Identifiable {
    case heatmap90d = "90d · 2h"
    case bars90d = "90d · Daily"
    case heatmap365d = "365d · Year"
    case bars365d = "365d · Weekly"

    var id: String { rawValue }
}

// MARK: - Provider branding lookup

struct HubModelUsageBranding {
    private let definitions: [String: ProviderDefinition]
    private let routePresentations: [String: ProviderPresentation]

    init(providers: [ProviderDefinition] = [], routes: [ChatRoute] = []) {
        var defs: [String: ProviderDefinition] = [:]
        for def in providers { defs[def.id.lowercased()] = def }
        definitions = defs
        var presentations: [String: ProviderPresentation] = [:]
        for route in routes {
            if let presentation = route.presentation {
                presentations[route.connectionID.lowercased()] = presentation
            }
        }
        routePresentations = presentations
    }

    func presentation(for providerID: String) -> ProviderPresentation? {
        let key = providerID.lowercased()
        if let def = definitions[key] { return def.presentation }
        if let route = routePresentations[key] { return route }
        if key == "openai", let def = definitions["codex"] { return def.presentation }
        return ChatUsageAccents.bundledPresentations[key]
    }

    func displayName(for providerID: String) -> String {
        if let presentation = presentation(for: providerID) {
            return presentation.displayProvider
        }
        switch providerID.lowercased() {
        case "codex": return "Codex"
        case "openai": return "OpenAI"
        case "claude": return "Claude"
        case "antigravity": return "Antigravity"
        case "gemini": return "Gemini"
        case "mistral": return "Mistral"
        case "kimi": return "Kimi"
        case "grok": return "Grok"
        case "ollama": return "Ollama"
        case "minimax": return "MiniMax"
        case "deepseek": return "DeepSeek"
        case "cerebras": return "Cerebras"
        case "openrouter": return "OpenRouter"
        case "qwen-token-plan": return "Qwen"
        case "mimo": return "MiMo"
        case "muse": return "Muse"
        case "devin", "devin-cli": return "Devin"
        case "cursor": return "Cursor"
        default: return providerID.prefix(1).uppercased() + providerID.dropFirst()
        }
    }

    func accent(for providerID: String) -> Color {
        if let presentation = presentation(for: providerID) {
            return presentation.color
        }
        switch providerID.lowercased() {
        case "codex", "openai": return Chroma.codex
        case "claude": return Chroma.claude
        case "antigravity": return Chroma.antigravity
        case "gemini": return Color(red: 0x34 / 255, green: 0x6E / 255, blue: 0xEC / 255)
        case "mistral": return Chroma.vibe
        case "kimi": return Chroma.three
        case "grok": return Color(red: 0.62, green: 0.66, blue: 0.74)
        case "ollama": return Chroma.ok
        case "minimax": return Color(red: 0.92, green: 0.36, blue: 0.48)
        case "deepseek": return Color(red: 0.30, green: 0.49, blue: 0.96)
        case "devin", "devin-cli": return Color(red: 0.24, green: 0.80, blue: 0.72)
        case "muse": return Chroma.two
        default: return Self.stableColor(for: providerID)
        }
    }

    private static func stableColor(for id: String) -> Color {
        var hash: UInt64 = 5381
        for byte in id.utf8 { hash = ((hash << 5) &+ hash) &+ UInt64(byte) }
        let hue = Double(hash % 360) / 360.0
        return Color(hue: hue, saturation: 0.65, brightness: 0.82)
    }
}

/// Limit Counter's meter colours: the provider's own up to 60% used, then a
/// blend into orange by 90% and into red after it.
enum HubPlanSeverity {
    private static let orange = HubTheme.Semantic.mark(Color(red: 0xF5 / 255, green: 0x9E / 255, blue: 0x0B / 255))
    private static let red = HubTheme.Semantic.mark(Color(red: 0xDC / 255, green: 0x26 / 255, blue: 0x26 / 255))

    /// The colour a meter filled to `used` (0...1) ends in.
    static func colour(_ used: Double, _ accent: Color) -> Color { used <= 0.6 ? accent : used <= 0.9 ? orange : red }

    /// Along the filled part, from its start (0) to its end (1).
    static func stops(_ used: Double, _ accent: Color) -> [Gradient.Stop] {
        guard used > 0.6 else { return [.init(color: accent, location: 0), .init(color: accent, location: 1)] }
        let start = [Gradient.Stop(color: accent, location: 0), .init(color: accent, location: 0.6 / used)]
        return start + (used <= 0.9 ? [.init(color: orange, location: 1)] : [.init(color: orange, location: 0.9 / used), .init(color: red, location: 1)])
    }
}

// MARK: - Main Model Usage Settings View

struct HubModelUsageView: View {
    var hubRoot: URL
    var providers: [ProviderDefinition] = []
    var routes: [ChatRoute] = []

    @StateObject private var usage = HubModelUsageStore()
    @State private var refreshNonce = 0
    @State private var activityMode: HubModelUsageActivityMode = .heatmap90d
    @State private var selectedProvider: String? = nil
    @State private var searchText = ""
    @State private var includeYearColumn = false
    @State private var collapsedProviders: Set<String> = []
    @State private var choosingAccounts = false
    @State private var showingCounted = false
    @AppStorage(HubPlanChoices.key) private var chosenAccounts = Data()
    @AppStorage(HubQuotaMeterVisibility.key) private var hiddenQuotaMeters = Data()
    @AppStorage(HubPlanLimits.ringsKey) private var planRings = true

    private var branding: HubModelUsageBranding {
        HubModelUsageBranding(providers: providers, routes: routes)
    }

    private var visibleWindows: [HubModelUsageWindow] {
        includeYearColumn
            ? [.hour, .day, .week, .month, .quarter, .year]
            : [.hour, .day, .week, .month, .quarter]
    }

    private var tableData: HubModelUsageTableData {
        HubModelUsageTableData.build(rows: usage.snapshot.rows, filter: searchText) { id in
            branding.displayName(for: id)
        }
    }

    private var activityProviders: [String] {
        var totals: [String: Double] = [:]
        for bucket in usage.snapshot.days {
            for (provider, tokens) in bucket.tokensByProvider where tokens > 0 {
                totals[provider, default: 0] += tokens
            }
        }
        return totals.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map(\.key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            headerBar

            if usage.snapshot.refreshedAt == nil {
                loadingCard
            } else {
                summaryStrip
                if !usage.snapshot.accounts.isEmpty {
                    limitsCard
                }
                activitySection
                tallyTableCard
                footnote
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .task(id: "\(hubRoot.path)|\(refreshNonce)") {
            await usage.observe(root: hubRoot, limits: true)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Model Usage")
                    .font(HubTheme.Typography.paneTitle)
                    .foregroundStyle(UsageSemantic.ink)
                Text("Tokens and estimated API-equivalent cost · not billed")
                    .font(.system(size: 11.5))
                    .foregroundStyle(UsageSemantic.secondaryInk)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(usage.snapshot.refreshedAt != nil ? Chroma.ok : UsageSemantic.secondaryInk.opacity(0.4))
                        .frame(width: 6, height: 6)
                    Text(usage.snapshot.source)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(UsageSemantic.secondaryInk)
                    if let refreshed = usage.snapshot.refreshedAt {
                        Text("· " + refreshed.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 10.5))
                            .foregroundStyle(UsageSemantic.secondaryInk.opacity(0.75))
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Capsule().fill(UsageSemantic.raisedSurface))
                .overlay(Capsule().strokeBorder(UsageSemantic.hairline, lineWidth: 1))

                Button {
                    refreshNonce += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(UsageSemantic.secondaryInk)
                        .frame(width: 26, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(UsageSemantic.raisedSurface))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(UsageSemantic.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Refresh model usage telemetry")
                .accessibilityLabel("Refresh model usage")
            }
        }
    }

    private var loadingCard: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Reading Limit Counter and local usage logs…")
                .font(.system(size: 12))
                .foregroundStyle(UsageSemantic.secondaryInk)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .hubCard(cornerRadius: HubTheme.Radius.panel)
    }

    // MARK: - Top KPI Strip

    private var summaryStrip: some View {
        let windows: [HubModelUsageWindow] = [.day, .week, .month, .quarter, .year]
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 138), spacing: 10)], spacing: 10) {
            ForEach(windows, id: \.self) { window in
                let totals = tableData.grandTotals[window] ?? HubModelUsageTotals()
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(window.label.uppercased())
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(0.5)
                            .foregroundStyle(UsageSemantic.secondaryInk)
                        Spacer()
                        if totals.requests > 0 {
                            Text(HubModelUsageFormatting.requests(totals.requests) + " req")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(UsageSemantic.secondaryInk.opacity(0.75))
                        }
                    }
                    Text(HubModelUsageFormatting.tokens(totals.tokens))
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                        .foregroundStyle(UsageSemantic.ink)
                        .lineLimit(1)
                    Text(totals.estimatedUSD != nil ? HubModelUsageFormatting.cost(totals.estimatedUSD) : "No priced usage")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(totals.estimatedUSD != nil ? UsageSemantic.secondaryInk : UsageSemantic.secondaryInk.opacity(0.55))
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hubCard(cornerRadius: HubTheme.Radius.metric)
            }
        }
    }

    // MARK: - Plan limits, by account

    private var limitsCard: some View {
        let accounts = usage.snapshot.accounts, choices = HubPlanChoices(data: chosenAccounts)
        let visibility = HubQuotaMeterVisibility(data: hiddenQuotaMeters)
        let shown = accounts.filter { choices.shows($0) && $0.meters.contains(where: visibility.includes) }
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Plan Limits & Quotas")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(UsageSemantic.ink)
                Spacer()
                Toggle("Rings in Sidebar", isOn: $planRings)
                    .toggleStyle(.checkbox).controlSize(.small)
                    .help("Show a ring above Settings for each of these accounts")
                    .onChange(of: planRings) { _, _ in Task { await HubPlanLimits.shared.updateRings() } }
                Button("Choose Accounts…", systemImage: "eye") { choosingAccounts.toggle() }
                    .controlSize(.small)
                    .popover(isPresented: $choosingAccounts, arrowEdge: .bottom) { accountPicker }
            }
            if shown.isEmpty {
                Text("No account's limits are shown.")
                    .font(.system(size: 11.5)).foregroundStyle(UsageSemantic.secondaryInk)
            } else {
                ForEach(shown) { account in accountLimits(account, meters: account.meters.filter(visibility.includes), among: accounts) }
            }
        }
        .padding(14)
        .hubCard(cornerRadius: HubTheme.Radius.panel)
    }

    private func accountLimits(_ account: HubPlanAccount, meters: [HubModelUsageQuota], among accounts: [HubPlanAccount]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                providerBadge(for: account.providerID, size: 15)
                accountName(account, among: accounts)
                Spacer(minLength: 8)
                if let read = account.readAt, Date().timeIntervalSince(read) > 7_200 {
                    Text("Read " + read.formatted(.relative(presentation: .named)))
                        .font(.system(size: 10.5)).foregroundStyle(UsageSemantic.secondaryInk)
                }
            }
            ForEach(meters) { meter in meterRow(meter) }.padding(.leading, 23)
        }
    }

    /// "Claude · Work", its plan, and whether it is the one the hub runs on.
    private func accountName(_ account: HubPlanAccount, among accounts: [HubPlanAccount]) -> some View {
        let provider = branding.displayName(for: account.providerID)
        let several = accounts.filter { $0.providerID == account.providerID && $0.counted == account.counted }.count > 1
        let name = account.name ?? (several ? "Default" : nil)
        return HStack(spacing: 6) {
            Text(name.map { "\(provider) · \($0)" } ?? provider)
                .font(.system(size: 11.5, weight: .medium)).foregroundStyle(UsageSemantic.ink).lineLimit(1)
            if let plan = account.plan {
                Text(plan).font(.system(size: 11)).foregroundStyle(UsageSemantic.secondaryInk).lineLimit(1)
            }
            if several, account.inUse {
                Text("In use")
                    .font(.system(size: 9.5, weight: .medium)).foregroundStyle(UsageSemantic.secondaryInk)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background(Capsule().fill(UsageSemantic.raisedSurface))
                    .help("The login the hub sends \(provider) requests to")
            }
        }
    }

    /// The accounts, ticked when shown, and under each of those its meters.
    private var accountPicker: some View {
        let accounts = usage.snapshot.accounts, own = Set(accounts.filter { !$0.counted }.map(\.providerID))
        // The hub's logins again, as Limit Counter names them.
        let again = accounts.filter { $0.counted && !$0.suggested && own.contains($0.providerID) }
        let rows = accounts.filter { account in !again.contains { $0.id == account.id } }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Accounts to show").font(.headline)
                Spacer()
                Button("Reset") { (chosenAccounts, hiddenQuotaMeters) = (Data(), Data()); accountsChanged() }
                    .disabled(chosenAccounts.isEmpty && hiddenQuotaMeters.isEmpty)
                    .help("Show the logins in use and what only Limit Counter measures")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(rows) { account in accountToggle(account, among: accounts) }
                    if !again.isEmpty {
                        DisclosureGroup("Also in Limit Counter", isExpanded: $showingCounted) {
                            VStack(alignment: .leading, spacing: 9) {
                                ForEach(again) { account in accountToggle(account, among: accounts) }
                            }
                            .padding(.top, 9)
                        }
                        .font(.system(size: 11)).foregroundStyle(UsageSemantic.secondaryInk)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 380)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 340)
        .task {
            // Every login says its plan here, not only the ones that show.
            if await HubModelUsageStore.askPlans?(true) == true { refreshNonce += 1 }
        }
    }

    @ViewBuilder private func accountToggle(_ account: HubPlanAccount, among accounts: [HubPlanAccount]) -> some View {
        let shows = HubPlanChoices(data: chosenAccounts).shows(account)
        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: Binding(get: { shows && !account.meters.isEmpty }, set: { visible in
                var choices = HubPlanChoices(data: chosenAccounts)
                choices.show(visible, account, among: accounts)
                chosenAccounts = choices.data
                accountsChanged()
            })) {
                HStack(spacing: 6) {
                    providerBadge(for: account.providerID, size: 14)
                    accountName(account, among: accounts)
                    if account.meters.isEmpty {
                        Text(account.triedAt == nil ? "Not asked yet" : "No answer").font(.system(size: 11)).foregroundStyle(UsageSemantic.secondaryInk)
                    }
                }
            }
            .disabled(account.meters.isEmpty)
            if shows, account.meters.count > 1 {
                ForEach(account.meters) { meter in
                    Toggle(meter.label, isOn: Binding(get: { HubQuotaMeterVisibility(data: hiddenQuotaMeters).includes(meter) }, set: { visible in
                        var visibility = HubQuotaMeterVisibility(data: hiddenQuotaMeters)
                        visibility.setVisible(visible, for: meter)
                        hiddenQuotaMeters = visibility.data
                        accountsChanged()
                    }))
                    .controlSize(.small).font(.system(size: 11))
                }
                .padding(.leading, 40)
            }
        }
        .toggleStyle(.checkbox)
    }

    private func accountsChanged() { Task { await HubPlanLimits.shared.updateRings() } }

    private func meterRow(_ quota: HubModelUsageQuota) -> some View {
        let accent = branding.accent(for: quota.providerID)
        let used = quota.usedPercent.map { min(max($0, 0), 100) / 100 }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(quota.label)
                    .font(.system(size: 11))
                    .foregroundStyle(UsageSemantic.secondaryInk)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let resets = quota.resetsAt {
                    Text(HubModelUsageFormatting.resetLabel(resets))
                        .font(.system(size: 10.5))
                        .foregroundStyle(UsageSemantic.secondaryInk)
                }
                Text(quotaValueLabel(quota))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(used.map { HubPlanSeverity.colour($0, accent) } ?? accent)
                    .frame(minWidth: 46, alignment: .trailing)
            }
            if let used {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(UsageSemantic.raisedSurface)
                        Capsule()
                            .fill(LinearGradient(stops: HubPlanSeverity.stops(used, accent), startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(used > 0 ? 4 : 0, proxy.size.width * CGFloat(used)))
                    }
                }
                .frame(height: 5)
            }
        }
    }

    private func quotaValueLabel(_ quota: HubModelUsageQuota) -> String {
        if let pct = quota.usedPercent, pct.isFinite {
            return "\(Int(pct.rounded()))%"
        }
        if let used = quota.used, let unit = quota.unit, !unit.isEmpty {
            return String(format: "%.2f %@", used, unit)
        }
        return "—"
    }

    // MARK: - Activity Overview (Heatmaps + Bar Charts)

    private var activitySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(activityTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(UsageSemantic.ink)
                Spacer(minLength: 8)
                HStack(spacing: 3) {
                    ForEach(HubModelUsageActivityMode.allCases) { mode in
                        let active = activityMode == mode
                        Button { activityMode = mode } label: {
                            Text(mode.rawValue)
                                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? UsageSemantic.ink : UsageSemantic.secondaryInk)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(active ? UsageSemantic.selection : .clear))
                                .overlay(Capsule().strokeBorder(active ? UsageSemantic.composerRim : .clear, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(Capsule().fill(UsageSemantic.raisedSurface))
                .overlay(Capsule().strokeBorder(UsageSemantic.hairline, lineWidth: 1))
            }

            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        providerChip(id: nil, title: "All", accent: UsageSemantic.ink)
                        ForEach(activityProviders, id: \.self) { id in
                            providerChip(id: id, title: branding.displayName(for: id), accent: branding.accent(for: id))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                activityStatPills
            }

            activityVisualization
        }
        .padding(.vertical, 4)
    }

    private var activityTitle: String {
        switch activityMode {
        case .heatmap90d: return "Activity · 90 Days"
        case .bars90d: return "Tokens · 90 Days"
        case .heatmap365d: return "Activity · Year"
        case .bars365d: return "Tokens · Year"
        }
    }

    @ViewBuilder
    private var activityStatPills: some View {
        HStack(spacing: 6) {
            switch activityMode {
            case .heatmap365d:
                let total365 = HubModelUsageFormatting.bucketTotal(usage.snapshot.days, provider: selectedProvider)
                let activeDays = HubModelUsageFormatting.activeBucketCount(usage.snapshot.days, provider: selectedProvider)
                statPill(prefix: "365D", value: HubModelUsageFormatting.tokens(total365))
                statPill(prefix: nil, value: "\(activeDays) active days")
            case .heatmap90d:
                let t24 = HubModelUsageFormatting.bucketTotal(Array(usage.snapshot.days.suffix(1)), provider: selectedProvider)
                let t7 = HubModelUsageFormatting.bucketTotal(Array(usage.snapshot.days.suffix(7)), provider: selectedProvider)
                let t90 = HubModelUsageFormatting.bucketTotal(usage.snapshot.last90Days, provider: selectedProvider)
                statPill(prefix: "24h", value: HubModelUsageFormatting.tokens(t24))
                statPill(prefix: "7D", value: HubModelUsageFormatting.tokens(t7))
                statPill(prefix: "90D", value: HubModelUsageFormatting.tokens(t90))
            case .bars90d:
                let t90 = HubModelUsageFormatting.bucketTotal(usage.snapshot.last90Days, provider: selectedProvider)
                statPill(prefix: "90D", value: HubModelUsageFormatting.tokens(t90))
            case .bars365d:
                let t365 = HubModelUsageFormatting.bucketTotal(usage.snapshot.weeks, provider: selectedProvider)
                statPill(prefix: "365D", value: HubModelUsageFormatting.tokens(t365))
            }
        }
        .fixedSize()
    }

    private func statPill(prefix: String?, value: String) -> some View {
        HStack(spacing: 4) {
            if let prefix {
                Text(prefix)
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(UsageSemantic.secondaryInk.opacity(0.8))
            }
            Text(value)
                .font(.system(size: 10, weight: prefix != nil ? .semibold : .regular, design: prefix != nil ? .monospaced : .default))
                .foregroundStyle(prefix != nil ? UsageSemantic.ink : UsageSemantic.secondaryInk)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
            .strokeBorder(UsageSemantic.ink.opacity(0.17), lineWidth: 1))
    }

    private func providerChip(id: String?, title: String, accent: Color) -> some View {
        let active = selectedProvider == id
        return Button {
            selectedProvider = id
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? (id == nil ? UsageSemantic.ink : accent) : UsageSemantic.secondaryInk.opacity(0.86))
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(active ? accent.opacity(0.08) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(active ? accent.opacity(0.58) : UsageSemantic.ink.opacity(0.15), lineWidth: 1))
            .shadow(color: active ? accent.opacity(0.14) : .clear, radius: 4)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var activityVisualization: some View {
        switch activityMode {
        case .heatmap90d:
            twoHourHeatmap(buckets: usage.snapshot.twoHours)
        case .bars90d:
            barChart(buckets: usage.snapshot.last90Days)
        case .heatmap365d:
            yearHeatmap(buckets: usage.snapshot.days)
        case .bars365d:
            barChart(buckets: usage.snapshot.weeks)
        }
    }

    private func bucketDisplay(_ bucket: HubModelUsageBucket) -> (total: Double, color: Color) {
        if let filter = selectedProvider {
            let value = bucket.tokensByProvider[filter] ?? 0
            return (value, branding.accent(for: filter))
        }
        var total = 0.0
        var topProvider = ""
        var topValue = 0.0
        for (provider, value) in bucket.tokensByProvider where value > 0 {
            total += value
            if value > topValue || (value == topValue && provider < topProvider) {
                topValue = value
                topProvider = provider
            }
        }
        return (total, topProvider.isEmpty ? UsageSemantic.accentOnSurface : branding.accent(for: topProvider))
    }

    private func twoHourHeatmap(buckets: [HubModelUsageBucket]) -> some View {
        let columns = 90
        let rows = 12
        let values = buckets.map(bucketDisplay)
        let peak = values.map(\.total).max() ?? 0
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach(["00", "04", "08", "12", "16", "20"], id: \.self) { label in
                        Text(label)
                            .font(.system(size: 8.5, design: .monospaced))
                            .foregroundStyle(UsageSemantic.secondaryInk.opacity(0.65))
                            .frame(maxHeight: .infinity, alignment: .center)
                    }
                }
                .frame(width: 16, height: 120)

                Canvas { context, size in
                    let gap: CGFloat = 2
                    let cellW = max(2, (size.width - CGFloat(columns - 1) * gap) / CGFloat(columns))
                    let cellH = max(2, (size.height - CGFloat(rows - 1) * gap) / CGFloat(rows))
                    for col in 0..<columns {
                        for row in 0..<rows {
                            let index = col * rows + row
                            guard index < values.count else { continue }
                            let rect = CGRect(
                                x: CGFloat(col) * (cellW + gap),
                                y: CGFloat(row) * (cellH + gap),
                                width: cellW,
                                height: cellH
                            )
                            let entry = values[index]
                            let intensity = HubModelUsageFormatting.logIntensity(tokens: entry.total, peak: peak)
                            drawTaskWraithTile(in: &context, rect: rect, cornerRadius: 2, color: entry.color, intensity: intensity)
                        }
                    }
                }
                .frame(height: 120)
            }
            if let first = buckets.first?.start, let last = buckets.last?.start {
                HStack {
                    Text(HubModelUsageFormatting.shortDate(first))
                    Spacer()
                    Text(HubModelUsageFormatting.shortDate(last))
                }
                .font(.system(size: 9.5))
                .foregroundStyle(UsageSemantic.secondaryInk.opacity(0.75))
                .padding(.leading, 22)
            }
        }
    }

    private func yearHeatmap(buckets: [HubModelUsageBucket]) -> some View {
        let rows = 7
        let firstWeekday: Int = {
            guard let start = buckets.first?.start else { return 0 }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
            // Sunday = 0 ... Saturday = 6 (matches TaskWraith DailyActivityHeatmap)
            return cal.component(.weekday, from: start) - 1
        }()
        let totalCells = firstWeekday + buckets.count
        let columns = max(1, (totalCells + rows - 1) / rows)
        let values = buckets.map(bucketDisplay)
        let peak = values.map(\.total).max() ?? 0
        let monthStops = yearMonthLabels(buckets: buckets, firstWeekday: firstWeekday)

        return VStack(alignment: .leading, spacing: 5) {
            Canvas { context, size in
                let gap: CGFloat = 3
                let cellW = max(3, (size.width - CGFloat(columns - 1) * gap) / CGFloat(columns))
                let cellH = max(3, (size.height - CGFloat(rows - 1) * gap) / CGFloat(rows))
                let side = min(cellW, cellH)
                let xStep = (size.width - side) / CGFloat(max(columns - 1, 1))
                let yOffset = max(0, (size.height - (side * CGFloat(rows) + gap * CGFloat(rows - 1))) / 2)
                for i in 0..<values.count {
                    let slot = firstWeekday + i
                    let col = slot / rows
                    let row = slot % rows
                    let rect = CGRect(
                        x: CGFloat(col) * xStep,
                        y: yOffset + CGFloat(row) * (side + gap),
                        width: side,
                        height: side
                    )
                    let entry = values[i]
                    let intensity = HubModelUsageFormatting.logIntensity(tokens: entry.total, peak: peak)
                    drawTaskWraithTile(in: &context, rect: rect, cornerRadius: 2.5, color: entry.color, intensity: intensity)
                }
            }
            .frame(height: 112)

            if !monthStops.isEmpty {
                GeometryReader { proxy in
                    ZStack(alignment: .topLeading) {
                        ForEach(monthStops, id: \.column) { stop in
                            let x = columns > 1 ? proxy.size.width * CGFloat(stop.column) / CGFloat(columns) : 0
                            Text(stop.label)
                                .font(.system(size: 9.5))
                                .foregroundStyle(UsageSemantic.secondaryInk.opacity(0.75))
                                .position(x: min(max(12, x + 10), max(12, proxy.size.width - 14)), y: 6)
                        }
                    }
                }
                .frame(height: 13)
            }
        }
    }

    private func yearMonthLabels(buckets: [HubModelUsageBucket], firstWeekday: Int) -> [(column: Int, label: String)] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        var stops: [(column: Int, label: String)] = []
        var lastMonth = -1
        var lastColumn = -4
        for (idx, bucket) in buckets.enumerated() {
            let month = cal.component(.month, from: bucket.start)
            let col = (firstWeekday + idx) / 7
            if month != lastMonth {
                if col - lastColumn >= 3 {
                    stops.append((column: col, label: HubModelUsageFormatting.monthLabel(bucket.start)))
                    lastColumn = col
                }
                lastMonth = month
            }
        }
        return stops
    }

    /// Draws a single TaskWraith-styled heatmap tile: hollow 16%-ink rim when empty;
    /// logarithmic fill, bright provider rim (24%+64%*i), top sheen, and soft outer glow when active.
    private func drawTaskWraithTile(
        in context: inout GraphicsContext,
        rect: CGRect,
        cornerRadius: CGFloat,
        color: Color,
        intensity: Double
    ) {
        let insetRect = rect.insetBy(dx: 0.5, dy: 0.5)
        let path = Path(roundedRect: insetRect, cornerRadius: cornerRadius)
        if intensity > 0 {
            let glowRect = rect.insetBy(dx: -1.5, dy: -1.5)
            context.fill(
                Path(roundedRect: glowRect, cornerRadius: cornerRadius + 1.5),
                with: .color(color.opacity(intensity * 0.16))
            )
            context.fill(path, with: .color(color.opacity(intensity)))
            context.stroke(
                path,
                with: .color(color.opacity(min(1.0, 0.24 + intensity * 0.64))),
                lineWidth: 1
            )
            let sheen = CGRect(x: insetRect.minX + 1, y: insetRect.minY + 0.5, width: max(0, insetRect.width - 2), height: 1)
            context.fill(Path(sheen), with: .color(UsageSemantic.ink.opacity(0.22 * intensity)))
        } else {
            context.stroke(path, with: .color(UsageSemantic.ink.opacity(0.16)), lineWidth: 1)
        }
    }

    private func barChart(buckets: [HubModelUsageBucket]) -> some View {
        let values = buckets.map(bucketDisplay)
        let maxVal = max(values.map(\.total).max() ?? 0, 1)
        return VStack(alignment: .leading, spacing: 5) {
            Canvas { context, size in
                guard !values.isEmpty else { return }
                let gap: CGFloat = values.count > 60 ? 2 : 3.5
                let barW = max(2, (size.width - CGFloat(values.count - 1) * gap) / CGFloat(values.count))
                let baseline = Path { path in
                    path.move(to: CGPoint(x: 0, y: size.height - 0.5))
                    path.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
                }
                context.stroke(baseline, with: .color(UsageSemantic.ink.opacity(0.10)), lineWidth: 1)

                for (idx, entry) in values.enumerated() {
                    guard entry.total > 0 else { continue }
                    let h = max(3, (size.height - 4) * CGFloat(entry.total / maxVal))
                    let rect = CGRect(
                        x: CGFloat(idx) * (barW + gap),
                        y: size.height - h,
                        width: barW,
                        height: h
                    )
                    let glowRect = rect.insetBy(dx: -2, dy: -2)
                    context.fill(
                        Path(roundedRect: glowRect, cornerRadius: 3),
                        with: .color(entry.color.opacity(0.14))
                    )
                    let barPath = Path(roundedRect: rect, cornerRadius: min(2, barW / 2))
                    context.fill(barPath, with: .color(entry.color.opacity(0.92)))
                    context.stroke(barPath, with: .color(entry.color), lineWidth: 0.75)
                }
            }
            .frame(height: 112)

            if let first = buckets.first?.start, let last = buckets.last?.start {
                HStack {
                    Text(HubModelUsageFormatting.shortDate(first))
                    Spacer()
                    Text(HubModelUsageFormatting.shortDate(last))
                }
                .font(.system(size: 10))
                .foregroundStyle(UsageSemantic.secondaryInk.opacity(0.75))
            }
        }
    }

    // MARK: - Epic Tally Table (Usage by Provider & Model)

    private var tallyTableCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            tableToolbar
                .padding(14)

            Rectangle().fill(UsageSemantic.hairline).frame(height: 1)

            if tableData.groups.isEmpty {
                VStack(spacing: 6) {
                    Text(searchText.isEmpty ? "No model usage recorded yet." : "No models match “\(searchText)”")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(UsageSemantic.ink)
                    if searchText.isEmpty {
                        Text("Requests through Provider Hub and imported Limit Counter logs will appear here automatically.")
                            .font(.system(size: 11))
                            .foregroundStyle(UsageSemantic.secondaryInk)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        tableColumnHeaders
                        Rectangle().fill(UsageSemantic.hairline).frame(height: 1)

                        ForEach(tableData.groups) { group in
                            providerGroupRow(group)
                            Rectangle().fill(UsageSemantic.hairline).frame(height: 1)

                            if !collapsedProviders.contains(group.providerID) {
                                ForEach(group.rows) { row in
                                    modelRow(row)
                                    Rectangle().fill(UsageSemantic.hairline.opacity(0.65)).frame(height: 1)
                                }
                            }
                        }

                        grandTotalRow
                    }
                    .frame(minWidth: tableMinWidth, alignment: .leading)
                }
            }
        }
        .hubCard(cornerRadius: HubTheme.Radius.panel)
    }

    private var tableToolbar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Usage by provider & model")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(UsageSemantic.ink)
                Text("Grouped rollups across rolling windows")
                    .font(.system(size: 10.5))
                    .foregroundStyle(UsageSemantic.secondaryInk)
            }
            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10.5))
                    .foregroundStyle(UsageSemantic.secondaryInk)
                TextField("Filter models…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .frame(width: 140)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(UsageSemantic.secondaryInk)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(UsageSemantic.raisedSurface))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(UsageSemantic.hairline, lineWidth: 1))

            Toggle("365D", isOn: $includeYearColumn)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .help("Include the 365-day rolling window column")

            if !tableData.groups.isEmpty {
                let allCollapsed = collapsedProviders.count >= tableData.groups.count
                Button(allCollapsed ? "Expand all" : "Collapse all") {
                    if allCollapsed {
                        collapsedProviders.removeAll()
                    } else {
                        collapsedProviders = Set(tableData.groups.map(\.providerID))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private let modelColumnWidth: CGFloat = 210
    private let tokensColWidth: CGFloat = 76
    private let costColWidth: CGFloat = 74

    private var tableMinWidth: CGFloat {
        modelColumnWidth + CGFloat(visibleWindows.count) * (tokensColWidth + costColWidth + 8) + 28
    }

    private var tableColumnHeaders: some View {
        HStack(spacing: 0) {
            Text("Model")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(UsageSemantic.secondaryInk)
                .frame(width: modelColumnWidth, alignment: .leading)

            ForEach(visibleWindows, id: \.self) { window in
                VStack(alignment: .trailing, spacing: 2) {
                    Text(window.label.uppercased())
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(UsageSemantic.ink.opacity(0.85))
                    HStack(spacing: 4) {
                        Text("TOKENS")
                            .frame(width: tokensColWidth, alignment: .trailing)
                        Text("~COST")
                            .frame(width: costColWidth, alignment: .trailing)
                    }
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(UsageSemantic.secondaryInk.opacity(0.75))
                }
                .padding(.leading, 8)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(UsageSemantic.raisedSurface.opacity(0.7))
    }

    private func providerGroupRow(_ group: HubModelUsageProviderGroup) -> some View {
        let accent = branding.accent(for: group.providerID)
        let collapsed = collapsedProviders.contains(group.providerID)
        return Button {
            if collapsed { collapsedProviders.remove(group.providerID) }
            else { collapsedProviders.insert(group.providerID) }
        } label: {
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(UsageSemantic.secondaryInk)
                        .frame(width: 10)
                    providerBadge(for: group.providerID, size: 15)
                    Text(group.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(UsageSemantic.ink)
                        .lineLimit(1)
                    Text("\(group.rows.count)")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(UsageSemantic.secondaryInk)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(UsageSemantic.raisedSurface))
                }
                .frame(width: modelColumnWidth, alignment: .leading)

                ForEach(visibleWindows, id: \.self) { window in
                    let totals = group.totals[window]
                    windowCells(totals: totals, bold: true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(accent.opacity(0.08))
            .overlay(alignment: .leading) {
                Rectangle().fill(accent).frame(width: 2.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func modelRow(_ row: HubModelUsageRow) -> some View {
        HStack(spacing: 0) {
            Text(row.model)
                .font(.system(size: 11.5))
                .foregroundStyle(UsageSemantic.ink.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.leading, 18)
                .frame(width: modelColumnWidth, alignment: .leading)
                .help(modelTooltip(row))

            ForEach(visibleWindows, id: \.self) { window in
                windowCells(totals: row.windows[window], bold: false)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private var grandTotalRow: some View {
        HStack(spacing: 0) {
            Text("Token / cost total")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(UsageSemantic.ink)
                .frame(width: modelColumnWidth, alignment: .leading)

            ForEach(visibleWindows, id: \.self) { window in
                windowCells(totals: tableData.grandTotals[window], bold: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(UsageSemantic.raisedSurface)
    }

    private func windowCells(totals: HubModelUsageTotals?, bold: Bool) -> some View {
        let tokText = totals.map { HubModelUsageFormatting.tokens($0.tokens, suffix: "tok") } ?? "—"
        let costText = totals.flatMap { HubModelUsageFormatting.cost($0.estimatedUSD) } ?? "—"
        let hasTok = tokText != "—"
        let hasCost = costText != "—"
        return HStack(spacing: 4) {
            Text(tokText)
                .font(.system(size: 11, weight: bold ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(hasTok ? (bold ? UsageSemantic.ink : UsageSemantic.ink.opacity(0.85)) : UsageSemantic.secondaryInk.opacity(0.4))
                .lineLimit(1)
                .frame(width: tokensColWidth, alignment: .trailing)
            Text(costText)
                .font(.system(size: 11, weight: bold ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(hasCost ? (bold ? UsageSemantic.ink : UsageSemantic.secondaryInk) : UsageSemantic.secondaryInk.opacity(0.4))
                .lineLimit(1)
                .frame(width: costColWidth, alignment: .trailing)
        }
        .padding(.leading, 8)
    }

    private func modelTooltip(_ row: HubModelUsageRow) -> String {
        let totals = row.windows[.quarter] ?? row.windows[.year]
        var parts = ["\(branding.displayName(for: row.providerID)) / \(row.model)"]
        if let totals {
            parts.append("90d: \(HubModelUsageFormatting.tokens(totals.tokens, suffix: "tok")) (\(HubModelUsageFormatting.requests(totals.requests)) req)")
            if totals.input > 0 || totals.output > 0 {
                parts.append("Prompt \(HubModelUsageFormatting.tokens(totals.input)) · Output \(HubModelUsageFormatting.tokens(totals.output))")
            }
        }
        return parts.joined(separator: " — ")
    }

    @ViewBuilder
    private func providerBadge(for providerID: String, size: CGFloat) -> some View {
        if let presentation = branding.presentation(for: providerID) {
            ProviderMark(presentation: presentation, size: size)
        } else {
            let accent = branding.accent(for: providerID)
            let initial = String(branding.displayName(for: providerID).prefix(1)).uppercased()
            Text(initial)
                .font(.system(size: size * 0.62, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).fill(accent))
        }
    }

    // MARK: - Footnote

    private var footnote: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Cost columns are projected API-equivalent estimates from the per-model rate table — estimated, not billed (records carry token counts only). To see real invoices, visit each provider’s billing page.")
                .font(.system(size: 10.5))
                .foregroundStyle(UsageSemantic.secondaryInk)
            HStack(spacing: 8) {
                if tableData.totalRequests90d > 0 {
                    Text("\(HubModelUsageFormatting.requests(tableData.totalRequests90d)) requests over the 90-day window")
                }
                if tableData.unpricedTokens90d > 0 {
                    Text("· \(HubModelUsageFormatting.tokens(tableData.unpricedTokens90d)) unpriced tokens")
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(UsageSemantic.secondaryInk.opacity(0.75))
        }
    }
}
