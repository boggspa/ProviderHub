import AppKit
import ProviderHubRemoteCore

/// The Mac's Git line for the chat's folder (`git_status`, ChatGitIndicator).
struct GitSummary: Equatable {
    var branch = ""
    var files = 0, added = 0, deleted = 0, ahead = 0
    var behind: Int?
    var upstream: String?

    init?(_ value: RemoteValue) {
        guard case .object = value, !value["branch"].text.isEmpty else { return nil }
        branch = value["branch"].text
        files = value["files"].int; added = value["added"].int; deleted = value["deleted"].int; ahead = value["ahead"].int
        behind = value["behind"].optionalInt
        upstream = value["upstream"].text.isEmpty ? nil : value["upstream"].text
    }

    /// The tooltip, in the Mac's words.
    var explanation: String {
        branch + " · " + (upstream.map { "Ahead/behind cached " + $0 + "; tracked diff totals" }
                          ?? "↑ counts local commits; no upstream; tracked diff totals")
    }
}

/// One member's context, for the Team's row of rings while it works.
struct MemberUse: Equatable {
    var id: String
    var name: String
    var model: String
    var used: Int?
    var limit: Int?
    var brand: Presentation
    var active: Bool
}

/// Everything the header draws.
struct HeaderState: Equatable {
    var hasChat = false
    var title = ""
    var folder = ""
    var git: GitSummary?
    /// The chat's context use while no Team works: one ring and "17.6K / 1.0M".
    var used: Int?
    var limit: Int?
    var accent = Theme.secondaryInk
    /// A ring per member while a Team works; their windows are never added up.
    var members: [MemberUse] = []
    /// A Team moves the folder, branch and Git line to a second row, as on the Mac.
    var team = false
    var zoom: CGFloat = 1
    var sidebarVisible = true
    var inspectorVisible = true
    var connected = false
}

/// The chat's header, as the Mac's ChatHeader: the rail and new-chat buttons,
/// the title, where it works (folder and branch), the Git line, what it has
/// used, the zoom when it is not 100%, and the inspector toggle. A narrow
/// pane or a Team puts the folder, branch and Git line on a second row. It
/// sits under the window's traffic lights, on glass.
final class HeaderView: FillView {
    var onToggleSidebar: (() -> Void)?
    var onNewChat: (() -> Void)?
    var onToggleInspector: (() -> Void)?
    var onShowChanges: (() -> Void)?
    var onActualSize: (() -> Void)?

    /// The first row's height: the title bar's, so its buttons line up with the traffic lights.
    static let rowHeight: CGFloat = 28
    private static let narrow: CGFloat = 600

    private(set) var state = HeaderState()
    private let backdrop = GlassBackdrop(.bar)
    /// What the header draws, over the glass: a subview, since the glass is one.
    private let canvas = HeaderCanvas()
    private var railButton: GlyphButton!
    private var newChatButton: GlyphButton!
    private var inspectorButton: GlyphButton!
    private let zoomBadge = ZoomBadge()
    /// Where the clickable Git line and the tooltips were drawn last.
    private var gitRect = NSRect.zero

