import AppKit
import ProviderHubRemoteCore

/// What the centre pane's welcome says, worked out from the model once per
/// refresh. The Mac's chat window has two: the pane with no chat open, which
/// lists the newest chats and starts one (its ChatWelcome), and the New Thread
/// room, a chat with nothing said in it yet, whose greeting names the folder the
/// next prompt works in and the model or Team that will answer (its
/// ChatNewThreadWelcome). The Mac writes the same words; Core keeps the greeting.
struct WelcomeState: Equatable {
    enum Kind: Equatable { case none, chooseChat, newThread }

    /// A model or a Team member: its mark and the name written beside it.
    struct Mark: Equatable {
        var brand: Presentation
        var label: String
    }

    /// One chat in the list of recents: its mark, its title and where and when it was last used.
    struct Recent: Equatable {
        var id: String
        var title: String
        var brand: Presentation
        var detail: String
    }

    /// How many recent chats the pane with no chat open lists.
    static let recentLimit = 5
    /// A Team past this many members shows marks only, as the Mac's welcome writes them.
    static let namedMarkLimit = 5

    var kind: Kind = .none
    var title = ""
    var invitation = ""
    var recents: [Recent] = []
    /// Starting a chat is possible now: connected, and the Mac can create one.
    var canCreate = false
    /// The greeting before the folder's name, ending in its space; with no folder, the greeting alone.
    var greeting = ""
    /// The folder's name, or "Start from scratch" with no folder.
    var folder = ""
    var marks: [Mark] = []
    var namesMarks = true

    /// The pane with no chat open: the newest chats first, then a way to start one.
    static func chooseChat(chats: [RemoteChat], canCreate: Bool, models: [RemoteValue], now: Date = Date()) -> WelcomeState {
        var state = WelcomeState()
        state.kind = .chooseChat
        state.canCreate = canCreate
        let newest = chats.sorted { lhs, rhs in
            let left = lhs.updated ?? 0, right = rhs.updated ?? 0
            return left == right ? lhs.id < rhs.id : left > right
        }.prefix(recentLimit)
        state.recents = newest.map { chat in
            let when = chat.updated.map { ChatRailTime.short(Date(timeIntervalSince1970: $0), now: now) } ?? ""
            let folder = chat.workspace.map { RemoteWorkspaceChoice.name($0) } ?? ""
            return Recent(id: chat.id,
                          title: chat.title,
                          brand: Branding.presentation(route: chat.route ?? "", label: chat.displayModel, models: models),
                          detail: [folder, when].filter { !$0.isEmpty }.joined(separator: " · "))
        }
        state.title = chats.isEmpty ? "Start a chat" : "Open a chat"
        state.invitation = chats.isEmpty
            ? "Start one here. It runs in the folder and model you choose."
            : "Choose a chat from the list, or start a new one."
        return state
    }

    /// The New Thread room: the greeting names the folder, and the roster names who answers.
    static func newThread(workspace: String, chip: ComposerState.Chip, at date: Date = Date(),
                          calendar: Calendar = .autoupdatingCurrent) -> WelcomeState {
        var state = WelcomeState()
        state.kind = .newThread
        let greeting = RemoteChat.newThreadGreeting(at: date, calendar: calendar)
        if workspace.isEmpty || workspace == RemoteWorkspaceChoice.noFolder {
            state.greeting = greeting.replacingOccurrences(of: "Let’s work in ", with: "")
            state.folder = "Start from scratch"
        } else {
            state.greeting = greeting
            state.folder = RemoteWorkspaceChoice.name(workspace)
        }
        if chip.members.isEmpty {
            if !chip.name.isEmpty { state.marks = [Mark(brand: chip.brand, label: chip.name)] }
        } else {
            state.marks = chip.members.map { Mark(brand: $0, label: $0.label) }
        }
        state.namesMarks = state.marks.count <= namedMarkLimit
        return state
    }

    /// A chat with nothing said in it and nothing running or banked: the New Thread room.
    static func isFresh(entries: Int, hasOlder: Bool, loadingOlder: Bool, runIsOpen: Bool, opening: Bool, scheduled: Int) -> Bool {
        entries == 0 && !hasOlder && !loadingOlder && !runIsOpen && !opening && scheduled == 0
    }
}

/// The welcome, in the centre pane's own layer: over the sky and the seasonal
/// touches, and laid out by CenterView around the composer.
final class WelcomeView: NSView {
    /// Opens a chat from the list of recents.
    var onOpen: ((String) -> Void)?
    /// Starts a chat, as the header's New chat does.
    var onNewChat: (() -> Void)?
    private(set) var state = WelcomeState()

