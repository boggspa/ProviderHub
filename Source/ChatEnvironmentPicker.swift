import AppKit
import SwiftUI
import ProviderHubRemoteCore
import ProviderHubRemoteMac

enum GitHubWorkspace {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    static func repository(_ input: String) throws -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("https://github.com/") { text.removeFirst("https://github.com/".count) }
        if text.hasPrefix("github.com/") { text.removeFirst("github.com/".count) }
        if text.hasSuffix("/") { text.removeLast() }
        if text.hasSuffix(".git") { text.removeLast(4) }
        guard text.utf8.count <= 240,
              text.range(of: #"^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
              ![".", ".."].contains(String(text.split(separator: "/").last ?? "")) else {
            throw Failure("Enter a GitHub repository as owner/name or an HTTPS github.com URL.")
        }
        return text
    }

    final class CloneOperation: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false
        func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
            if process?.isRunning == true { process?.terminate() }
        }
        func start(_ git: Process) throws {
            lock.lock(); defer { lock.unlock() }
            if cancelled { throw CancellationError() }
            try git.run(); process = git
        }
        func finish(_ move: () throws -> Void) throws {
            lock.lock(); defer { lock.unlock() }
            process = nil
            if cancelled { throw CancellationError() }
            try move()
        }
    }

    static func clone(_ repository: String, in parent: URL, operation: CloneOperation = CloneOperation()) throws -> URL {
        let name = try Self.repository(repository)
        let fm = FileManager.default
        let destination = parent.appendingPathComponent(String(name.split(separator: "/").last!), isDirectory: true)
        guard !fm.fileExists(atPath: destination.path) else {
            throw Failure("A folder with this name already exists. Choose its existing checkout or another destination.")
        }
        let stage = parent.appendingPathComponent(".providerhub-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let checkout = stage.appendingPathComponent("checkout", isDirectory: true)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-c", "credential.interactive=false", "clone", "--quiet", "--", "https://github.com/" + name + ".git", checkout.path]
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        git.environment = environment
        git.standardInput = FileHandle.nullDevice; git.standardOutput = FileHandle.nullDevice; git.standardError = FileHandle.nullDevice
        try operation.start(git); git.waitUntilExit()
        try operation.finish {
            guard git.terminationStatus == 0 else {
                throw Failure("Git could not clone this repository. Check the name, connection and your existing GitHub credentials.")
            }
            try fm.moveItem(at: checkout, to: destination)
        }
        return destination
    }
}

private enum AddWorkspaceEnvironment: String, Identifiable { case share, github; var id: Self { self } }

struct ChatEnvironmentPicker: View {
    @ObservedObject var model: ChatModel
    @ObservedObject private var computers = SavedComputers.shared
    @State private var open = false
    @State private var search = ""
    @State private var adding: AddWorkspaceEnvironment?
    @State private var managing = false
    @State private var removal: String?
    @State private var removeAction: (() -> Void)?
    private var current: String { model.selected?.workspace ?? "" }
    private var environment: [String: String]? { model.environment(for: current) }
    private var label: String { environment?["name"] ?? "This Computer" }
    private func matches(_ value: String) -> Bool { search.isEmpty || value.localizedCaseInsensitiveContains(search) }
    private var canChange: Bool { model.connected && !model.busy && !model.branchBusy }
    private func icon(_ kind: String?) -> String {
        switch kind { case "share": "externaldrive.connected.to.line.below"; case "github": "chevron.left.forwardslash.chevron.right"; default: "laptopcomputer" }
    }

