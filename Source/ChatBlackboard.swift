import AppKit
import SwiftUI

/// The Team Blackboard, drawn in the Team inspector pane and in its own window.
/// The worker owns the board (chat_blackboard.py); these views render its
/// latest snapshot and send user posts, removals and attachments back.
struct ChatBlackboardSection: View {
    @ObservedObject var model: ChatModel
    @ObservedObject var board: ChatBlackboardModel
    @State private var expanded = false
    var chat: String
    init(model: ChatModel, chat: String) { self.model = model; board = model.blackboard; self.chat = chat }
    /// Message attachments appear on the board; a new one asks for a fresh snapshot.
    private var messageFiles: Int { model.entries.reduce(0) { $0 + ($1.kind == "user" ? $1.attachments?.count ?? 0 : 0) } }
    var body: some View {
        let state = board.state(chat)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button { expanded.toggle() } label: {
                    Label("Blackboard", systemImage: expanded ? "chevron.down" : "chevron.right")
                }.buttonStyle(.plain).labelStyle(ChatInspectorSectionLabel()).accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if let snapshot = state.snapshot {
                    Text("\(snapshot.posts.count)/\(snapshot.limits.posts)").font(.system(size: 10.5)).foregroundStyle(.secondary)
                        .help("Posts on this chat's board")
                }
                Spacer(minLength: 0)
                if state.request != nil { ChatSharedSpinner(accent: HubTheme.Semantic.secondaryInk, size: 10) }
                Button { ChatBlackboardWindows.shared.show(model: model, chat: chat) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 11))
                }.buttonStyle(.plain).foregroundStyle(HubTheme.Semantic.secondaryInk)
                    .help("Open the Blackboard window").accessibilityLabel("Open Blackboard window")
            }
            if expanded {
            Text("Pinned facts, decisions and files every member and you can refer to. Posts are reference notes, not verified facts.")
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
            if let snapshot = state.snapshot {
                if snapshot.posts.isEmpty {
                    Text("No posts yet.").font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                ForEach(snapshot.latest) { post in
                    ChatBlackboardPostCard(model: model, chat: chat, post: post)
                }
                if snapshot.posts.count > snapshot.latest.count {
                    Button("Show all \(snapshot.posts.count) posts") { ChatBlackboardWindows.shared.show(model: model, chat: chat) }
                        .buttonStyle(.link).font(.system(size: 11.5))
                }
            } else if state.notice.isEmpty {
                ChatInspectorLoading(text: "Loading…")
            }
            ChatBlackboardComposer(model: model, chat: chat)
            }
            if !state.notice.isEmpty {
                Text(state.notice).font(.system(size: 11.5)).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(14)
        .dropDestination(for: URL.self) { urls, _ in model.attachToBlackboard(chat, urls: urls); return !urls.isEmpty }
        .task(id: chat + (model.connected ? "|on" : "|off")) { model.refreshBlackboard(chat) }
        .onChange(of: messageFiles) { _, _ in model.refreshBlackboard(chat) }
    }
}

/// Files remain visible when the independently collapsible post board closes.
struct ChatBlackboardFilesSection: View {
    @ObservedObject var model: ChatModel
    @ObservedObject var board: ChatBlackboardModel
    @State private var expanded = true
    var chat: String
    init(model: ChatModel, chat: String) { self.model = model; board = model.blackboard; self.chat = chat }
    var body: some View {
        let state = board.state(chat)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button { expanded.toggle() } label: {
                    Label("Images & attachments", systemImage: expanded ? "chevron.down" : "chevron.right")
                }.buttonStyle(.plain).labelStyle(ChatInspectorSectionLabel()).accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if let snapshot = state.snapshot {
                    Text("\(snapshot.attachments.count)").font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button { model.chooseBlackboardFiles(chat) } label: { Image(systemName: "plus").font(.system(size: 11, weight: .medium)) }
                    .buttonStyle(.plain).foregroundStyle(HubTheme.Semantic.secondaryInk)
                    .help("Add files").accessibilityLabel("Add images or attachments")
            }
            if expanded {
                if let snapshot = state.snapshot {
                    if snapshot.attachments.isEmpty && snapshot.inspected.isEmpty {
                        Text("Drop images or files here. Message attachments appear here too.")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    } else if !snapshot.attachments.isEmpty {
                        ChatBlackboardAttachments(model: model, chat: chat, snapshot: snapshot, compact: true)
                        if snapshot.attachments.count > ChatSharedBlackboardTileLayout.limit {
                            Button("Show all \(snapshot.attachments.count) attachments") { ChatBlackboardWindows.shared.show(model: model, chat: chat) }
                                .buttonStyle(.link).font(.system(size: 11.5))
                        }
                    }
                    if !snapshot.inspected.isEmpty {
                        ChatInspectedImages(model: model, images: snapshot.inspected, compact: true)
                    }
                } else { ChatInspectorLoading(text: "Loading…") }
            }
        }
        .padding(14)
        .dropDestination(for: URL.self) { urls, _ in model.attachToBlackboard(chat, urls: urls); return !urls.isEmpty }
        // A new view_image row adds or updates an Inspected tile.
        .onChange(of: ChatInspectedImages.viewCount(model.entries)) { _, _ in model.refreshBlackboard(chat) }
    }
}

