import AppKit
import SwiftUI

private typealias Semantic = HubTheme.Semantic

/// Split before paging so even an old failure stays in the default view.
struct ChatComputeHistory {
    let failures: [ChatComputeJob]
    let failureCount: Int
    let recent: [ChatComputeJob]

    init(snapshot: ChatComputeSnapshot, workspace: String?) {
        let jobs = snapshot.terminalJobs.filter { workspace == nil || $0.belongsToWorkspace(workspace) }
        failures = jobs.filter(\.isFailed)
        failureCount = workspace == nil ? max(snapshot.failedCount, failures.count) : failures.count
        recent = jobs.filter { !$0.isFailed }
    }

    func preview(expanded: Set<String>) -> ArraySlice<ChatComputeJob> {
        // A refresh can push the last inspected job past the preview boundary.
        let last = recent.lastIndex { expanded.contains($0.id) } ?? -1
        return recent.prefix(max(20, last + 1))
    }
}

struct ChatComputePane: View {
    @ObservedObject var compute: ChatComputeModel
    var workspace: String? = nil
    var accent: Color = HubTheme.Accent.brand
    var canPreviewMesh: ((String) -> Bool)? = nil
    var onPreviewMesh: ((String) -> Void)? = nil

    @State private var expandedJobs = Set<String>()
    @State private var workspaceOnly = false
    @State private var showAllRecent = false
    @State private var showResources = false
    @State private var showHistory = false

    private var snapshot: ChatComputeSnapshot {
        compute.snapshot ?? .standby()
    }

    private func matchesFilter(_ job: ChatComputeJob) -> Bool {
        guard workspaceOnly, let ws = workspace, !ws.isEmpty else { return true }
        return job.belongsToWorkspace(ws)
    }

    private var filteredRunningGroups: [ChatComputeRunningGroup] {
        snapshot.runningGroups.compactMap { group in
            let matching = group.jobs.filter(matchesFilter)
            guard !matching.isEmpty else { return nil }
            var copy = group
            copy.jobs = matching
            return copy
        }
    }

    private var filteredQueued: [ChatComputeJob] {
        snapshot.queuedJobs.filter(matchesFilter)
    }

    private var hasWorkspaceJobs: Bool {
        guard let ws = workspace, !ws.isEmpty else { return false }
        return snapshot.jobs.contains { $0.belongsToWorkspace(ws) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width)
            if !compute.notice.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Semantic.contextWarn)
                    Text(compute.notice)
                        .font(.system(size: 11))
                        .foregroundStyle(Semantic.secondaryInk)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    let history = ChatComputeHistory(snapshot: snapshot, workspace: workspaceOnly ? workspace : nil)
                    resourcesCard

