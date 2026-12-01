import AppKit
import ProviderHubRemoteCore

/// Starts a chat on the Mac: a model, its reasoning effort and one of the
/// Mac's workspaces. The Mac creates the chat; this sheet only asks.
final class NewChatSheet: NSObject {
    let window: NSWindow
    private let model: RemoteModel
    private let models = NSPopUpButton(frame: .zero, pullsDown: false)
    private let efforts = NSPopUpButton(frame: .zero, pullsDown: false)
    private let workspaces = NSPopUpButton(frame: .zero, pullsDown: false)
    private let path = Make.label("", Theme.mono(11), Theme.secondaryInk, selectable: true)
    private let problem = Make.label("", Theme.font(11.5), Theme.failure, lines: 3, selectable: true)
    private lazy var cancel = PillButton("Cancel", target: self, action: #selector(cancelSheet(_:)))
    private lazy var create = PillButton("Create", filled: true, target: self, action: #selector(createChat(_:)))
    private let rows: [RemoteValue]
    private let folders: [RemoteValue]

    init(model: RemoteModel) {
        self.model = model
        rows = model.models
        folders = model.workspaces
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        window.backgroundColor = Theme.surface

        for row in rows {
            let item = NSMenuItem(title: row["label"].text, action: nil, keyEquivalent: "")
            item.image = ProviderMark.image(Branding.presentation(route: row["route"].text, label: row["label"].text, models: rows), size: 16)
            item.representedObject = row["id"].text
            models.menu?.addItem(item)
        }
        for folder in folders {
            let item = NSMenuItem(title: folder["name"].text, action: nil, keyEquivalent: "")
            item.representedObject = folder["path"].text
            workspaces.menu?.addItem(item)
        }
        // Start from the chat on screen, as a new chat on the Mac does.
        let choice = model.configuration["choice"].text, folder = model.configuration["workspace"].text
        models.selectItem(at: max(0, rows.firstIndex { $0["id"].text == choice } ?? 0))
        workspaces.selectItem(at: max(0, folders.firstIndex { $0["path"].text == folder } ?? 0))
        models.target = self; models.action = #selector(modelChanged(_:))
        workspaces.target = self; workspaces.action = #selector(workspaceChanged(_:))
        fillEfforts(keeping: model.configuration["effort"].text)
        workspaceChanged(nil)

        let column = Column(spacing: 10, insets: NSEdgeInsets(top: 20, left: 22, bottom: 18, right: 22))
        column.add(Make.label("New chat", Theme.font(15, .semibold), Theme.ink))
        column.add(field("Model", models))
        column.add(field("Reasoning", efforts))
        column.add(field("Workspace", workspaces))
        column.add(path)
        column.add(Make.label("The new chat starts with Manual approvals. Tools and files stay on your Mac.", Theme.font(11.5), Theme.secondaryInk, lines: 0))
        column.add(problem)
        column.add(Make.stack(.horizontal, spacing: 8, [Make.spacer(), cancel, create]))
        column.setCustomSpacing(16, after: column.arrangedSubviews[0])
        problem.isHidden = true
        cancel.keyEquivalent = "\u{1b}"
        create.keyEquivalent = "\r"
        create.isEnabled = !rows.isEmpty && !folders.isEmpty
        if folders.isEmpty { show("Your Mac has not listed a workspace yet. Open one in Provider Hub first.") }

        let content = FillView(Theme.surface)
        content.embed(column)
        content.widthAnchor.constraint(equalToConstant: 440).isActive = true
        window.contentView = content
        window.setContentSize(content.fittingSize)
    }

    private func field(_ name: String, _ control: NSPopUpButton) -> NSView {
        let label = Make.label(name, Theme.font(12.5), Theme.secondaryInk)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.widthAnchor.constraint(equalToConstant: 84).isActive = true
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return Make.stack(.horizontal, spacing: 8, [label, control])
    }

    /// The chosen model's efforts, strongest first, then the provider's own default.
    private func fillEfforts(keeping current: String) {
        let offered = rows.indices.contains(models.indexOfSelectedItem) ? rows[models.indexOfSelectedItem]["efforts"].rows.map(\.text) : []
        efforts.removeAllItems()
        for effort in offered.reversed() + [""] {
            efforts.addItem(withTitle: Effort.title(effort))
            efforts.lastItem?.representedObject = effort
        }
        efforts.selectItem(at: max(0, efforts.itemArray.firstIndex { $0.representedObject as? String == current } ?? efforts.numberOfItems - 1))
        efforts.isEnabled = !offered.isEmpty
    }

    private func show(_ message: String) {
        problem.stringValue = message
        problem.isHidden = message.isEmpty
        window.setContentSize(window.contentView?.fittingSize ?? window.frame.size)
    }

    @objc private func modelChanged(_ sender: Any?) {
        fillEfforts(keeping: efforts.selectedItem?.representedObject as? String ?? "")
    }

    @objc private func workspaceChanged(_ sender: Any?) {
        path.stringValue = workspaces.selectedItem?.representedObject as? String ?? ""
        path.lineBreakMode = .byTruncatingMiddle
    }

    @objc private func cancelSheet(_ sender: Any?) { window.sheetParent?.endSheet(window) }

    @objc private func createChat(_ sender: Any?) {
        guard let choice = models.selectedItem?.representedObject as? String,
              let workspace = workspaces.selectedItem?.representedObject as? String else { return }
        create.isEnabled = false
        cancel.isEnabled = false
        create.title = "Creating…"
        model.createChat(choice: choice, workspace: workspace, effort: efforts.selectedItem?.representedObject as? String ?? "") { [weak self] error in
            guard let self else { return }
            self.create.title = "Create"
            self.create.isEnabled = true
            self.cancel.isEnabled = true
            if let error { self.show(error) } else { self.window.sheetParent?.endSheet(self.window) }
        }
    }
}