    var body: some View {
        Button { search = ""; open = true } label: {
            HStack(spacing: 4) {
                Image(systemName: icon(environment?["kind"]))
                Text(label).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 8))
            }.font(HubTheme.Typography.detail).foregroundStyle(.secondary).contentShape(Rectangle())
        }.buttonStyle(.plain).help(label + " · Commands run on this Mac")
            .accessibilityLabel("Environment: " + label)
            .popover(isPresented: $open, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                menu
            }
            .sheet(item: $adding) { kind in AddEnvironmentForm(model: model, kind: kind, owner: model.selectedID) }
            .sheet(isPresented: $managing) {
                manager
            }
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search environments", text: $search).textFieldStyle(.roundedBorder)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    environmentRows
                }
            }.frame(height: min(230, CGFloat(1 + model.workspaceEnvironments.count + computers.computers.count) * 41))
            Divider()
            Button("Add remote computer…") {
                open = false
                DispatchQueue.main.async {
                    let local = NSApp.mainWindow
                    if let host = SavedComputerWindows.addComputer() { SavedComputerWindows.open(host, localWindow: local) }
                }
            }
            Button("Add mounted share…") { open = false; adding = .share }.disabled(!canChange)
            Button("Add GitHub checkout…") { open = false; adding = .github }.disabled(!canChange)
            if !model.workspaceEnvironments.isEmpty || !computers.computers.isEmpty {
                Button("Manage environments…") { open = false; managing = true }
            }
        }.buttonStyle(.plain).padding(12).frame(width: 320)
    }

    @ViewBuilder private var environmentRows: some View {
        if matches("This Computer") {
            row("This Computer", "Local folders · commands run here", "laptopcomputer", environment == nil) {
                open = false
                if environment != nil {
                    let local = model.recentFolders.first { model.environment(for: $0) == nil && FileManager.default.fileExists(atPath: $0) }
                    model.setFolder(local ?? RemoteWorkspaceChoice.noFolder)
                }
            }.disabled(!canChange)
        }
        ForEach(model.workspaceEnvironments, id: \.self) { item in
            let name = item["name"] ?? "", root = item["root"] ?? ""
            if matches(name + " " + root) {
                row(name, (item["kind"] == "share" ? "Shared files" : "GitHub checkout") + " · commands run here", icon(item["kind"]), environment?["root"] == root) {
                    open = false; model.setFolder(root)
                }.disabled(!canChange).help(root)
            }
        }
        ForEach(computers.computers) { host in
            if matches(host.name) {
                row(host.name, "Commands run on " + host.name, "desktopcomputer", false) {
                    open = false
                    DispatchQueue.main.async { SavedComputerWindows.open(host, localWindow: NSApp.mainWindow) }
                }
            }
        }
    }

    private var manager: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Saved environments").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.workspaceEnvironments, id: \.self) { item in
                        managerRow(item["name"] ?? "", item["root"] ?? "") { model.forgetEnvironment(root: item["root"] ?? "") }
                    }
                    ForEach(computers.computers) { host in
                        managerRow(host.name, "Runs on " + host.name) { SavedComputerWindows.forget(host) }
                    }
                }
            }.frame(maxHeight: 260)
            Button("Done") { managing = false }.keyboardShortcut(.defaultAction)
        }.padding(20).frame(width: 400)
            .confirmationDialog("Forget " + (removal ?? "environment") + "?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } })) {
                Button("Forget", role: .destructive) { removeAction?(); removeAction = nil; removal = nil }
                Button("Cancel", role: .cancel) { removeAction = nil; removal = nil }
            } message: { Text("Remove the saved connection from this app. The workspace files and the host’s chats are kept.") }
    }

    private func row(_ name: String, _ description: String, _ icon: String, _ checked: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 19)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).lineLimit(1)
                    Text(description).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if checked { Image(systemName: "checkmark") }
            }.padding(.vertical, 4).contentShape(Rectangle())
        }
    }

    private func managerRow(_ title: String, _ detail: String, forget: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading) { Text(title); Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            Spacer()
            Button("Forget") { removal = title; removeAction = forget }.accessibilityLabel("Forget " + title)
        }
    }
}

private struct AddEnvironmentForm: View {
    @ObservedObject var model: ChatModel
    let kind: AddWorkspaceEnvironment
    let owner: String?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var location = ""
    @State private var notice = ""
    @State private var operation: GitHubWorkspace.CloneOperation?
    private var working: Bool { operation != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(kind == .share ? "Add a mounted share" : "Add a GitHub checkout").font(.headline)
            Text(kind == .share ? "Files stay on the share. Commands run on this Mac." : "Choose an existing checkout or clone a repository. Commands run on this Mac.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Environment name (optional)", text: $name)
            if kind == .share {
                HStack {
                    TextField("smb://server/share", text: $location)
                    Button("Connect in Finder") { mount() }.disabled(location.isEmpty)
                }
                Button("Choose mounted folder…") {
                    guard let url = folder("Choose a folder on the connected share") else { return }
                    guard (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false else {
                        notice = "Choose a folder on a network volume mounted in Finder."; return
                    }
                    register(url)
                }
            } else {
                TextField("github.com repository (owner/name)", text: $location)
                HStack {
                    Button("Use existing checkout…") { if let url = folder("Choose a GitHub checkout") { register(url) } }.disabled(working)
                    Button("Clone into…") { clone() }.disabled(working || location.isEmpty)
                }
            }
            if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            HStack { if working { ProgressView().controlSize(.small); Text("Cloning repository…") }; Spacer(); Button("Cancel") { if let operation { operation.cancel() } else { dismiss() } } }
        }.padding(20).frame(width: 425).interactiveDismissDisabled(working)
    }
    private func folder(_ title: String) -> URL? {
        let panel = NSOpenPanel(); panel.title = title; panel.canChooseDirectories = true; panel.canChooseFiles = false
        return panel.runModal() == .OK ? panel.url : nil
    }
    private func mount() {
        guard let url = URL(string: location.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "smb", url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { notice = "Use smb://server/share. Finder will ask for credentials."; return }
        notice = NSWorkspace.shared.open(url) ? "Once connected, choose the mounted folder." : "Finder could not open this share."
    }
    private func register(_ url: URL) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        model.registerEnvironment(kind: kind.rawValue, name: cleaned.isEmpty ? url.lastPathComponent : cleaned, root: url.path, owner: owner)
        dismiss()
    }
    private func clone() {
        do {
            let repository = try GitHubWorkspace.repository(location)
            guard let parent = folder("Choose where to clone " + repository) else { return }
            let job = GitHubWorkspace.CloneOperation()
            operation = job; notice = ""
            Task { @MainActor in
                do { let url = try await Task.detached { try GitHubWorkspace.clone(repository, in: parent, operation: job) }.value; register(url) }
                catch is CancellationError { notice = "Clone cancelled." }
                catch { notice = error.localizedDescription }
                operation = nil
            }
        } catch { notice = error.localizedDescription }
    }
}