/// Every post grouped by category, and the full attachments grid.
struct ChatBlackboardBoard: View {
    @ObservedObject var model: ChatModel
    @ObservedObject var board: ChatBlackboardModel
    var chat: String
    init(model: ChatModel, chat: String) { self.model = model; board = model.blackboard; self.chat = chat }
    var body: some View {
        let state = board.state(chat)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "pin").foregroundStyle(.secondary)
                Text(model.chats.first { $0.id == chat }?.title ?? "Blackboard").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                if let snapshot = state.snapshot {
                    Text("\(snapshot.posts.count)/\(snapshot.limits.posts) posts · " +
                         ByteCountFormatter.string(fromByteCount: Int64(snapshot.limits.usedBytes), countStyle: .file) + " of " +
                         ByteCountFormatter.string(fromByteCount: Int64(snapshot.limits.boardBytes), countStyle: .file))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if state.request != nil { ProgressView().controlSize(.mini) }
                Button { model.refreshBlackboard(chat) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).help("Refresh").accessibilityLabel("Refresh Blackboard")
            }.padding(.horizontal, 18).padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let snapshot = state.snapshot {
                        if snapshot.posts.isEmpty {
                            Text("No posts yet. Team members pin facts, decisions and risks here; you can post below.")
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        ForEach(snapshot.groups, id: \.category) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(ChatBlackboardSnapshot.title(group.category) + " · \(group.posts.count)")
                                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(ChatBlackboardPostCard.tint(group.category))
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 10, alignment: .top)], alignment: .leading, spacing: 10) {
                                    ForEach(group.posts) { post in ChatBlackboardPostCard(model: model, chat: chat, post: post) }
                                }
                            }
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Attachments · \(snapshot.attachments.count)").font(.system(size: 12, weight: .semibold))
                                Spacer()
                                Button { model.chooseBlackboardFiles(chat) } label: { Label("Add files", systemImage: "paperclip") }.controlSize(.small)
                            }
                            if snapshot.attachments.isEmpty {
                                Text("Files attached to messages appear here automatically. Drop files or add links to pin more.")
                                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                            } else {
                                ChatBlackboardAttachments(model: model, chat: chat, snapshot: snapshot, compact: false)
                            }
                            if snapshot.omittedAttachments > 0 {
                                Text("\(snapshot.omittedAttachments) older message attachments are not listed.").font(.system(size: 10.5)).foregroundStyle(.secondary)
                            }
                        }
                        if !snapshot.inspected.isEmpty {
                            ChatInspectedImages(model: model, images: snapshot.inspected, compact: false)
                        }
                    } else if state.notice.isEmpty {
                        ProgressView().controlSize(.small)
                    }
                    if !state.notice.isEmpty {
                        Text(state.notice).font(.system(size: 11.5)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            ChatBlackboardComposer(model: model, chat: chat).padding(14)
        }
        .frame(minWidth: 420, minHeight: 360)
        .dropDestination(for: URL.self) { urls, _ in model.attachToBlackboard(chat, urls: urls); return !urls.isEmpty }
        .task(id: chat + (model.connected ? "|on" : "|off")) { model.refreshBlackboard(chat) }
        .onChange(of: ChatInspectedImages.viewCount(model.entries)) { _, _ in model.refreshBlackboard(chat) }
    }
}

