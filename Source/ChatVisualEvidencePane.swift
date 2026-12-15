import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChatVisualEvidencePane: View {
    let workspace: String
    let latestEntry: String?
    @Binding var selection: URL?
    let outputs: () -> [String]
    @State private var suggestions: [URL] = []
    @State private var revision = UUID()
    @State private var dropTarget = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button("Open…", action: choose).fixedSize().help("Open a visual-verify report or folder")
                    .accessibilityLabel("Open visual-verify report")
                if !suggestions.isEmpty {
                    Menu("From Chat") {
                        ForEach(suggestions, id: \.self) { url in
                            Button { select(url) } label: { Text(verbatim: url.deletingLastPathComponent().path) }
                        }
                    }.menuStyle(.borderlessButton).fixedSize()
                }
                Spacer(minLength: 0)
                if let selection {
                    Button { revision = UUID() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Reload from disk").accessibilityLabel("Reload report")
                    Button { NSWorkspace.shared.activateFileViewerSelecting([selection]) } label: { Image(systemName: "folder") }
                        .help(selection.path).accessibilityLabel("Reveal report in Finder")
                    Button { self.selection = nil } label: { Image(systemName: "xmark.circle") }
                        .help("Close report").accessibilityLabel("Close report")
                }
            }.buttonStyle(.plain).controlSize(.small).padding(12)
            Divider()
            if let selection {
                ChatEvidenceRun(url: selection).id(selection).id(revision)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "photo.stack").font(.system(size: 28, weight: .light)).accessibilityHidden(true)
                    Text("Visual evidence").font(.headline)
                    Text("Choose or drop a visual-verify output folder or report.json to review findings and sheets.")
                    Text("Local only. Nothing is sent to the model or added to the chat.").foregroundStyle(.secondary)
                }.multilineTextAlignment(.center).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(.system(size: 12))
        .contentShape(Rectangle())
        .overlay { if dropTarget { RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 2).padding(4) } }
        .dropDestination(for: URL.self, action: { urls, _ in
            if let url = urls.first, url.isFileURL { select(url) }
            return true
        }, isTargeted: { dropTarget = $0 })
        .onChange(of: latestEntry, initial: true) { _, _ in
            suggestions = ChatVisualEvidence.suggestions(in: outputs(), workspace: workspace)
        }
    }

    private func choose() {
        let picker = NSOpenPanel()
        picker.title = "Choose a visual-verify output folder or report.json"
        picker.canChooseDirectories = true
        picker.canChooseFiles = true
        picker.showsHiddenFiles = true
        picker.allowedContentTypes = [.json]
        picker.directoryURL = selection?.deletingLastPathComponent().deletingLastPathComponent()
            ?? URL(fileURLWithPath: workspace, isDirectory: true)
        if picker.runModal() == .OK, let url = picker.url { select(url) }
    }

    private func select(_ url: URL) {
        selection = url.hasDirectoryPath ? url.appendingPathComponent("report.json", isDirectory: false) : url
        revision = UUID()
    }
}

private struct ChatEvidenceRun: View {
    let url: URL
    @State private var report: ChatVisualEvidence?
    @State private var failure: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let report {
                    summary(report)
                    if let delta = report.baseline { baseline(delta) }
                    provenance(report)
                    if report.sheets.isEmpty { Text("No sheets listed in this report.").foregroundStyle(.secondary) }
                    else { ChatEvidenceSheets(url: url, sheets: report.sheets) }
                    Divider()
                    ChatEvidenceFindings(findings: report.findings)
                } else if let failure {
                    Text(failure).foregroundStyle(.orange).textSelection(.enabled)
                    Text(verbatim: url.path).foregroundStyle(.secondary).textSelection(.enabled)
                } else { ProgressView("Reading report…").controlSize(.small) }
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }.task {
            do {
                let value = try await ChatEvidenceReader.shared.report(at: url)
                if !Task.isCancelled { report = value }
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }

    private func summary(_ report: ChatVisualEvidence) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: String((report.asset?.name ?? "vv " + report.command).prefix(200)))
                .font(.headline).lineLimit(2).textSelection(.enabled)
            if let mesh = report.mesh, let triangles = mesh.triangles, let materials = mesh.materials {
                Text(verbatim: "\(triangles.formatted()) \(triangles == 1 ? "triangle" : "triangles") · \(materials.formatted()) \(materials == 1 ? "material" : "materials")")
                    .foregroundStyle(.secondary)
            }
            if let workflow = report.workflow {
                let stages = [workflow.stage].compactMap { $0 } + (workflow.profiles ?? []).prefix(12)
                if !stages.isEmpty { Text(verbatim: stages.joined(separator: " · ")).foregroundStyle(.secondary) }
            }
            Text(verbatim: report.verdict).bold()
                .foregroundStyle(report.verdict == "FAIL" ? Color.red : report.verdict == "CLEAN" ? Color.primary : Color.orange)
            Text("\(report.summary.fail) fail · \(report.summary.warn) warn · \(report.summary.info) info").monospacedDigit()
            Text("Report only · receipt not checked").font(.caption).foregroundStyle(.secondary)
            ForEach(report.toolWarnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if report.isRigExport {
                Text("Exported skeleton. Check the source .blend for IK constraints, drivers and helper controls.")
                    .foregroundStyle(.secondary)
            }
            if report.partial {
                Label("Incomplete checks", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                ForEach(Array((report.incomplete ?? []).prefix(8).enumerated()), id: \.offset) { _, gap in
                    Text(verbatim: String(gap.what.prefix(300)))
                }
                if (report.incomplete?.count ?? 0) > 8 { Text("More gaps in report.json").foregroundStyle(.secondary) }
            } else if report.verdict == "CLEAN" && !report.isRigExport {
                if report.command == "rig" {
                    Text("No defects detected in the checks run. Review the joints through their full range of motion.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("No defects detected. Visual review still required.").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func baseline(_ delta: ChatVisualEvidence.Delta) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Since baseline").fontWeight(.semibold)
            Text("\(delta.new.count) new · \(delta.fixed.count) fixed · \(delta.remaining) remaining")
            if !delta.new.isEmpty { Text(verbatim: "New: " + delta.new.prefix(4).map(\.code).joined(separator: ", ")) }
            if let worse = delta.worse, !worse.isEmpty {
                Text(verbatim: "Worse (\(worse.count)): " + worse.prefix(4).map(\.code).joined(separator: ", ")).foregroundStyle(.orange)
            }
            if let missing = delta.notRechecked, !missing.isEmpty { Text("\(missing.count) not rechecked").foregroundStyle(.orange) }
            if let unknown = delta.notInBaseline, !unknown.isEmpty { Text("\(unknown.count) outside baseline scope").foregroundStyle(.orange) }
        }.textSelection(.enabled)
    }

    private func provenance(_ report: ChatVisualEvidence) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: url.path)
                Text(verbatim: "vv \(report.version)" + (report.madeAt.map { " · " + $0 } ?? ""))
                if let inputs = report.inputs { Text(verbatim: "Inputs · " + inputs.fingerprint.prefix(128)).monospaced() }
                if let commit = report.toolState?.commit, !commit.isEmpty { Text(verbatim: "Tool · " + commit.prefix(128)).monospaced() }
            }.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
        } label: {
            Text(verbatim: "Provenance · " + url.deletingLastPathComponent().lastPathComponent)
                .lineLimit(1).truncationMode(.middle).help(url.path)
        }.font(.system(size: 11)).foregroundStyle(.secondary)
    }
}

