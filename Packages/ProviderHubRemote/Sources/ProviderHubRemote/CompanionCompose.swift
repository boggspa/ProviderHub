import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
import UIKit
#endif

public struct RemoteDraftAttachment: Equatable, Identifiable {
    public var id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    public var name: String
    public var data: Data
}

enum RemoteControlFailure: LocalizedError {
    case rejected(String)
    var errorDescription: String? { if case .rejected(let text) = self { return text }; return nil }
}

extension CompanionModel {
    public var extendedControlsAvailable: Bool { store.panel("extensionVersion").int >= 2 }
    public var remoteWorkspaces: [RemoteValue] { store.panel("options")["workspaces"].rows }

    @MainActor
    public func performControl(_ action: String, _ arguments: [String: RemoteValue] = [:], chat: String? = nil) async throws -> RemoteValue {
        guard isConnected else { throw RemoteControlFailure.rejected("Reconnect to your Mac first") }
        let id = UUID().uuidString
        var command = RemoteCommand(method: "chat.control", requestId: id, chat: chat ?? selectedChatID)
        command.action = action; command.arguments = arguments
        return try await withCheckedThrowingContinuation { continuation in
            pendingControls[id] = continuation
            link?.send(command)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                self?.pendingControls.removeValue(forKey: id)?.resume(throwing: RemoteControlFailure.rejected("The Mac did not acknowledge this action. Reconnect and inspect before retrying."))
            }
        }
    }

    @MainActor
    public func refreshRemoteOptions() async {
        guard store.panel("extensionVersion").int >= 2 else { return }
        do {
            let options = try await performControl("remote_options")
            if options["version"].int >= 3 {
                var rows: [RemoteValue] = []
                var offset = 0
                while true {
                    let page = try await performControl("remote_models", ["offset": .number(Double(offset))])
                    rows += page["models"].rows
                    guard page["nextOffset"] != .null else { break }
                    guard page["nextOffset"].int > offset else { throw RemoteControlFailure.rejected("Model catalogue changed; refresh again") }
                    offset = page["nextOffset"].int
                }
                if fullModelCatalogue != rows { fullModelCatalogue = rows }
            }
        } catch { composeNotice = error.localizedDescription }
    }

    @MainActor
    public func createRemoteChat(choice: String, workspace: String, effort: String = "") async throws {
        let result = try await performControl("remote_create", ["choice": .string(choice), "workspace": .string(workspace), "effort": .string(effort)])
        let id = result["chat"].text
        guard !id.isEmpty else { throw RemoteControlFailure.rejected("The Mac did not return a new chat") }
        store.clearNotices()
        selectedChatID = id
        select(id)
    }

    /// Asks the Mac for the page before the phone's first row. The Mac
    /// acknowledges before the page reaches the delta stream, so loading lasts
    /// until its rows land, or five seconds without them: the transcript's top
    /// row keeps its spinner until then and no page is asked for twice. One
    /// that ends with the first row unchanged failed, and that row offers to
    /// try again, so the composer says nothing of it.
    @MainActor
    public func loadOlder() async {
        guard !historyLoading, store.hasOlder, let first = store.visibleEntries.first else { return }
        historyLoading = true
        defer { historyLoading = false }
        guard (try? await performControl("remote_history", ["before": .string(first.id)])) != nil else { return }
        let deadline = Date().addingTimeInterval(5)
        while isConnected, store.hasOlder, store.visibleEntries.first?.id == first.id, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    public func addAttachment(name: String, data: Data) throws {
        guard let chat = selectedChatID else { throw RemoteControlFailure.rejected("Choose a chat first") }
        let current = attachmentDrafts[chat] ?? []
        guard !data.isEmpty, data.count <= 8 * 1024 * 1024, current.count < 8,
              current.reduce(data.count, { $0 + $1.data.count }) <= 20 * 1024 * 1024 else {
            throw RemoteControlFailure.rejected("Attach up to eight files, 8 MiB each and 20 MiB total")
        }
        attachmentDrafts[chat] = current + [RemoteDraftAttachment(name: name, data: data)]
    }

    /// Read the file while the provider's temporary URL is valid, with the
    /// same single-file limit as the upload. Never resolve a web URL as a file.
    private static func droppedFile(_ url: URL, suggestedName: String? = nil) throws -> RemoteDraftAttachment {
        guard url.isFileURL else { throw RemoteControlFailure.rejected("Choose a local file") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        let limit = 8 * 1024 * 1024
        guard info.isRegularFile == true, (info.fileSize ?? 0) <= limit else {
            throw RemoteControlFailure.rejected("Choose a file no larger than 8 MiB")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        var name = suggestedName.map { ($0 as NSString).lastPathComponent } ?? url.lastPathComponent
        if (name as NSString).pathExtension.isEmpty, !url.pathExtension.isEmpty { name += "." + url.pathExtension }
        return RemoteDraftAttachment(name: name, data: data)
    }

    static func supportsAttachmentDrop(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
    }

    @MainActor
    func acceptAttachmentDrop(_ providers: [NSItemProvider], chat: String) -> Bool {
        let items = providers.filter(Self.supportsAttachmentDrop)
        guard isConnected, selectionBound, selectedChatID == chat, extendedControlsAvailable,
              !attachmentSending, !items.isEmpty else { return false }
        guard items.count + (attachmentDrafts[chat]?.count ?? 0) <= 8 else {
            composeNotice = "Attach up to eight files"; return true
        }
        Task { @MainActor in
            for provider in items {
                do {
                    let attachment: RemoteDraftAttachment = try await withCheckedThrowingContinuation { continuation in
                        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                                continuation.resume(with: Result {
                                    if let error { throw error }
                                    let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                                    guard let url else { throw RemoteControlFailure.rejected("Could not read the dropped file") }
                                    return try Self.droppedFile(url)
                                })
                            }
                        } else {
                            let suggestedName = provider.suggestedName
                            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, error in
                                continuation.resume(with: Result {
                                    if let error { throw error }
                                    guard let url else { throw RemoteControlFailure.rejected("Could not read the dropped image") }
                                    return try Self.droppedFile(url, suggestedName: suggestedName)
                                })
                            }
                        }
                    }
                    guard selectedChatID == chat, !attachmentSending else { return }
                    try addAttachment(name: attachment.name, data: attachment.data)
                } catch { if selectedChatID == chat { composeNotice = error.localizedDescription } }
            }
        }
        return true
    }

    public func removeAttachment(_ id: String, chat: String) {
        attachmentDrafts[chat]?.removeAll { $0.id == id }
        if isConnected && chat == selectedChatID {
            Task { @MainActor in _ = try? await performControl("remote_upload_drop", ["upload": .string(id)], chat: chat) }
        }
    }

    @MainActor
    func upload(_ file: RemoteDraftAttachment, chat: String) async throws -> String {
        let digest = SHA256.hash(data: file.data).map { String(format: "%02x", $0) }.joined()
        let begin = try await performControl("remote_upload_begin", ["upload": .string(file.id), "name": .string(file.name),
            "size": .number(Double(file.data.count)), "sha256": .string(digest)], chat: chat)
        var offset = begin["offset"].int
        guard offset >= 0, offset <= file.data.count else { throw RemoteControlFailure.rejected("Invalid upload offset") }
        while offset < file.data.count {
            try Task.checkCancellation()
            let end = min(file.data.count, offset + 18 * 1024)
            uploadProgress = "Uploading \(file.name) · \(offset * 100 / file.data.count)%"
            let reply = try await performControl("remote_upload_chunk", ["upload": .string(file.id), "offset": .number(Double(offset)),
                "data": .string(file.data.subdata(in: offset..<end).base64EncodedString())], chat: chat)
            guard reply["offset"].int == end else { throw RemoteControlFailure.rejected("The Mac rejected an attachment chunk") }
            offset = end
        }
        _ = try await performControl("remote_upload_finish", ["upload": .string(file.id)], chat: chat)
        return file.id
    }

    @MainActor
    public func sendWithAttachments(toBlackboard: Bool = false, steer: Bool = false) async {
        guard !attachmentSending, let chat = selectedChatID else { return }
        let files = attachmentDrafts[chat] ?? []
        guard !files.isEmpty else { return }
        let text = draft
        // Resolve the chips against the roster the person addressed when they
        // pressed Send. Uploads can outlast a Team rename; chips resolved after
        // them could come back empty and widen the send to the whole Team,
        // where the original ones are refused by the Mac as stale.
        let chips: [CompanionMentionChip] = toBlackboard ? [] : mentionChips(in: text)
        attachmentSending = true; composeNotice = ""; store.clearNotices()
        defer { attachmentSending = false; uploadProgress = "" }
        do {
            var tokens: [RemoteValue] = []
            for file in files { tokens.append(.string(try await upload(file, chat: chat))) }
            var arguments: [String: RemoteValue] = toBlackboard ? ["uploads": .array(tokens)] : ["uploads": .array(tokens), "text": .string(text)]
            if steer && !toBlackboard { arguments["steer"] = .bool(true) }
            if !chips.isEmpty {
                arguments["mentions"] = .array(chips.map { chip in
                    .object(["id": .string(chip.id), "name": .string(chip.name), "route": .string(chip.route),
                             "start": .number(Double(chip.start)), "length": .number(Double(chip.length))])
                })
            }
            _ = try await performControl(toBlackboard ? "remote_board_attach" : "remote_send", arguments, chat: chat)
            let sent = Set(files.map(\.id))
            attachmentDrafts[chat]?.removeAll { sent.contains($0.id) }
            if !toBlackboard, selectedChatID == chat && draft == text { draft = "" }
        } catch { composeNotice = error.localizedDescription }
    }
}