    init() {
        super.init(Theme.pane)
        backdrop.install(in: self)
        canvas.header = self
        canvas.autoresizingMask = [.width, .height]
        addSubview(canvas)
        railButton = GlyphButton("sidebar.left", size: 13, weight: .regular, side: 24, label: "Hide saved chats", target: self, action: #selector(toggleSidebar(_:)))
        newChatButton = GlyphButton("square.and.pencil", size: 13, weight: .regular, side: 24, label: "New chat (⌘N)", target: self, action: #selector(newChat(_:)))
        inspectorButton = GlyphButton("sidebar.right", size: 13, weight: .regular, side: 24, label: "Inspector (⌃⌘I)", target: self, action: #selector(toggleInspector(_:)))
        zoomBadge.target = self
        zoomBadge.action = #selector(actualSize(_:))
        for view in [railButton!, newChatButton!, inspectorButton!, zoomBadge] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Chat header")
    }
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { true }

    /// Two rows for a Team, or when the pane is too narrow for one.
    func height(for state: HeaderState, width: CGFloat) -> CGFloat {
        twoRows(state, width: width) ? 58 : 36
    }
    private func twoRows(_ state: HeaderState, width: CGFloat) -> Bool {
        state.hasChat && (state.team || width < Self.narrow) && (!state.folder.isEmpty || state.git != nil)
    }

    func update(_ next: HeaderState) {
        guard next != state else { return }
        state = next
        railButton.setAccessibilityLabel(next.sidebarVisible ? "Hide saved chats" : "Show saved chats")
        railButton.toolTip = (next.sidebarVisible ? "Hide saved chats" : "Show saved chats") + " (⌃⌘S)"
        inspectorButton.setAccessibilityLabel(next.inspectorVisible ? "Hide inspector" : "Show inspector")
        inspectorButton.tint = next.inspectorVisible ? Theme.ink : Theme.secondaryInk
        newChatButton.isHidden = next.sidebarVisible
        newChatButton.isEnabled = next.connected
        zoomBadge.zoom = next.zoom
        zoomBadge.isHidden = abs(next.zoom - 1) < 0.01
        needsLayout = true
        resizeSubviews(withOldSize: bounds.size)
        canvas.needsDisplay = true
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        backdrop.frame = bounds
        canvas.frame = bounds
        // Without the rail, the traffic lights sit over this row's leading end.
        var x: CGFloat = state.sidebarVisible ? 10 : 80
        let y = (Self.rowHeight - 22) / 2
        railButton.frame = NSRect(x: x, y: y, width: 24, height: 22)
        x += 28
        if !newChatButton.isHidden {
            newChatButton.frame = NSRect(x: x, y: y, width: 24, height: 22)
            x += 28
        }
        var right = bounds.maxX - 10
        inspectorButton.frame = NSRect(x: right - 24, y: y, width: 24, height: 22)
        right -= 30
        if !zoomBadge.isHidden {
            let width = zoomBadge.intrinsicContentSize.width
            zoomBadge.frame = NSRect(x: right - width, y: (Self.rowHeight - 18) / 2, width: width, height: 18)
        }
    }

    // MARK: Drawing

    private var leading: CGFloat { (state.sidebarVisible ? 10 : 80) + (newChatButton.isHidden ? 28 : 56) + 2 }
    private var trailing: CGFloat { bounds.maxX - 10 - 30 - (zoomBadge.isHidden ? 0 : zoomBadge.intrinsicContentSize.width + 8) }

    fileprivate func drawContent() {
        canvas.removeAllToolTips()
        gitRect = .zero
        // The rule under the header, as on the Mac.
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).paint(Theme.Pane.hairline)
        guard state.hasChat else { return }
        let two = twoRows(state, width: bounds.width)
        let middle = Self.rowHeight / 2
        var right = trailing

        // What it has used, nearest the inspector button.
        right = drawUsage(endingAt: right, middle: middle) - 12
        // The Git line and the folder chips share the first row when there is room.
        var left = leading
        let titleFont = Theme.font(13, .semibold)
        let title = state.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if two {
            let titleWidth = max(0, right - left)
            draw(text: title.isEmpty ? "New chat" : title, font: titleFont, color: Theme.ink, left: left, middle: middle, width: titleWidth, tip: title)
            let rowLeft: CGFloat = (state.sidebarVisible ? 10 : 80) + 4
            let rowMiddle: CGFloat = 30 + 11
            let gitLeft = drawGit(endingAt: bounds.maxX - 14, middle: rowMiddle, minimum: rowLeft + 120)
            _ = drawPlace(startingAt: rowLeft, middle: rowMiddle, limit: gitLeft - 12)
        } else {
            let gitLeft = drawGit(endingAt: right, middle: middle, minimum: left + 220)
            let chipsWidth = placeWidth()
            let titleText = title.isEmpty ? "New chat" : title
            let natural = (titleText as NSString).size(withAttributes: [.font: titleFont]).width.rounded(.up)
            let titleWidth = max(40, min(natural, gitLeft - 12 - left - (chipsWidth > 0 ? chipsWidth + 12 : 0)))
            draw(text: titleText, font: titleFont, color: Theme.ink, left: left, middle: middle, width: titleWidth, tip: title)
            left += titleWidth + 12
            if chipsWidth > 0 { _ = drawPlace(startingAt: left, middle: middle, limit: gitLeft - 12) }
        }
    }

    /// The folder and branch, quiet: the remote cannot change either, so
    /// they are labels with the path in their tooltip, not menus.
    private func placeWidth() -> CGFloat {
        var width: CGFloat = 0
        let font = Theme.font(11)
        if !state.folder.isEmpty { width += 15 + (folderLabel(state.folder) as NSString).size(withAttributes: [.font: font]).width }
        if let branch = state.git?.branch { width += (width > 0 ? 9 : 0) + 15 + (branch as NSString).size(withAttributes: [.font: font]).width }
        return width.rounded(.up)
    }

    private func drawPlace(startingAt start: CGFloat, middle: CGFloat, limit: CGFloat) -> CGFloat {
        var x = start
        let font = Theme.font(11)
        func chip(_ symbol: String, _ label: String, tip: String) {
            guard x < limit - 20 else { return }
            let image = Symbols.tinted(symbol, size: 11, color: Theme.secondaryInk)
            image.draw(in: NSRect(x: x, y: middle - image.size.height / 2, width: image.size.width, height: image.size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            let textLeft = x + image.size.width + 4
            let natural = (label as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
            let width = max(0, min(natural, limit - textLeft))
            draw(text: label, font: font, color: Theme.secondaryInk, left: textLeft, middle: middle, width: width, tip: tip, middleTruncation: true)
            x = textLeft + width + 9
        }
        if !state.folder.isEmpty { chip("folder", folderLabel(state.folder), tip: state.folder) }
        if let git = state.git { chip("arrow.triangle.branch", git.branch, tip: git.branch) }
        return x
    }

    /// "3 files | +60 −7 | ↑1", in the Mac's colours. Returns its left edge.
    private func drawGit(endingAt right: CGFloat, middle: CGFloat, minimum: CGFloat) -> CGFloat {
        guard let git = state.git else { return right }
        let font = Theme.mono(11.5, .medium)
        var parts: [(String, NSColor)] = [("\(git.files) \(git.files == 1 ? "file" : "files")", Theme.secondaryInk), (" | ", Theme.tertiaryInk),
                                          ("+\(git.added)", Theme.gitAdded), (" −\(git.deleted)", Theme.gitRemoved)]
        if git.ahead > 0 || (git.behind ?? 0) > 0 { parts.append((" | ", Theme.tertiaryInk)) }
        if git.ahead > 0 { parts.append(("↑\(git.ahead)", Theme.gitAhead)) }
        if let behind = git.behind, behind > 0 { parts.append(((git.ahead > 0 ? " " : "") + "↓\(behind)", Theme.gitBehind)) }
        let line = NSMutableAttributedString()
        for (text, color) in parts { line.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])) }
        let size = line.size()
        let left = right - size.width.rounded(.up)
        guard left >= minimum else { return right }
        line.draw(at: NSPoint(x: left, y: middle - size.height / 2))
        gitRect = NSRect(x: left, y: middle - 9, width: size.width, height: 18)
        canvas.addToolTip(gitRect, owner: git.explanation as NSString, userData: nil)
        return left
    }

    /// One ring and "17.6K / 1.0M", or while a Team works a ring per member:
    /// mark, ring, name and count, then fewer words as room runs out.
    private func drawUsage(endingAt right: CGFloat, middle: CGFloat) -> CGFloat {
        let font = Theme.mono(10.5)
        if !state.members.isEmpty {
            let nameFont = Theme.font(10.5), boldName = Theme.font(10.5, .semibold)
            func width(_ member: MemberUse, named: Bool, counted: Bool) -> CGFloat {
                var total: CGFloat = 13 + 5 + 12
                if named { total += 5 + (member.name as NSString).size(withAttributes: [.font: member.active ? boldName : nameFont]).width.rounded(.up) }
                if counted, let used = member.used { total += 5 + (Self.tokens(used, k: true) as NSString).size(withAttributes: [.font: font]).width.rounded(.up) }
                return total
            }
            let room = right - leading - 160
            var named = true, counted = true
            func total() -> CGFloat { state.members.map { width($0, named: named, counted: counted) }.reduce(0, +) + CGFloat(state.members.count - 1) * 10 }
            if total() > room { counted = false }
            if total() > room { named = false }
            var x = right - total()
            for member in state.members {
                let start = x
                let tint = Self.tint(used: member.used, limit: member.limit, accent: member.brand.accent)
                ProviderMark.draw(member.brand, in: NSRect(x: x, y: middle - 6.5, width: 13, height: 13))
                x += 18
                Self.ring(center: NSPoint(x: x + 6, y: middle), radius: 5, used: member.used, limit: member.limit, tint: tint, track: member.brand.accent)
                x += 12
                if named {
                    let nameText = NSAttributedString(string: member.name, attributes: [.font: member.active ? boldName : nameFont,
                                                                                         .foregroundColor: member.active ? Theme.ink : Theme.secondaryInk])
                    x += 5
                    nameText.draw(at: NSPoint(x: x, y: middle - nameText.size().height / 2))
                    x += nameText.size().width.rounded(.up)
                }
                if counted, let used = member.used {
                    let count = NSAttributedString(string: Self.tokens(used, k: true), attributes: [.font: font, .foregroundColor: Theme.secondaryInk])
                    x += 5
                    count.draw(at: NSPoint(x: x, y: middle - count.size().height / 2))
                    x += count.size().width.rounded(.up)
                }
                let readout = member.used.map { Self.tokens($0) + (member.limit.map { " / " + Self.tokens($0) } ?? "") } ?? "not started"
                canvas.addToolTip(NSRect(x: start, y: middle - 9, width: x - start, height: 18),
                           owner: (member.name + " · " + readout + (member.active ? " · working" : "") + ". Each member has its own context window.") as NSString,
                           userData: nil)
                x += 10
            }
            return right - total()
        }
        guard let used = state.used else { return right }
        let readout = state.limit.map { Self.tokens(used) + " / " + Self.tokens($0) } ?? Self.tokens(used) + " tokens"
        let text = NSAttributedString(string: readout, attributes: [.font: font, .foregroundColor: Theme.secondaryInk])
        let size = text.size()
        var left = right - size.width.rounded(.up)
        text.draw(at: NSPoint(x: left, y: middle - size.height / 2))
        if let limit = state.limit, limit > 0 {
            left -= 6 + 14
            Self.ring(center: NSPoint(x: left + 7, y: middle), radius: 6, used: used, limit: limit,
                      tint: Self.tint(used: used, limit: limit, accent: state.accent), track: state.accent)
        }
        let percent = state.limit.map { "\(Int((min(1, Double(used) / Double(max(1, $0))) * 100).rounded()))% of context used in this chat" }
        canvas.addToolTip(NSRect(x: left, y: middle - 9, width: right - left, height: 18), owner: (percent ?? "Context used in this chat") as NSString, userData: nil)
        return left
    }

    private func draw(text: String, font: NSFont, color: NSColor, left: CGFloat, middle: CGFloat, width: CGFloat, tip: String,
                      middleTruncation: Bool = false) {
        guard width > 4 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = middleTruncation ? .byTruncatingMiddle : .byTruncatingTail
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        let height = font.boundingRectForFont.height.rounded(.up)
        let rect = NSRect(x: left, y: middle - height / 2, width: width, height: height)
        string.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if !tip.isEmpty { canvas.addToolTip(rect, owner: tip as NSString, userData: nil) }
    }

    /// "172.9K", as the Mac writes a token count; a member's is "20.5k".
    static func tokens(_ value: Int, k: Bool = false) -> String {
        if k { return value >= 1000 ? String(format: "%.1fk", Double(value) / 1000) : String(value) }
        return ContextRing.count(value)
    }

    /// The accent below 80%, amber to 95%, red past it.
    static func tint(used: Int?, limit: Int?, accent: NSColor) -> NSColor {
        guard let used, let limit, limit > 0 else { return accent }
        let fraction = Double(used) / Double(limit)
        return fraction >= 0.95 ? Theme.failure : fraction >= 0.8 ? Theme.contextWarn : accent
    }

    /// A context ring: a faint track and the share used, from twelve o'clock.
    static func ring(center: NSPoint, radius: CGFloat, used: Int?, limit: Int?, tint: NSColor, track: NSColor) {
        let circle = NSBezierPath()
        circle.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        circle.lineWidth = 2
        track.withAlphaComponent(0.3).setStroke()
        circle.stroke()
        guard let used, let limit, limit > 0, used > 0 else { return }
        let fraction = CGFloat(min(1, Double(used) / Double(limit)))
        // Flipped: clockwise on screen runs the other way round.
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: -90, endAngle: -90 + 360 * fraction, clockwise: false)
        arc.lineWidth = 2
        arc.lineCapStyle = .round
        tint.setStroke()
        arc.stroke()
    }

    // MARK: Actions

    override func mouseDown(with event: NSEvent) {
        let point = canvas.convert(event.locationInWindow, from: nil)
        if gitRect.contains(point) { onShowChanges?(); return }
        if event.clickCount == 2 { Self.doubleClickTitleBar(window); return }
        window?.performDrag(with: event)
    }

    /// What a double-click on a title bar does, as set in System Settings
    /// (Desktop & Dock, or Dock & Menu Bar on Big Sur): zoom unless it says otherwise.
    static func doubleClickTitleBar(_ window: NSWindow?) {
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window?.performMiniaturize(nil)
        case "None": break
        default: window?.performZoom(nil)
        }
    }