private struct ChatEvidenceSheets: View {
    let url: URL
    let sheets: [ChatVisualEvidence.Sheet]
    @State private var index = 0

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Menu {
                    ForEach(Array(sheets.enumerated()), id: \.element.id) { offset, sheet in
                        Button { index = offset } label: { Text(verbatim: "\(sheet.kind) · \(sheet.name)") }
                    }
                } label: { Text(verbatim: sheets[index].name).lineLimit(1).truncationMode(.middle) }
                .menuStyle(.borderlessButton).accessibilityLabel("Select sheet")
                Button { index = max(0, index - 1) } label: { Image(systemName: "chevron.left") }
                    .disabled(index == 0).accessibilityLabel("Previous sheet")
                Text("\(index + 1)/\(sheets.count)").monospacedDigit().foregroundStyle(.secondary).fixedSize()
                Button { index = min(index + 1, sheets.count - 1) } label: { Image(systemName: "chevron.right") }
                    .disabled(index == sheets.count - 1).accessibilityLabel("Next sheet")
            }.buttonStyle(.plain)
            ChatEvidenceImage(url: url, name: sheets[index].name).id(index)
        }
    }
}

private struct ChatEvidenceImage: View {
    let url: URL
    let name: String
    @State private var image: CGImage?
    @State private var failure: String?

    var body: some View {
        VStack {
            if let image {
                Button {
                    ChatImageViewer.shared.show(NSImage(cgImage: image, size: .zero), named: name)
                } label: {
                    Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 420)
                }.buttonStyle(.plain).help("Open in image viewer").accessibilityLabel("Open \(name) in image viewer")
            } else if let failure { Text(failure).foregroundStyle(.secondary) }
            else { ProgressView().controlSize(.small) }
        }.task {
            do {
                let value = try await ChatEvidenceReader.shared.image(name, beside: url)
                if !Task.isCancelled { image = value }
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}

private struct ChatEvidenceFindings: View {
    let findings: [ChatVisualEvidence.Finding]
    @State private var search = ""
    @State private var filter: ChatVisualEvidence.Finding.Filter?

    var body: some View {
        let matches = findings.indices.filter { index in
            let item = findings[index]
            if let filter, !filter.matches(item) { return false }
            return search.isEmpty || [item.code, item.subject, item.message, item.severity].contains { $0.localizedCaseInsensitiveContains(search) }
        }
        LazyVStack(alignment: .leading, spacing: 8) {
            TextField("Filter findings", text: $search).textFieldStyle(.roundedBorder)
            if let filter {
                Button { self.filter = nil } label: {
                    HStack {
                        Text(verbatim: String(filter.value.prefix(200))).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "xmark.circle")
                    }
                }.buttonStyle(.plain).foregroundStyle(.secondary).help("Clear exact filter")
                    .accessibilityLabel("Clear filter for \(filter.value.prefix(200))")
            }
            if matches.isEmpty { Text("No matching findings.").foregroundStyle(.secondary) }
            if matches.count > 100 { Text("First 100 of \(matches.count) matches").foregroundStyle(.secondary) }
            ForEach(matches.prefix(100), id: \.self) { index in
                let item = findings[index]
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.severity + " · " + item.code).font(.system(size: 11, weight: .semibold, design: .monospaced))
                    if !item.subject.isEmpty { Text(verbatim: String(item.subject.prefix(300))).fontWeight(.medium) }
                    Text(verbatim: String(item.message.prefix(1000)))
                    if let fix = item.fix { Text(verbatim: "Fix: " + fix.prefix(600)).foregroundStyle(.secondary) }
                }.textSelection(.enabled)
                .contextMenu {
                    if !item.subject.isEmpty {
                        Button("Filter by this subject") { filter = .subject(item.subject) }
                    }
                    Button("Filter by this code") { filter = .code(item.code) }
                    if filter != nil || !search.isEmpty {
                        Button("Show all findings") {
                            filter = nil
                            search = ""
                        }
                    }
                }
                Divider()
            }
        }
    }
}