/// One post: author in the provider's accent, key, category, time and body.
struct ChatBlackboardPostCard: View {
    @ObservedObject var model: ChatModel
    var chat: String
    var post: ChatBlackboardPost
    @State private var expanded = false
    private typealias Semantic = HubTheme.Semantic
    private var accent: Color { post.byUser ? Semantic.ink : model.accent(for: post.route) }
    private var verbose: Bool { post.body.count > 160 || post.body.contains("\n") || (post.quote?.excerpt.count ?? 0) > 120 }
    static func tint(_ category: String) -> Color {
        switch category {
        case "decision": .blue
        case "fact": .green
        case "risk": HubTheme.Semantic.contextWarn
        case "do-not-repeat": HubTheme.Semantic.contextCritical
        default: HubTheme.Semantic.secondaryInk
        }
    }
    var body: some View {
        ChatSharedBlackboardPost(author: post.authorName, key: post.key, text: post.body, category: post.category,
            quote: post.quote?.excerpt ?? "", quoteAuthor: post.quote.map { $0.author + " · " + ($0.tool ?? $0.kind) } ?? "",
            updated: post.updatedDate, accent: accent, ink: Semantic.ink, secondary: Semantic.secondaryInk,
            fill: Semantic.cardFill, rim: Semantic.hairline) {
                if post.byUser { Image(systemName: "person.fill").font(.system(size: 8)) }
                else { ChatProviderIcon(presentation: model.models.first { $0.route == post.route }?.presentation, size: 10) }
            }
        .contextMenu {
            Button("Copy") {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(post.key + ": " + post.body, forType: .string)
            }
            Button("Remove from Blackboard", role: .destructive) { model.removeBlackboardPost(chat, post: post.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(verbose ? "Click to expand or collapse" : "")
    }
}

/// The user's post field. Keys are optional; the body seeds one when blank.
struct ChatBlackboardComposer: View {
    @ObservedObject var model: ChatModel
    @ObservedObject var board: ChatBlackboardModel
    var chat: String
    @State private var key = ""
    @State private var text = ""
    @State private var category = "note"
    @State private var link = ""
    @State private var linking = false
    @State private var pending: String?
    init(model: ChatModel, chat: String) { self.model = model; board = model.blackboard; self.chat = chat }
    private var bytes: Int { text.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count }
    private var limit: Int { board.state(chat).snapshot?.limits.bodyBytes ?? 1500 }
    private var canPost: Bool {
        model.connected && board.state(chat).request == nil && bytes > 0 && bytes <= limit
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("key (optional)", text: $key).textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
                Picker("Category", selection: $category) {
                    ForEach(ChatBlackboardSnapshot.categories, id: \.self) { Text(ChatBlackboardSnapshot.label($0)).tag($0) }
                }.labelsHidden().pickerStyle(.menu).fixedSize()
            }
            TextField("Pin a fact, decision or risk for the Team…", text: $text, axis: .vertical)
                .textFieldStyle(.roundedBorder).font(.system(size: 12)).lineLimit(1...5)
                .onSubmit { post() }
            HStack(spacing: 8) {
                Button { model.chooseBlackboardFiles(chat) } label: { Image(systemName: "paperclip") }
                    .buttonStyle(.plain).help("Add files to the Blackboard").accessibilityLabel("Add files to Blackboard")
                Button { linking.toggle() } label: { Image(systemName: "link") }
                    .buttonStyle(.plain).help("Add a link to the Blackboard").accessibilityLabel("Add link to Blackboard")
                Spacer(minLength: 0)
                if bytes > limit * 4 / 5 {
                    Text("\(bytes)/\(limit)").font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(bytes > limit ? HubTheme.Semantic.contextCritical : HubTheme.Semantic.secondaryInk)
                }
                Button("Post") { post() }.controlSize(.small).disabled(!canPost)
                    .keyboardShortcut(.return, modifiers: .command)
            }
            if linking {
                HStack(spacing: 6) {
                    TextField("https://…", text: $link).textFieldStyle(.roundedBorder).font(.system(size: 11.5)).onSubmit { addLink() }
                    Button("Add") { addLink() }.controlSize(.small).disabled(link.trimmingCharacters(in: .whitespaces).isEmpty || !model.connected)
                }
            }
        }
        .onChange(of: board.state(chat).settled) { _, settled in
            guard let settled, settled == pending else { return }
            pending = nil
            guard board.state(chat).settledOK else { return }
            if linking && !link.isEmpty && text.isEmpty { link = ""; linking = false } else { key = ""; text = "" }
        }
    }
    private func post() {
        guard canPost else { return }
        pending = model.postToBlackboard(chat, key: key, body: text, category: category)
    }
    private func addLink() {
        pending = model.linkToBlackboard(chat, url: link)
    }
}

/// Board files and links: up to two scrolling rows in the inspector, a grid in
/// the window. Links and every file kind share one tile size, so they share
/// the rows too.
struct ChatBlackboardAttachments: View {
    @ObservedObject var model: ChatModel
    var chat: String
    var snapshot: ChatBlackboardSnapshot
    var compact: Bool
    var body: some View {
        if compact {
            ChatSharedBlackboardTiles(items: snapshot.attachments, id: \.id) { file in
                ChatBlackboardTile(model: model, chat: chat, file: file, directory: snapshot.thumbnails, compact: true)
            }
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                ForEach(snapshot.attachments) { file in
                    ChatBlackboardTile(model: model, chat: chat, file: file, directory: snapshot.thumbnails, compact: false)
                }
            }
        }
    }
}