struct CompanionWorkspacePicker: View {
    let rows: [RemoteValue]
    let selected: String
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    var body: some View {
        NavigationStack {
            List(rows.filter { RemoteWorkspaceChoice.matches($0, query: search) }, id: \.self) { folder in
                Button {
                    choose(folder["path"].text); dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(RemoteWorkspaceChoice.label(folder))
                            if folder["path"].text != RemoteWorkspaceChoice.noFolder {
                                Text(folder["path"].text).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        Spacer()
                        if folder["path"].text == selected { Image(systemName: "checkmark") }
                    }
                }
            }.searchable(text: $search, prompt: "Search folders").navigationTitle("Choose folder")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

struct CompanionNewChat: View {
    var model: CompanionModel
    @Environment(\.dismiss) private var dismiss
    @State private var choice = ""
    @State private var workspace = ""
    @State private var creating = false
    @State private var notice = ""
    @State private var effort = ""
    @State private var pickingModel = false
    @State private var pickingFolder = false
    var body: some View {
        let folders = model.remoteWorkspaces
        NavigationStack {
            Form {
                Section("Model and account") {
                    Button { pickingModel = true } label: {
                        HStack { Text(model.models.first(where: { $0["id"].text == choice })?["label"].text ?? "Choose a model"); Spacer(); Text(effort).foregroundStyle(.secondary); Image(systemName: "chevron.right").font(.caption) }
                    }.buttonStyle(.plain)
                        .sheet(isPresented: $pickingModel) {
                            CompanionRoutePicker(model: model, initialChoiceID: choice, initialEffort: effort) { row, selectedEffort in
                                choice = row["id"].text; effort = selectedEffort; pickingModel = false
                            }
                        }
                }
                Section("Workspace on your Mac") {
                    Button { pickingFolder = true } label: {
                        Label(workspace.isEmpty ? "Choose folder" : RemoteWorkspaceChoice.name(workspace), systemImage: "folder")
                    }.sheet(isPresented: $pickingFolder) {
                        CompanionWorkspacePicker(rows: folders, selected: workspace) { workspace = $0 }
                    }
                    if !workspace.isEmpty, workspace != RemoteWorkspaceChoice.noFolder { Text(workspace).font(.caption).textSelection(.enabled) }
                    Text("The new chat starts with Manual approvals. Execution and files stay on your Mac.").font(.caption)
                }
                if !model.extendedControlsAvailable { Text("Update the Mac host to enable creating chats remotely.") }
                if !notice.isEmpty { Text(notice).foregroundStyle(CompanionTheme.yolo) }
            }
            .navigationTitle("New chat")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(creating) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(creating ? "Creating…" : "Create") {
                        creating = true
                        Task { @MainActor in
                            do { try await model.createRemoteChat(choice: choice, workspace: workspace, effort: effort); dismiss() }
                            catch { notice = error.localizedDescription }
                            creating = false
                        }
                    }.disabled(creating || choice.isEmpty || workspace.isEmpty || !model.extendedControlsAvailable)
                }
            }
        }.task {
            choice = model.configuration["choice"].text.isEmpty ? model.models.first?["id"].text ?? "" : model.configuration["choice"].text
            workspace = model.configuration["workspace"].text.isEmpty ? model.remoteWorkspaces.first?["path"].text ?? "" : model.configuration["workspace"].text
            await model.refreshRemoteOptions()
            if choice.isEmpty { choice = model.models.first?["id"].text ?? "" }
            if workspace.isEmpty { workspace = model.remoteWorkspaces.first?["path"].text ?? "" }
        }
    }
}
