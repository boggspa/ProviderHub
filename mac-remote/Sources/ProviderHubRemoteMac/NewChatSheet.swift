import AppKit
import ProviderHubRemoteCore

/// Starts a chat on the Mac: a model and its reasoning effort from the same
/// browser as the composer's chip, and one of the Mac's workspaces. The Mac
/// creates the chat; this sheet only asks.
final class NewChatSheet: NSObject {
    let window: NSWindow
    let browser = ModelBrowser()
    private let model: RemoteModel
    private let workspaces = NSPopUpButton(frame: .zero, pullsDown: false)
    private let path = Make.label("", Theme.mono(11), Theme.secondaryInk, selectable: true)
    private let problem = Make.label("", Theme.font(11.5), Theme.failure, lines: 3, selectable: true)
    private lazy var cancel = PillButton("Cancel", target: self, action: #selector(cancelSheet(_:)))
    private lazy var create = PillButton("Create", filled: true, target: self, action: #selector(createChat(_:)))
    private var folders: [RemoteValue] = []
    private(set) var selection: PickerSelection
    private var creating = false
    /// The catalogue the browser was last given.
    private var shown: [RemoteValue]?

    static let width: CGFloat = 540, browserHeight: CGFloat = 372

    /// `workspace` is the folder the rail asked from; nil starts in the chat's own.
    init(model: RemoteModel, workspace: String? = nil) {
        self.model = model
        // Start from the chat on screen, as a new chat on the Mac does.
        let choices = model.pickerChoices
        let current = model.configuration["choice"].text
        let start = choices.first { $0.id == current } ?? choices.first
        selection = PickerSelection(choice: start?.id ?? "", effort: ChatPickerList.effort(model.configuration["effort"].text, on: start))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 560), styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        window.backgroundColor = Theme.surface

        browser.editsSpeed = false
        browser.onChange = { [weak self] in
            self?.selection = $0
            self?.validate()
        }
        browser.onRefresh = { [weak self] in self?.model.refreshOptions() }
        browser.onCommit = { [weak self] in self?.createChat(nil) }
        browser.onEscape = { [weak self] in self?.cancelSheet(nil) }
        browser.translatesAutoresizingMaskIntoConstraints = false
        workspaces.target = self
        workspaces.action = #selector(workspaceChanged(_:))
        workspaces.translatesAutoresizingMaskIntoConstraints = false
        workspaces.setAccessibilityLabel("Workspace")
        path.lineBreakMode = .byTruncatingMiddle

        let title = FillView()
        title.embed(Make.label("New chat", Theme.font(15, .semibold), Theme.ink), insets: NSEdgeInsets(top: 18, left: 22, bottom: 12, right: 22))
        let label = Make.label("Workspace", Theme.font(12.5), Theme.secondaryInk)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.widthAnchor.constraint(equalToConstant: 84).isActive = true
        workspaces.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = Column(spacing: 10, insets: NSEdgeInsets(top: 14, left: 22, bottom: 18, right: 22))
        footer.add(Make.stack(.horizontal, spacing: 8, [label, workspaces]))
        footer.add(path)
        footer.add(Make.label("The new chat starts with Manual approvals. Tools and files stay on your Mac.", Theme.font(11.5), Theme.secondaryInk, lines: 0))
        footer.add(problem)
        footer.add(Make.stack(.horizontal, spacing: 8, [Make.spacer(), cancel, create]))
        footer.setCustomSpacing(4, after: footer.arrangedSubviews[0])
        problem.isHidden = true
        cancel.keyEquivalent = "\u{1b}"
        create.keyEquivalent = "\r"

        // The browser runs edge to edge between two hairlines, as in the roster picker.
        let column = Column(spacing: 0)
        column.add(title)
        column.add(RuleView())
        column.add(browser)
        column.add(RuleView())
        column.add(footer)
        let content = FillView(Theme.pane)
        content.embed(column)
        // A sheet floats: on glass it takes the window's glass with a rim.
        GlassBackdrop(.float, radius: 0).install(in: content)
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: Self.width),
            browser.heightAnchor.constraint(equalToConstant: Self.browserHeight),
        ])
        window.contentView = content
        window.initialFirstResponder = browser.searchField
        update()
        let folder = workspace ?? model.configuration["workspace"].text
        workspaces.selectItem(at: max(0, folders.firstIndex { $0["path"].text == folder } ?? 0))
        workspaceChanged(nil)
        window.setContentSize(content.fittingSize)
    }

    /// The Mac's catalogue and workspaces as they are now, on every refresh while it shows.
    func update() {
        if shown != model.models {
            shown = model.models
            let choices = model.pickerChoices
            // A refreshed catalogue that dropped the chosen model starts from its first.
            if !choices.contains(where: { $0.id == selection.choice }), let first = choices.first {
                selection = PickerSelection(choice: first.id, effort: ChatPickerList.effort(selection.effort, on: first))
            }
            browser.update(choices: choices, models: model.models, selection: selection, refreshable: model.isConnected && model.extendedControlsAvailable)
        }
        if model.workspaces != folders {
            let chosen = workspaces.selectedItem?.representedObject as? String
            folders = model.workspaces
            workspaces.removeAllItems()
            for folder in folders {
                workspaces.addItem(withTitle: folder["name"].text)
                workspaces.lastItem?.representedObject = folder["path"].text
                workspaces.lastItem?.toolTip = folder["path"].text
            }
            if let chosen, let index = folders.firstIndex(where: { $0["path"].text == chosen }) { workspaces.selectItem(at: index) }
            workspaceChanged(nil)
        }
        if folders.isEmpty { show("Your Mac has not listed a workspace yet. Open one in Provider Hub first.") }
        else if problem.stringValue.hasPrefix("Your Mac has not listed") { show("") }
        validate()
    }

    private func validate() {
        create.isEnabled = !creating && model.isConnected && !selection.choice.isEmpty && workspaces.selectedItem != nil
        cancel.isEnabled = !creating
    }

    private func show(_ message: String) {
        guard problem.stringValue != message || problem.isHidden != message.isEmpty else { return }
        problem.stringValue = message
        problem.isHidden = message.isEmpty
        if let content = window.contentView { window.setContentSize(content.fittingSize) }
    }

    @objc private func workspaceChanged(_ sender: Any?) {
        path.stringValue = workspaces.selectedItem?.representedObject as? String ?? ""
        path.isHidden = path.stringValue.isEmpty
    }

    @objc private func cancelSheet(_ sender: Any?) {
        guard !creating else { return }
        window.sheetParent?.endSheet(window)
    }

    @objc private func createChat(_ sender: Any?) {
        guard create.isEnabled, let workspace = workspaces.selectedItem?.representedObject as? String else { return }
        creating = true
        create.title = "Creating…"
        validate()
        model.createChat(choice: selection.choice, workspace: workspace, effort: selection.effort) { [weak self] error in
            guard let self else { return }
            self.creating = false
            self.create.title = "Create"
            self.validate()
            if let error { self.show(error) } else { self.window.sheetParent?.endSheet(self.window) }
        }
    }
}