    private let title = Make.label("", Theme.font(17, .semibold), Theme.ink)
    private let invitation = Make.label("", Theme.font(12.5), Theme.secondaryInk, lines: 0)
    private let greeting = Make.label("", Theme.font(20, .medium), Theme.ink)
    private let roster = Make.stack(.horizontal, spacing: 14)
    private let recents = Make.stack(.vertical, spacing: 2, alignment: .centerX)
    private let newChat = NSButton()
    private var content: NSStackView!

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        invitation.alignment = .center
        invitation.preferredMaxLayoutWidth = 380
        greeting.lineBreakMode = .byTruncatingMiddle
        newChat.title = "New chat"
        newChat.bezelStyle = .rounded
        newChat.keyEquivalent = "\r"
        newChat.target = self
        newChat.action = #selector(startChat)
        newChat.translatesAutoresizingMaskIntoConstraints = false
        content = Make.stack(.vertical, spacing: 10, [title, invitation, greeting, roster, recents, newChat], alignment: .centerX)
        content.setCustomSpacing(18, after: recents)
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.centerXAnchor.constraint(equalTo: centerXAnchor),
            content.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
        ])
    }
    required init?(coder: NSCoder) { nil }

    /// The welcome is as big as its words, so CenterView can place it by its edges.
    override var intrinsicContentSize: NSSize {
        NSSize(width: content.fittingSize.width, height: content.fittingSize.height)
    }

    func update(_ next: WelcomeState) {
        guard next != state else { return }
        state = next
        title.stringValue = next.title
        title.isHidden = next.kind != .chooseChat
        invitation.stringValue = next.invitation
        invitation.isHidden = next.kind != .chooseChat
        greeting.attributedStringValue = greetingText(next)
        greeting.isHidden = next.kind != .newThread
        roster.arrangedSubviews.forEach { $0.removeFromSuperview() }
        next.marks.forEach { roster.addArrangedSubview(rosterItem($0, names: next.namesMarks)) }
        roster.isHidden = next.kind != .newThread || next.marks.isEmpty
        recents.arrangedSubviews.forEach { $0.removeFromSuperview() }
        next.recents.forEach { recents.addArrangedSubview(row($0)) }
        recents.isHidden = next.kind != .chooseChat || next.recents.isEmpty
        newChat.isHidden = next.kind != .chooseChat
        newChat.isEnabled = next.canCreate
        invalidateIntrinsicContentSize()
    }

    private func greetingText(_ next: WelcomeState) -> NSAttributedString {
        let text = NSMutableAttributedString(string: next.greeting,
                                             attributes: [.font: Theme.font(20, .medium), .foregroundColor: Theme.ink])
        text.append(NSAttributedString(string: next.folder,
                                       attributes: [.font: Theme.font(20, .semibold), .foregroundColor: Theme.ink]))
        return text
    }

    /// A model or Team member: its mark, and its name when the roster is short enough to carry names.
    private func rosterItem(_ mark: WelcomeState.Mark, names: Bool) -> NSView {
        let image = NSImageView(image: ProviderMark.image(mark.brand, size: 16))
        image.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            image.widthAnchor.constraint(equalToConstant: 16),
            image.heightAnchor.constraint(equalToConstant: 16),
        ])
        var views: [NSView] = [image]
        if names { views.append(Make.label(mark.label, Theme.font(12.5), Theme.secondaryInk)) }
        let item = Make.stack(.horizontal, spacing: 5, views)
        item.toolTip = mark.label
        return item
    }

    /// One recent chat: its mark, title and where and when it was used, as a row that opens it.
    private func row(_ recent: WelcomeState.Recent) -> NSButton {
        let text = NSMutableAttributedString(string: recent.title.isEmpty ? "New chat" : recent.title,
                                             attributes: [.font: Theme.font(13), .foregroundColor: Theme.ink])
        if !recent.detail.isEmpty {
            text.append(NSAttributedString(string: "   " + recent.detail,
                                           attributes: [.font: Theme.font(11.5), .foregroundColor: Theme.secondaryInk]))
        }
        let button = NSButton(title: "", target: self, action: #selector(openRecent(_:)))
        button.attributedTitle = text
        button.image = ProviderMark.image(recent.brand, size: 15)
        button.imagePosition = .imageLeading
        button.isBordered = false
        button.alignment = .left
        button.cell?.lineBreakMode = .byTruncatingTail
        button.identifier = NSUserInterfaceItemIdentifier(recent.id)
        button.toolTip = recent.title
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 380),
            button.heightAnchor.constraint(equalToConstant: 30),
        ])
        return button
    }

    @objc private func openRecent(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        onOpen?(id)
    }

    @objc private func startChat() { onNewChat?() }
}