private struct ChatBlackboardTile: View {
    @ObservedObject var model: ChatModel
    var chat: String
    var file: ChatBlackboardFile
    var directory: String
    var compact: Bool
    @State private var image: NSImage?
    private typealias Semantic = HubTheme.Semantic
    private var width: CGFloat { compact ? 92 : 150 }
    private var height: CGFloat { compact ? 54 : 92 }
    private var glyph: String {
        switch file.kind {
        case "url": "link"; case "video": "film"; case "audio": "waveform"; case "image": "photo"
        case "pdf": "doc.richtext"; default: ChatAttachmentStrip.glyph(for: file.name)
        }
    }
    private var detail: String {
        if file.kind == "url" { return URL(string: file.url ?? "")?.host ?? "Link" }
        return ChatAttachmentStrip.size(file.size) + (file.source == "message" ? " · message" : "")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button(action: open) { preview }.buttonStyle(.plain).help(file.url ?? file.name)
            Text(file.name).font(.system(size: 10.5)).foregroundStyle(Semantic.ink).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 3) {
                // Attribution: a member's provider mark and name, or "You".
                if !file.byUser {
                    ChatProviderIcon(presentation: model.models.first { $0.route == file.route }?.presentation, size: 10)
                    Text(file.authorName ?? "Member").foregroundStyle(model.accent(for: file.route ?? ""))
                    Text("·").foregroundStyle(Semantic.secondaryInk)
                }
                Text(detail).foregroundStyle(Semantic.secondaryInk)
            }.font(.system(size: 9.5)).lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
        .help(file.byUser ? file.name : file.name + " · added by " + (file.authorName ?? "a member"))
        .contextMenu {
            Button("Open") { open() }
            if let path = file.path {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            }
            if let url = file.url {
                Button("Copy Link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url, forType: .string) }
            }
            if file.removable {
                Button("Remove from Blackboard", role: .destructive) { model.detachFromBlackboard(chat, attachment: file.id) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Blackboard \(file.kind): \(file.name)")
        .task(id: file.id) {
            guard let path = file.path else { return }
            image = await ChatBlackboardThumbnails.load(path: path, kind: file.kind, id: file.id, directory: directory)
        }
    }
    @ViewBuilder private var preview: some View {
        ZStack {
            RoundedRectangle(cornerRadius: HubTheme.Radius.row).fill(Semantic.cardFill)
            if let image {
                if file.kind == "audio" {
                    Image(nsImage: image).renderingMode(.template).resizable().foregroundStyle(Semantic.secondaryInk).padding(.horizontal, 6)
                } else {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: file.kind == "pdf" ? .fit : .fill)
                }
            } else {
                Image(systemName: glyph).font(.system(size: compact ? 16 : 22)).foregroundStyle(Semantic.secondaryInk)
            }
            if file.kind == "video" {
                Image(systemName: "play.circle.fill").font(.system(size: compact ? 14 : 20)).symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.5))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: HubTheme.Radius.row))
        .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row).strokeBorder(Semantic.cardRim, lineWidth: 0.5))
    }
    private func open() {
        if let link = file.url, let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        } else if let path = file.path {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
    }
}

