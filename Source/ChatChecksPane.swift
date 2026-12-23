import AppKit
import SwiftUI

private typealias Semantic = HubTheme.Semantic

/// What the Checks tab lists: the work going on now, the newest run of each
/// check, then other finished jobs. `workspace` nil means every job on this Mac.
struct ChatCheckList {
    /// One check. Runs that wrote to the same folder replaced each other's
    /// report, so only the newest is a row. `job` is nil for a report the chat
    /// named that no scheduled job wrote.
    struct Row: Identifiable {
        let id: String
        let job: ChatComputeJob?
        let report: URL?
        var runs = 1

        /// The output folder: each check has its own, while many share an
        /// input called "bundle" or "after.obj".
        var title: String {
            let parts = report?.deletingLastPathComponent().pathComponents.suffix(2).filter { !$0.hasPrefix(".") && $0 != "/" } ?? []
            return parts.isEmpty ? job?.checkName ?? "Report" : parts.joined(separator: "/")
        }
        /// What was checked, when the folder's name doesn't already say so.
        var input: String? {
            guard let name = job?.checkName, name != title, !title.hasSuffix("/" + name) else { return nil }
            return name
        }
    }

    let active: [ChatComputeJob]
    let checks: [Row]
    let others: [ChatComputeJob]
    var isEmpty: Bool { active.isEmpty && checks.isEmpty && others.isEmpty }

    init(snapshot: ChatComputeSnapshot, workspace: String?, reports: [URL] = []) {
        let mine = { (job: ChatComputeJob) in workspace == nil || job.belongsToWorkspace(workspace) }
        active = (snapshot.runningJobs + snapshot.queuedJobs).filter(mine)
        let done = snapshot.terminalJobs.filter(mine)
        others = done.filter { !$0.isCheck }
        var rows: [Row] = []
        var place: [URL: Int] = [:]
        for job in done where job.isCheck {
            if let report = job.reportURL, let index = place[report] { rows[index].runs += 1; continue }
            if let report = job.reportURL { place[report] = rows.count }
            rows.append(Row(id: job.id, job: job, report: job.reportURL))
        }
        // The chat's own reports first: it named them, and nothing dates them.
        let pending = Set(active.compactMap(\.reportURL))
        let named = reports.filter { place[$0] == nil && !pending.contains($0) }
        checks = named.map { Row(id: $0.path, job: nil, report: $0) } + rows
    }

    /// The first rows, stretched so a refresh never pushes an open one out.
    static func preview<Item: Identifiable>(_ items: [Item], open: Set<String>) -> ArraySlice<Item> where Item.ID == String {
        items.prefix(max(20, (items.lastIndex { open.contains($0.id) } ?? -1) + 1))
    }
}

/// visual-verify's checks and the heavy local jobs behind them. A check opens
/// its report; a job, or a check that left no report, opens its run details.
struct ChatChecksPane: View {
    @ObservedObject var compute: ChatComputeModel
    var workspace: String? = nil
    /// Reports this chat's shell output named, and the entry that last could have.
    var reports: [URL] = []
    var activity: String? = nil
    @Binding var selection: URL?
    var accent: Color = HubTheme.Accent.brand
    var canPreviewMesh: ((String) -> Bool)? = nil
    var onPreviewMesh: ((String) -> Void)? = nil

    @State private var open = Set<String>()
    @State private var everywhere = false
    @State private var showAllChecks = false
    @State private var showAllOthers = false
    @State private var showResources = false
    @State private var showRun = false
    @State private var revision = 0
    @State private var dropTarget = false

