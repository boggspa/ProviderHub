import AppKit
import SwiftUI

struct ChatFolderList<Label: View>: View {
    static var noFolder: String { "providerhub:no-folder" }
    let current: String
    let folders: [String]
    let choose: () -> Void
    let select: (String) -> Void
    @ViewBuilder var label: () -> Label
    @State private var open = false
    @State private var query = ""
    @FocusState private var searchFocus: Bool

    var body: some View {
        Button { query = ""; open = true } label: { label() }
            .buttonStyle(.plain)
            .popover(isPresented: $open, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Button { open = false; DispatchQueue.main.async { choose() } } label: {
                        SwiftUI.Label("Choose Folder…", systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    TextField("Search folders", text: $query).textFieldStyle(.roundedBorder).focused($searchFocus)
                        .accessibilityLabel("Search folders")
                    Divider()
                    row(Self.noFolder, name: "No Folder", detail: "Start from scratch", icon: "bubble.left")
                    let matches = folders.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
                    if !matches.isEmpty {
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(matches, id: \.self) { path in
                                    row(path, name: (path as NSString).lastPathComponent, detail: (path as NSString).abbreviatingWithTildeInPath, icon: "folder")
                                }
                            }
                        }.frame(height: min(280, CGFloat(matches.count) * 41))
                    } else if !query.isEmpty {
                        Text("No matching folders").foregroundStyle(.secondary).padding(.vertical, 6)
                    }
                }
                .padding(12).frame(width: 320)
                .onAppear { searchFocus = true }
                .onExitCommand { open = false }
            }
    }

    private func row(_ path: String, name: String, detail: String, icon: String) -> some View {
        Button {
            open = false
            if path != current { select(path) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 17).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if path == current { Image(systemName: "checkmark").accessibilityLabel("Selected") }
            }.padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(.plain).help(detail)
    }
}

/// All coordinates here are in unflipped screen space. Give New Thread the
/// space beneath its anchor first, including a shorter scrollable branch list.
enum ChatPickerPlacement {
    static func below(anchor: NSRect, screen: NSRect, height: CGFloat, fresh: Bool) -> Bool {
        let down = anchor.minY - screen.minY - 12
        let up = screen.maxY - anchor.maxY - 12
        return down >= height || (fresh && down >= 185) || down >= up
    }
}

/// AppKit's preferred edge is expressed in the anchor view's coordinates.
struct ChatBranchPopover<Panel: View>: NSViewRepresentable {
    @Binding var open: Bool
    var fresh: Bool
    var idealHeight: CGFloat
    @ViewBuilder var panel: (CGFloat) -> Panel

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.dismissed = { if open { open = false } }
        coordinator.generation += 1
        let generation = coordinator.generation
        DispatchQueue.main.async {
            guard coordinator.generation == generation else { return }
            guard open else { coordinator.popover.performClose(nil); return }
            guard let window = view.window, let screen = window.screen else { return }
            let anchor = window.convertToScreen(view.convert(view.bounds, to: nil))
            let below = ChatPickerPlacement.below(anchor: anchor, screen: screen.visibleFrame, height: idealHeight, fresh: fresh)
            let available = below ? anchor.minY - screen.visibleFrame.minY : screen.visibleFrame.maxY - anchor.maxY
            let content = AnyView(panel(max(150, available - 28)))
            if let host = coordinator.host { host.rootView = content }
            else {
                let host = NSHostingController(rootView: content)
                host.sizingOptions = [.preferredContentSize]
                coordinator.host = host
                coordinator.popover.contentViewController = host
            }
            guard !coordinator.popover.isShown else { return }
            coordinator.popover.show(relativeTo: view.bounds, of: view, preferredEdge: below == view.isFlipped ? .maxY : .minY)
        }
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.generation += 1
        coordinator.dismissed = nil
        coordinator.popover.performClose(nil)
    }
    final class Coordinator: NSObject, NSPopoverDelegate {
        let popover = NSPopover()
        var host: NSHostingController<AnyView>?
        var dismissed: (() -> Void)?
        var generation = 0
        override init() { super.init(); popover.behavior = .transient; popover.delegate = self }
        func popoverDidClose(_ notification: Notification) { host = nil; dismissed?() }
    }
}