                    ForEach(filteredRunningGroups) { group in
                        sectionHeader(icon: group.icon, title: group.title, count: group.jobs.count)
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(group.jobs) { job in
                                jobCard(job)
                            }
                        }
                    }

                    if !filteredQueued.isEmpty {
                        sectionHeader(icon: "clock", title: "Queued", count: filteredQueued.count)
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(filteredQueued) { job in
                                jobCard(job)
                            }
                        }
                    }

                    if history.failureCount > 0 {
                        Label("Failed · \(history.failureCount)", systemImage: "exclamationmark.triangle")
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(Semantic.contextCritical)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(history.failures) { job in jobCard(job) }
                    }
                    if !history.recent.isEmpty {
                        historyDisclosure(history)
                    } else if filteredRunningGroups.isEmpty && filteredQueued.isEmpty && history.failureCount == 0 {
                        emptyStateCard
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: workspace ?? "") {
            workspaceOnly = false
            showAllRecent = false
            await compute.refresh()
        }
        .onChange(of: snapshot.jobs.filter(\.isActive).map(\.id)) { old, _ in
            // Keep an open log on screen when an active job finishes.
            let inspected = expandedJobs.intersection(old)
            if !inspected.isEmpty && snapshot.jobs.contains(where: {
                inspected.contains($0.id) && !$0.isActive && !$0.isFailed && matchesFilter($0)
            }) { showHistory = true }
        }
        .task(id: "\(compute.activeJobCount > 0)|\(snapshot.serviceRunning)") {
            let intervalNs: UInt64 = compute.activeJobCount > 0 ? 1_500_000_000 : 6_000_000_000
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: intervalNs)
                } catch {
                    return
                }
                if Task.isCancelled { return }
                await compute.refresh()
                let activeExpanded = snapshot.runningJobs.map(\.id).filter { expandedJobs.contains($0) }
                for jobID in activeExpanded {
                    if Task.isCancelled { return }
                    await compute.loadLog(jobID: jobID)
                }
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(serviceDotColor)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(serviceSummaryText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Semantic.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if compute.loading && compute.snapshot != nil {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
            }
            if let ws = workspace, !ws.isEmpty, (hasWorkspaceJobs || workspaceOnly) {
                Button {
                    workspaceOnly.toggle()
                    showAllRecent = false
                } label: {
                    Image(systemName: workspaceOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(workspaceOnly ? accent : Semantic.secondaryInk)
                }
                .buttonStyle(.plain)
                .help(workspaceOnly ? "Showing jobs in this workspace (click for all machine jobs)" : "Filter to jobs in this workspace")
                .accessibilityLabel(workspaceOnly ? "Show all machine compute jobs" : "Filter compute jobs to current workspace")
            }
            Button {
                Task { await compute.togglePause() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: snapshot.paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                    ViewThatFits(in: .horizontal) {
                        Text(snapshot.paused ? "Resume" : "Pause")
                        EmptyView()
                    }
                    .font(.system(size: 11, weight: .medium))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(snapshot.paused ? Semantic.contextWarn.opacity(0.16) : Semantic.raisedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(snapshot.paused ? Semantic.contextWarn.opacity(0.35) : Semantic.hairline, lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)
            .foregroundStyle(snapshot.paused ? Semantic.contextWarn : Semantic.ink)
            .disabled(!compute.cliAvailable || compute.pausePending)
            .help(snapshot.paused ? "Resume starting queued compute jobs" : "Pause starting new queued jobs (running jobs finish)")
            .accessibilityLabel(snapshot.paused ? "Resume compute queue" : "Pause compute queue")

            Button {
                Task { await compute.refresh(userInitiated: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Semantic.secondaryInk)
            .disabled(compute.loading)
            .help("Refresh compute status")
            .accessibilityLabel("Refresh local compute status")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var serviceDotColor: Color {
        if !snapshot.serviceRunning { return Semantic.secondaryInk.opacity(0.55) }
        if snapshot.paused || snapshot.resources.throttled { return Semantic.contextWarn }
        if snapshot.runningCount > 0 { return Color.green }
        return accent
    }

    private var serviceSummaryText: String {
        if !snapshot.serviceRunning { return "Standby" }
        if snapshot.paused {
            return snapshot.queuedCount > 0 ? "Paused · \(snapshot.queuedCount) queued" : "Paused"
        }
        if snapshot.resources.throttled {
            return snapshot.runningCount > 0 ? "Throttled · \(snapshot.runningCount) active" : "Throttled"
        }
        if snapshot.runningCount > 0 {
            return "\(snapshot.runningCount) running" + (snapshot.queuedCount > 0 ? " · \(snapshot.queuedCount) queued" : "")
        }
        if snapshot.queuedCount > 0 {
            return "\(snapshot.queuedCount) queued"
        }
        return "Ready"
    }

    private func historyDisclosure(_ history: ChatComputeHistory) -> some View {
        DisclosureGroup(isExpanded: $showHistory) {
            let shown = showAllRecent ? history.recent[...] : history.preview(expanded: expandedJobs)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(shown) { job in jobCard(job) }
                if history.recent.count > shown.count {
                    Button("Show \(history.recent.count - shown.count) earlier jobs") { showAllRecent = true }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Semantic.secondaryInk).padding(.top, 2)
                }
            }.padding(.top, 4)
        } label: {
            Text("Job history · \(history.recent.count)").font(.system(size: 11.5, weight: .medium))
        }
    }

    private var resourcesCard: some View {
        let res = snapshot.resources
        return VStack(alignment: .leading, spacing: 7) {
            DisclosureGroup(isExpanded: $showResources) {
                VStack(alignment: .leading, spacing: 7) {
                    resourceReadings(res, expanded: true)
                    countersGrid
                    Text("Local jobs are shared across apps. Their output stays out of the chat.")
                        .font(.caption).foregroundStyle(Semantic.secondaryInk)
                }.padding(.top, 4)
            } label: {
                HStack(spacing: 4) {
                    Text("Resources").font(.system(size: 11.5, weight: .medium))
                    Spacer(minLength: 2)
                    if let budget = res.budgetSummaryText ?? res.cpuCount.map({ "\($0) cores" }) {
                        Text(budget).font(.system(size: 10.5)).monospacedDigit()
                            .foregroundStyle(res.throttled ? Semantic.contextWarn : Semantic.secondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            // Adaptive scheduling already names the pressure conditions. When
            // it is off, surface the warning readings themselves instead.
            if res.throttled && !res.reasons.isEmpty {
                let prefix = snapshot.paused || !snapshot.serviceRunning ? "Throttled · " : ""
                let critical = res.memoryPressure == "critical" || res.thermal == "critical"
                Label(prefix + res.reasons.joined(separator: " · "), systemImage: "bolt.horizontal.circle")
                    .font(.system(size: 10.5)).foregroundStyle(critical ? Semantic.contextCritical : Semantic.contextWarn)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !showResources {
                resourceReadings(res, expanded: false)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.cardFill))
        .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).strokeBorder(Semantic.hairline, lineWidth: 0.5))
    }

    @ViewBuilder private func resourceReadings(_ res: ChatComputeResources, expanded: Bool) -> some View {
        if let cpu = res.cpuPercent, expanded || cpu >= 85 {
            meterRow(
                label: "CPU",
                valueText: String(format: "%.0f%%", cpu),
                fraction: min(1, max(0, cpu / 100.0)),
                tone: cpu >= 95 ? Semantic.contextCritical : (cpu >= 85 ? Semantic.contextWarn : accent)
            )
        } else if expanded, let load = res.load1m {
            let coresText = res.cpuCount.map { " / \($0) cores" } ?? ""
            statRow(label: "CPU load", valueText: String(format: "%.2f", load) + coresText, tone: Semantic.ink)
        }

        if expanded || res.memoryPressure == "warning" || res.memoryPressure == "critical" {
            let pressure = res.memoryPressure.capitalized
            let detail = expanded ? res.memorySummaryText.map { " · " + $0 } ?? "" : ""
            statRow(label: "Memory", valueText: pressure + detail, tone: pressureTone(res.memoryPressure))
        }

        if let gpu = res.gpuPercent, expanded || gpu >= 95 {
            meterRow(
                label: "GPU",
                valueText: String(format: "%.0f%%", gpu),
                fraction: min(1, max(0, gpu / 100.0)),
                tone: gpu >= 95 ? Semantic.contextWarn : accent
            )
        }

        if res.thermal != "unknown" && res.thermal != "nominal" {
            statRow(
                label: "Thermal",
                valueText: res.thermal.capitalized,
                tone: res.thermal == "critical" ? Semantic.contextCritical : Semantic.contextWarn
            )
        } else if expanded && res.thermal == "nominal" {
            statRow(label: "Thermal", valueText: "Nominal", tone: Semantic.secondaryInk)
        }

        if let swap = res.swapOutMBPerSec, swap >= (expanded ? 1.0 : 8.0) {
            statRow(
                label: "Swap out",
                valueText: String(format: "%.1f MB/s", swap),
                tone: swap >= 8.0 ? Semantic.contextWarn : Semantic.secondaryInk
            )
        }
    }

    private func meterRow(label: String, valueText: String, fraction: Double, tone: Color) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(Semantic.secondaryInk)
                .frame(width: 54, alignment: .leading)
                .lineLimit(1)
            GeometryReader { geo in
                Capsule()
                    .fill(Semantic.secondaryInk.opacity(0.16))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(tone)
                            .frame(width: max(3, geo.size.width * fraction))
                    }
            }
            .frame(height: 4)
            Text(valueText)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Semantic.ink)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(valueText)")
    }

    private func statRow(label: String, valueText: String, tone: Color) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(Semantic.secondaryInk)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(valueText)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(tone)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(valueText)")
    }

    private func pressureTone(_ pressure: String) -> Color {
        switch pressure.lowercased() {
        case "critical": return Semantic.contextCritical
        case "warning": return Semantic.contextWarn
        case "normal": return Semantic.ink
        default: return Semantic.secondaryInk
        }
    }

    private var countersGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], spacing: 8) {
            counterTile(title: "Running", value: snapshot.runningCount, highlight: snapshot.runningCount > 0 ? accent : nil)
            counterTile(title: "Queued", value: snapshot.queuedCount, highlight: snapshot.queuedCount > 0 ? Semantic.contextWarn : nil)
            counterTile(title: "Completed", value: snapshot.completedCount, highlight: nil)
            if let hits = snapshot.cacheHits {
                counterTile(title: "Cache hits", value: hits, highlight: nil)
            }
            if snapshot.failedCount > 0 || snapshot.cacheHits == nil {
                counterTile(
                    title: "Failed",
                    value: snapshot.failedCount,
                    highlight: snapshot.failedCount > 0 ? Semantic.contextCritical : nil
                )
            }
        }
    }

    private func counterTile(title: String, value: Int, highlight: Color?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(value)")
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(highlight ?? Semantic.ink)
                .lineLimit(1)
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(Semantic.secondaryInk)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.cardFill))
        .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).strokeBorder(Semantic.hairline, lineWidth: 0.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(value)")
    }

    private func sectionHeader(icon: String, title: String, count: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Semantic.secondaryInk)
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Semantic.secondaryInk)
            Text("· \(count)")
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(Semantic.secondaryInk)
            Spacer(minLength: 0)
        }
        .padding(.top, 2)
        .accessibilityAddTraits(.isHeader)
    }

    private func jobCard(_ job: ChatComputeJob) -> some View {
        let isExpanded = expandedJobs.contains(job.id)
        let inCurrentWS = job.belongsToWorkspace(workspace)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Button {
                    toggleExpand(job)
                } label: {
                    HStack(spacing: 6) {
                        jobLeadingMark(job)
                        Text(job.displayTitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Semantic.ink)
                            .lineLimit(isExpanded ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        jobClockOrBadge(job).fixedSize()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Semantic.secondaryInk)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(ChatComputeJob.kindTitle(job.kind)) · \(job.statusLabel)")
                .accessibilityLabel("\(job.displayTitle), \(job.statusLabel)")

                if job.canCancel {
                    Button {
                        Task { await compute.cancel(jobID: job.id) }
                    } label: {
                        Image(systemName: "stop.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(Semantic.secondaryInk)
                    }
                    .buttonStyle(.plain)
                    .disabled(compute.pendingJobs.contains(job.id))
                    .help("Cancel \(job.displayTitle)")
                    .accessibilityLabel("Cancel \(job.displayTitle)")
                }
            }

            if let reason = job.reason, !reason.isEmpty, job.isQueued {
                Text("Waiting: " + reason)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Semantic.contextWarn)
                    .lineLimit(2)
            } else if job.isFailed, !job.error.isEmpty, !isExpanded {
                Text(job.error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Semantic.contextCritical)
                    .lineLimit(2)
            } else if !job.isRunning && !job.isQueued {
                HStack(spacing: 6) {
                    Text("\(ChatComputeJob.kindTitle(job.kind)) · \(job.statusLabel)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(job.isFailed ? Semantic.contextCritical : Semantic.secondaryInk)
                        .lineLimit(1)
                    if inCurrentWS, !workspaceOnly {
                        Text("· Workspace")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Semantic.secondaryInk)
                            .lineLimit(1)
                    }
                }
            } else if inCurrentWS, !workspaceOnly {
                Text("This workspace")
                    .font(.system(size: 10))
                    .foregroundStyle(Semantic.secondaryInk)
            }

            if isExpanded {
                jobDetail(job)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.cardFill))
        .overlay(
            RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                .strokeBorder(job.isRunning ? accent.opacity(0.35) : Semantic.hairline, lineWidth: job.isRunning ? 1 : 0.5)
        )
    }

    @ViewBuilder
    private func jobLeadingMark(_ job: ChatComputeJob) -> some View {
        switch job.status {
        case "running":
            Circle().fill(Color.green).frame(width: 7, height: 7)
        case "cancelling":
            ProgressView().controlSize(.mini).scaleEffect(0.65).frame(width: 10, height: 10)
        case "queued":
            Circle().strokeBorder(Semantic.secondaryInk, lineWidth: 1.2).frame(width: 7, height: 7)
        case "succeeded":
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.green.opacity(0.85))
        case "failed", "timed_out", "interrupted":
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Semantic.contextCritical)
        default:
            Image(systemName: "slash.circle")
                .font(.system(size: 11))
                .foregroundStyle(Semantic.secondaryInk)
        }
    }

    @ViewBuilder
    private func jobClockOrBadge(_ job: ChatComputeJob) -> some View {
        if job.isActive {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                if let clock = job.durationClock(now: ctx.date) {
                    Text(clock)
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Semantic.secondaryInk)
                }
            }
        } else if let clock = job.durationClock() {
            Text(clock)
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Semantic.secondaryInk)
        }
    }

    private func toggleExpand(_ job: ChatComputeJob) {
        if expandedJobs.contains(job.id) {
            expandedJobs.remove(job.id)
        } else {
            expandedJobs.insert(job.id)
            Task { await compute.loadLog(jobID: job.id) }
        }
    }

    private func jobDetail(_ job: ChatComputeJob) -> some View {
        let log = compute.logs[job.id]
        let isLoadingLog = compute.loadingLogs.contains(job.id)
        var metaParts: [String] = ["ID \(job.id.prefix(8))", "\(job.threads) \(job.threads == 1 ? "thread" : "threads")"]
        if let pid = job.pid { metaParts.append("PID \(pid)") }
        if job.foreground { metaParts.append("Foreground") }

        return VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(metaParts.joined(separator: " · "))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Semantic.secondaryInk)
                .textSelection(.enabled)

            if !job.cwd.isEmpty {
                Text((job.cwd as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Semantic.secondaryInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(job.cwd)
            }

            if !job.error.isEmpty {
                Text(job.error)
                    .font(.system(size: 11))
                    .foregroundStyle(Semantic.contextCritical)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !job.artifacts.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Artifacts")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Semantic.secondaryInk)
                    ForEach(job.artifacts, id: \.self) { path in
                        let name = (path as NSString).lastPathComponent
                        let isMesh = canPreviewMesh?(path) == true
                        HStack(spacing: 6) {
                            Image(systemName: isMesh ? "cube" : "doc")
                                .font(.system(size: 10))
                                .foregroundStyle(Semantic.secondaryInk)
                            Text(name)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Semantic.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(path)
                            Spacer(minLength: 4)
                            if isMesh, let onPreviewMesh {
                                Button("3D") { onPreviewMesh(path) }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(accent)
                                    .accessibilityLabel("Preview \(name) in 3D viewer")
                            }
                            Button("Reveal") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Semantic.secondaryInk)
                            .accessibilityLabel("Reveal \(name) in Finder")
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                Text(log?.truncated == true ? "Output (latest tail)" : "Output")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Semantic.secondaryInk)
                Spacer(minLength: 4)
                Button {
                    Task { await compute.loadLog(jobID: job.id) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundStyle(Semantic.secondaryInk)
                }
                .buttonStyle(.plain)
                .disabled(isLoadingLog)
                .help("Reload job output")
                .accessibilityLabel("Reload output for \(job.displayTitle)")
            }

            ScrollView {
                let content = logPlaceholderOrText(job: job, log: log, loading: isLoadingLog)
                Text(content.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(content.isPlaceholder ? Semantic.secondaryInk : Semantic.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .defaultScrollAnchor(.bottom)
            .frame(minHeight: 44, maxHeight: 190)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Semantic.raisedSurface))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Semantic.hairline, lineWidth: 0.5))
        }
    }

    private func logPlaceholderOrText(job: ChatComputeJob, log: ChatComputeLog?, loading: Bool) -> (text: String, isPlaceholder: Bool) {
        if let text = log?.output, !text.isEmpty {
            return (text, false)
        }
        if loading {
            return ("Reading output…", true)
        }
        if job.foreground {
            return ("(foreground job — stdio streamed directly to caller)", true)
        }
        if job.isQueued {
            return ("(queued — waiting for admission)", true)
        }
        if job.isRunning {
            return ("(no output yet)", true)
        }
        return ("(no output)", true)
    }

    private var emptyStateCard: some View {
        VStack(spacing: 6) {
            Image(systemName: "cpu")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Semantic.secondaryInk)
                .accessibilityHidden(true)
            if workspaceOnly {
                Text("No compute jobs in this workspace")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Semantic.ink)
                Text("Switch off the workspace filter above to view all local compute activity.")
                    .font(.system(size: 11))
                    .foregroundStyle(Semantic.secondaryInk)
            } else if snapshot.serviceRunning {
                Text(snapshot.paused ? "Compute queue is paused" : "No active or recent compute jobs")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Semantic.ink)
                Text("Blender, mesh, rendering, and visual-verify workloads scheduled through hub-compute appear here.")
                    .font(.system(size: 11))
                    .foregroundStyle(Semantic.secondaryInk)
            } else {
                Text("Scheduler in standby")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Semantic.ink)
                Text("Starts automatically on demand when an agent, visual-verify, or hub-compute submits heavy 3D or build work.")
                    .font(.system(size: 11))
                    .foregroundStyle(Semantic.secondaryInk)
            }
        }
        .multilineTextAlignment(.center)
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.cardFill))
        .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).strokeBorder(Semantic.hairline, lineWidth: 0.5))
    }
}