    private var snapshot: ChatComputeSnapshot { compute.snapshot ?? .standby() }
    private var scope: String? { everywhere ? nil : workspace }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let selection { reportHeader(selection) } else { listHeader }
            Rectangle().fill(Semantic.hairline).frame(height: HubTheme.Separator.width)
            if let selection {
                ChatEvidenceRun(url: selection) {
                    if let job = snapshot.terminalJobs.first(where: { $0.reportURL == selection }) {
                        DisclosureGroup(isExpanded: $showRun) { jobDetail(job).padding(.top, 4) } label: {
                            // Not its exit status: a check that finds a problem exits 1.
                            Text("Run" + (job.durationClock().map { " · took " + $0 } ?? ""))
                        }.font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                            .onChange(of: showRun) { _, shown in if shown { loadLog(job) } }
                    }
                }.id("\(selection.path)|\(revision)")
            } else { list }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .overlay { if dropTarget { RoundedRectangle(cornerRadius: 8).stroke(accent, lineWidth: 2).padding(4) } }
        .dropDestination(for: URL.self, action: { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            show(ChatEvidencePicker.report(url))
            return true
        }, isTargeted: { dropTarget = $0 })
        .task { await compute.refresh() }
        // The inspector watches for new jobs; this only keeps what is moving
        // on screen moving: running jobs, their output and the readings.
        .task(id: "\(compute.activeJobCount > 0)|\(showResources)") {
            guard compute.activeJobCount > 0 || showResources else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: compute.activeJobCount > 0 ? 1_500_000_000 : 4_000_000_000) } catch { return }
                await compute.refresh()
                for job in snapshot.runningJobs where open.contains(job.id) && !job.foreground {
                    if Task.isCancelled { return }
                    await compute.loadLog(jobID: job.id)
                }
            }
        }
    }

    // MARK: Headers

    private var listHeader: some View {
        HStack(spacing: 12) {
            if workspace?.isEmpty == false {
                Menu {
                    Picker("Show", selection: $everywhere) {
                        Text("This workspace").tag(false)
                        Text("All on this Mac").tag(true)
                    }.pickerStyle(.inline).labelsHidden()
                } label: { Text(everywhere ? "All on this Mac" : "This workspace").font(.system(size: 11.5)) }
                    .menuStyle(.borderlessButton).fixedSize().foregroundStyle(Semantic.secondaryInk)
                    .help("Choose whose checks and jobs to show").accessibilityLabel("Show checks from")
            } else { Text("All on this Mac").font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk) }
            Spacer(minLength: 4)
            headerButton("folder.badge.plus", "Open a check report…") {
                if let url = ChatEvidencePicker.choose(in: workspace) { show(url) }
            }
            headerButton("arrow.clockwise", "Refresh checks") {
                revision += 1
                Task { await compute.refresh(userInitiated: true) }
            }.disabled(compute.loading)
        }.padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func reportHeader(_ url: URL) -> some View {
        HStack(spacing: 12) {
            Button { selection = nil } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                    Text("Checks").font(.system(size: 11.5))
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk).help("Back to all checks").accessibilityLabel("Back to all checks")
            Spacer(minLength: 4)
            headerButton("arrow.clockwise", "Reload report") { revision += 1 }
            headerButton("folder", "Reveal report in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }.padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func headerButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 11)).contentShape(Rectangle()) }
            .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk).help(label).accessibilityLabel(label)
    }

    private func show(_ url: URL) { showRun = false; revision += 1; selection = url }

    // MARK: List

    private var list: some View {
        let rows = ChatCheckList(snapshot: snapshot, workspace: scope, reports: everywhere ? [] : reports)
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !compute.notice.isEmpty { warning(compute.notice) }
                if snapshot.paused { pausedNote }
                if !rows.active.isEmpty {
                    section(rows.active.contains(where: \.isRunning) ? "Running" : "Waiting") {
                        // Holding the queue only means something while a job is in it.
                        if !snapshot.paused, rows.active.contains(where: \.isQueued) {
                            Button("Pause queue") { Task { await compute.togglePause() } }
                                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk)
                                .disabled(!compute.cliAvailable || compute.pausePending)
                                .help("Running jobs finish; waiting ones stay where they are")
                        }
                    }
                    if snapshot.resources.throttled, !snapshot.resources.reasons.isEmpty {
                        warning("Slowed down: " + snapshot.resources.reasons.joined(separator: " · "))
                    }
                    ForEach(rows.active) { job in jobCard(job) }
                }
                if !rows.checks.isEmpty {
                    if !rows.active.isEmpty || !rows.others.isEmpty { section("Checks") { EmptyView() } }
                    let shown = showAllChecks ? rows.checks[...] : ChatCheckList.preview(rows.checks, open: open)
                    ForEach(shown) { row in
                        ChatCheckCard(row: row, token: "\(revision)|\(activity ?? "")", expanded: open.contains(row.id),
                                      show: show, toggle: { toggle(row.id, row.job) }) {
                            if let job = row.job { jobDetail(job) }
                        }
                    }
                    more(rows.checks.count - shown.count, "checks") { showAllChecks = true }
                }
                if !rows.others.isEmpty {
                    section("Other jobs") { EmptyView() }
                    let shown = showAllOthers ? rows.others[...] : ChatCheckList.preview(rows.others, open: open)
                    ForEach(shown) { job in jobCard(job) }
                    more(rows.others.count - shown.count, "jobs") { showAllOthers = true }
                }
                if rows.isEmpty { empty }
                resources
            }.padding(.horizontal, 14).padding(.vertical, 12)
        }
    }

    private func section<Action: View>(_ title: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Semantic.secondaryInk).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            action()
        }.padding(.bottom, -6)
    }

    @ViewBuilder private func more(_ count: Int, _ noun: String, action: @escaping () -> Void) -> some View {
        if count > 0 {
            Button("Show \(count) earlier \(noun)", action: action)
                .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Semantic.secondaryInk)
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.system(size: 11))
            .foregroundStyle(Semantic.contextWarn).fixedSize(horizontal: false, vertical: true)
    }

    private var pausedNote: some View {
        HStack(spacing: 8) {
            Label("Queue paused", systemImage: "pause.fill").font(.system(size: 11, weight: .medium)).foregroundStyle(Semantic.contextWarn)
            Spacer(minLength: 4)
            Button("Resume") { Task { await compute.togglePause() } }
                .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Semantic.ink)
                .disabled(!compute.cliAvailable || compute.pausePending)
                .help("Start waiting jobs").accessibilityLabel("Resume queue")
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.shield").font(.system(size: 28, weight: .light)).foregroundStyle(.tertiary).accessibilityHidden(true)
            Text(everywhere || workspace == nil ? "No checks on this Mac." : "No checks in this workspace.")
                .font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk)
            Text("Visual checks, renders and builds that agents run on this Mac appear here.")
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }.multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity)
    }

    // MARK: Resources

    private var resources: some View {
        let res = snapshot.resources
        return DisclosureGroup(isExpanded: $showResources) {
            VStack(alignment: .leading, spacing: 7) {
                resourceReadings(res)
                if let budget = res.budgetSummaryText {
                    statRow(label: "Limit", valueText: budget, tone: res.throttled ? Semantic.contextWarn : Semantic.ink)
                }
                Text("Every app on this Mac shares these limits.").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
            }.padding(.top, 6)
        } label: { Text("Resources").font(.system(size: 11.5)).foregroundStyle(Semantic.secondaryInk) }
    }

    @ViewBuilder private func resourceReadings(_ res: ChatComputeResources) -> some View {
        if let cpu = res.cpuPercent {
            meterRow(
                label: "CPU",
                valueText: String(format: "%.0f%%", cpu),
                fraction: min(1, max(0, cpu / 100.0)),
                tone: cpu >= 95 ? Semantic.contextCritical : (cpu >= 85 ? Semantic.contextWarn : accent)
            )
        } else if let load = res.load1m {
            let coresText = res.cpuCount.map { " / \($0) cores" } ?? ""
            statRow(label: "CPU load", valueText: String(format: "%.2f", load) + coresText, tone: Semantic.ink)
        }

        statRow(label: "Memory", valueText: res.memoryPressure.capitalized + (res.memorySummaryText.map { " · " + $0 } ?? ""),
                tone: pressureTone(res.memoryPressure))

        if let gpu = res.gpuPercent {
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
        } else if res.thermal == "nominal" {
            statRow(label: "Thermal", valueText: "Nominal", tone: Semantic.secondaryInk)
        }

        if let swap = res.swapOutMBPerSec, swap >= 1.0 {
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

    // MARK: Jobs

    private func jobCard(_ job: ChatComputeJob) -> some View {
        let expanded = open.contains(job.id)
        return ChatCheckSurface(border: job.isRunning ? accent.opacity(0.35) : nil) {
            HStack(spacing: 6) {
                Button { toggle(job.id, job) } label: {
                    HStack(spacing: 6) {
                        jobMark(job)
                        Text(job.isCheck ? job.checkName : job.displayTitle).font(.system(size: 12, weight: .medium)).foregroundStyle(Semantic.ink)
                            .lineLimit(expanded ? nil : 1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        jobClockOrBadge(job).fixedSize()
                        ChatCheckChevron(expanded: expanded)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(job.displayTitle)
                    .accessibilityLabel("\(job.displayTitle), \(job.statusLabel)").accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if job.canCancel {
                    Button { Task { await compute.cancel(jobID: job.id) } } label: {
                        Image(systemName: "stop.circle").font(.system(size: 13)).foregroundStyle(Semantic.secondaryInk)
                    }.buttonStyle(.plain).disabled(compute.pendingJobs.contains(job.id))
                        .help("Cancel \(job.displayTitle)").accessibilityLabel("Cancel \(job.displayTitle)")
                }
            }
            if job.isQueued {
                Text(job.reason.flatMap { $0.isEmpty ? nil : "Waiting: " + $0 } ?? "Waiting")
                    .font(.system(size: 10.5)).foregroundStyle(Semantic.contextWarn).lineLimit(2)
            } else if job.isFailed, !job.error.isEmpty, !expanded {
                Text(job.error).font(.system(size: 10.5)).foregroundStyle(Semantic.contextCritical).lineLimit(2)
            } else {
                Text("\(job.isCheck ? job.checkKind : ChatComputeJob.kindTitle(job.kind)) · \(job.statusLabel)")
                    .font(.system(size: 10.5)).foregroundStyle(job.isFailed ? Semantic.contextCritical : Semantic.secondaryInk).lineLimit(1)
            }
            if expanded { jobDetail(job) }
        }
    }

    @ViewBuilder private func jobMark(_ job: ChatComputeJob) -> some View {
        switch job.status {
        case "running": Circle().fill(Color.green).frame(width: 7, height: 7)
        case "cancelling": ProgressView().controlSize(.mini).scaleEffect(0.65).frame(width: 10, height: 10)
        case "queued": Circle().strokeBorder(Semantic.secondaryInk, lineWidth: 1.2).frame(width: 7, height: 7)
        default: Image(systemName: ChatComputeJob.kindIcon(job.kind)).font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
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

    private func toggle(_ id: String, _ job: ChatComputeJob?) {
        if open.remove(id) == nil {
            open.insert(id)
            if let job { loadLog(job) }
        }
    }

    /// A foreground job's output went straight to whoever ran it.
    private func loadLog(_ job: ChatComputeJob) {
        guard !job.foreground else { return }
        Task { await compute.loadLog(jobID: job.id) }
    }

    private func jobDetail(_ job: ChatComputeJob) -> some View {
        let log = compute.logs[job.id]
        let isLoadingLog = compute.loadingLogs.contains(job.id)
        return VStack(alignment: .leading, spacing: 6) {
            if !job.cwd.isEmpty {
                Text((job.cwd as NSString).abbreviatingWithTildeInPath).font(.system(size: 10.5))
                    .foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.middle).help(job.cwd)
            }
            if !job.error.isEmpty {
                Text(job.error).font(.system(size: 11)).foregroundStyle(Semantic.contextCritical)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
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

            if job.foreground {
                Text("Its output went to the agent that ran it.").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
            } else {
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
    }

    private func logPlaceholderOrText(job: ChatComputeJob, log: ChatComputeLog?, loading: Bool) -> (text: String, isPlaceholder: Bool) {
        if let text = log?.output, !text.isEmpty { return (text, false) }
        if loading { return ("Reading output…", true) }
        if job.isQueued { return ("Not started yet.", true) }
        return (job.isRunning ? "No output yet." : "No output kept.", true)
    }
}

/// The card every row in Checks sits on.
private struct ChatCheckSurface<Content: View>: View {
    var border: Color? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 5) { content }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous).fill(Semantic.cardFill))
            .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                .strokeBorder(border ?? Semantic.hairline, lineWidth: border == nil ? 0.5 : 1))
    }
}

private struct ChatCheckChevron: View {
    var expanded = false
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
            .rotationEffect(.degrees(expanded ? 90 : 0)).accessibilityHidden(true)
    }
}

/// One check: what it looked at and what it came to.
private struct ChatCheckCard<Detail: View>: View {
    let row: ChatCheckList.Row
    let token: String
    let expanded: Bool
    let show: (URL) -> Void
    let toggle: () -> Void
    @ViewBuilder var detail: Detail
    @State private var result: ChatCheckResult?

    var body: some View {
        ChatCheckSurface {
            Button {
                if let report = row.report, opens { show(report) } else { toggle() }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(verbatim: row.title).font(.system(size: 12, weight: .medium)).foregroundStyle(Semantic.ink)
                            .lineLimit(1).truncationMode(.head)
                        Spacer(minLength: 4)
                        Text(verdict).font(.system(size: 11, weight: .medium)).foregroundStyle(tone).fixedSize()
                        ChatCheckChevron(expanded: expanded && !opens)
                    }
                    Text(verbatim: caption).font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(1).truncationMode(.middle)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!opens && row.job == nil)
                .help(row.report?.deletingLastPathComponent().path ?? row.title)
                .accessibilityLabel("\(row.title), \(verdict)").accessibilityHint(opens ? "Opens the report" : "Shows the run’s details")
            if expanded, !opens { detail }
        }
        .task(id: "\(token)|\(row.id)") {
            guard let report = row.report else { result = .missing; return }
            result = await ChatEvidenceReader.shared.result(at: report, since: row.job.map { $0.started ?? .infinity })
        }
    }

    private var opens: Bool { result != nil && result != .missing }

    /// The report's word where there is one. Without it the run never got as
    /// far as a verdict, which is not the same as finding a problem.
    private var verdict: String {
        guard let result else { return "" }
        if let text = result.text { return text }
        guard let job = row.job else { return "Report removed" }
        if job.isCheck, job.status == "failed" { return job.exitCode == 3 ? "Checker crashed" : "No result" }
        return job.status == "succeeded" ? "No report" : job.statusLabel
    }

    private var tone: Color {
        switch result {
        case .report("FAIL", _, _): Semantic.contextCritical
        case .report("CLEAN", _, _): Color.green
        case .report, .unreadable: Semantic.contextWarn
        default: row.job?.isFailed == true ? Semantic.contextWarn : Semantic.secondaryInk
        }
    }

    private var caption: String {
        var parts = [row.job?.checkKind ?? "Report"]
        if let input = row.input { parts.append(input) }
        if row.runs > 1 { parts.append("\(row.runs) runs") }
        if let ended = row.job?.ended { parts.append(Date(timeIntervalSince1970: ended).formatted(.relative(presentation: .named, unitsStyle: .abbreviated))) }
        return parts.joined(separator: " · ")
    }
}