    @objc private func toggleSidebar(_ sender: Any?) { onToggleSidebar?() }
    @objc private func newChat(_ sender: Any?) { onNewChat?() }
    @objc private func toggleInspector(_ sender: Any?) { onToggleInspector?() }
    @objc private func actualSize(_ sender: Any?) { onActualSize?() }

    // MARK: Test access

    var shown: (title: String, buttons: [String], zoom: String?) {
        (state.title, [railButton, newChatButton, inspectorButton].filter { !$0.isHidden }.compactMap { $0.accessibilityLabel() },
         zoomBadge.isHidden ? nil : zoomBadge.title)
    }
}

/// The header's words, rings and lines, drawn over its glass.
private final class HeaderCanvas: NSView {
    weak var header: HeaderView?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { true }
    override func draw(_ dirtyRect: NSRect) { header?.drawContent() }
    override func mouseDown(with event: NSEvent) { header?.mouseDown(with: event) }
}

/// The zoom when it is not 100%: a quiet capsule that returns it to 100%.
private final class ZoomBadge: NSButton {
    var zoom: CGFloat = 1 {
        didSet {
            title = "\(Int((zoom * 100).rounded()))%"
            toolTip = "Zoom " + title + " · click for actual size (⌘0)"
            setAccessibilityLabel("Zoom " + title + ", actual size")
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
    init() {
        super.init(frame: .zero)
        isBordered = false
        title = "100%"
    }
    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ((title as NSString).size(withAttributes: [.font: Theme.mono(10, .semibold)]).width + 12).rounded(.up), height: 18)
    }
    override func draw(_ dirtyRect: NSRect) {
        Theme.Pane.raised.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        let text = NSAttributedString(string: title, attributes: [.font: Theme.mono(10, .semibold), .foregroundColor: Theme.ink])
        let size = text.size()
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}

extension RemoteModel {
    /// A Mac that answers a remote's `git_status` (options version 4).
    var gitAvailable: Bool { (store.controls["options"]?["version"].int ?? 0) >= 4 }
    /// The chat's Git line as the Mac last sent it; null outside a repository.
    var git: RemoteValue { store.controls["git"] ?? .null }
    /// Asks the Mac for the chat's Git line. It skips the ask while one runs.
    func refreshGit() {
        guard gitAvailable, selectionBound else { return }
        control("git_status")
    }
}