/// Images agents looked at with view_image, listed under the attachments.
/// Each tile shows the live workspace file (a memory-only thumbnail; nothing
/// is copied into the chat) and says when the file changed or vanished after
/// the agent looked.
struct ChatInspectedImages: View {
    @ObservedObject var model: ChatModel
    var images: [ChatInspectedImage]
    var compact: Bool
    /// Recorded, successful view_image rows; a change asks for a fresh snapshot.
    static func viewCount(_ entries: [ChatEntry]) -> Int {
        entries.reduce(0) { $0 + ($1.kind == "tool" && $1.tool == "view_image" && $1.recorded == true && !$1.isError ? 1 : 0) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            Text("Inspected by agents · \(images.count)")
                .font(.system(size: compact ? 11 : 12, weight: .semibold))
                .foregroundStyle(compact ? HubTheme.Semantic.secondaryInk : HubTheme.Semantic.ink)
                .help("Images agents looked at with view_image. Tiles show the current file; no copy is kept in the chat.")
            if compact {
                ChatSharedBlackboardTiles(items: images, id: \.id) { image in
                    ChatInspectedImageTile(model: model, image: image, compact: true)
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                    ForEach(images) { image in ChatInspectedImageTile(model: model, image: image, compact: false) }
                }
            }
        }
    }
}

private struct ChatInspectedImageTile: View {
    @ObservedObject var model: ChatModel
    var image: ChatInspectedImage
    var compact: Bool
    @State private var thumbnail: NSImage?
    private typealias Semantic = HubTheme.Semantic
    private var width: CGFloat { compact ? 92 : 150 }
    private var height: CGFloat { compact ? 54 : 92 }
    private var tint: Color {
        image.missing ? Semantic.contextCritical : image.changed ? Semantic.contextWarn : Semantic.secondaryInk
    }
    private var thumbnailKey: String { [image.path, image.status, image.stamp ?? ""].joined(separator: "|") }
    private var content: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button(action: open) { preview }.buttonStyle(.plain).disabled(!image.openable)
            Text(image.name).font(.system(size: 10.5)).foregroundStyle(Semantic.ink).lineLimit(1).truncationMode(.middle)
            caption
        }
    }
    private var caption: some View {
        HStack(spacing: 3) {
            if let route = image.route, !route.isEmpty {
                ChatProviderIcon(presentation: model.models.first { $0.route == route }?.presentation, size: 10)
            }
            if image.changed || image.missing {
                Image(systemName: image.missing ? "questionmark.square.dashed" : "exclamationmark.triangle.fill")
                    .foregroundStyle(tint)
            }
            Text(image.detail).foregroundStyle(tint)
            if let views = image.views, views > 1 { Text("· \(views)×").foregroundStyle(Semantic.secondaryInk) }
        }.font(.system(size: 9.5)).lineLimit(1)
    }
    var body: some View {
        content
        .frame(width: width, alignment: .leading)
        .help(image.help)
        .contextMenu {
            Button("Open") { open() }.disabled(!image.openable)
            Button("Show in Finder") { showInFinder() }.disabled(image.missing)
            Button("Copy Path") { copyPath() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Inspected image: \(image.name), \(image.detail)")
        .accessibilityHint(image.openable ? "Opens the current file" : "")
        .accessibilityAction(named: "Show in Finder") { showInFinder() }
        .accessibilityAction(named: "Copy Path") { copyPath() }
        .task(id: thumbnailKey) {
            guard !image.missing, !image.offline, let stamp = image.stamp, !stamp.isEmpty else { thumbnail = nil; return }
            thumbnail = await ChatBlackboardThumbnails.live(path: image.path, stamp: stamp)
        }
    }
    private var preview: some View {
        ZStack {
            RoundedRectangle(cornerRadius: HubTheme.Radius.row).fill(Semantic.cardFill)
            if let thumbnail {
                Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: image.missing ? "questionmark.square.dashed" : image.offline ? "icloud" : "eye")
                    .font(.system(size: compact ? 16 : 22)).foregroundStyle(Semantic.secondaryInk)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: HubTheme.Radius.row))
        .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row)
            .strokeBorder(image.changed || image.missing ? tint : Semantic.cardRim, style: StrokeStyle(lineWidth: image.changed || image.missing ? 1 : 0.5, dash: [3, 2])))
    }
    private func open() {
        guard image.openable else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: image.path))
    }
    private func showInFinder() {
        guard !image.missing else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: image.path)])
    }
    private func copyPath() {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(image.path, forType: .string)
    }
}
