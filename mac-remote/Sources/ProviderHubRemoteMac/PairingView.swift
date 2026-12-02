import AppKit
import ProviderHubRemoteCore

/// What the pairing view shows, worked out from the model once per refresh.
struct PairingState: Equatable {
    enum Mode { case enter, connecting, connected }
    var mode = Mode.enter
    /// The Mac address in use, or every address the pairing names while they
    /// are being tried.
    var host = ""
    var port = 0
    var status = ""
    /// The connection's own state, such as "waiting".
    var link = ""
    var code: String?
    /// It has been trying for more than about eight seconds.
    var slow = false
    /// The Mac's Provider Hub version, once it has said.
    var hostVersion = ""

    init() {}

    init(_ model: RemoteModel, now: Date = Date()) {
        if let bootstrap = try? RemoteBootstrap.decodePairingText(model.pairingText) {
            host = model.address ?? bootstrap.addresses.joined(separator: ", ")
            port = Int(bootstrap.port)
        }
        guard model.isPaired else { return }
        mode = model.isConnected ? .connected : .connecting
        status = model.status
        link = model.linkState
        code = model.confirmCode
        slow = !model.isConnected && code == nil && model.connectingSince.map { now.timeIntervalSince($0) > 8 } ?? false
        let version = model.store.controls["options"]?["host"] ?? .null
        if !version["version"].text.isEmpty { hostVersion = version["version"].text + " (" + version["build"].text + ")" }
    }
}

/// Pairing with a Mac, and afterwards how the link to it stands. It is the
/// window's content until a Mac has been paired and reached, and the sheet
/// behind the sidebar's connection button after that.
final class PairingView: FillView, NSTextFieldDelegate {
    /// Pairs with the pasted text; returns what is wrong with it, if anything.
    var onConnect: ((String) -> String?)?
    var onRetry: (() -> Void)?
    var onForget: (() -> Void)?
    var onDisconnect: (() -> Void)?

    private var state = PairingState()
    private let sheet: Bool
    private let title = Make.label("", Theme.font(20, .semibold), Theme.ink, lines: 2)
    private let enter = Column(spacing: 10)
    private let linking = Column(spacing: 8)
    private let field = NSTextField(string: "")
    private let problem = Make.label("", Theme.font(11.5), Theme.failure, lines: 3, selectable: true)
    private lazy var connect = PillButton("Connect", filled: true, target: self, action: #selector(connectAction(_:)))
    private let address = Make.label("", Theme.mono(12), Theme.secondaryInk, lines: 2, selectable: true)
    private let standing = Make.label("", Theme.font(13), Theme.ink, lines: 3, selectable: true)
    private let digits = Make.label("", Theme.mono(40, .medium), Theme.ink)
    private let compare = Make.label("Compare this with the code on your Mac and approve it there.", Theme.font(13), Theme.secondaryInk, lines: 2)
    private let hints = Make.label("", Theme.font(12), Theme.secondaryInk, lines: 0)
    private lazy var network = PillButton("Open Local Network Settings…", target: self, action: #selector(openNetworkSettings(_:)))
    private let reassure = Make.label("Provider keys, tools and files stay on your Mac. What you do here follows each chat’s approval mode.",
                                      Theme.font(12), Theme.secondaryInk, lines: 0)
    private lazy var forget = PillButton("Forget This Mac…", target: self, action: #selector(forgetAction(_:)))
    private lazy var retry = PillButton("Try Again", target: self, action: #selector(retryAction(_:)))
    private lazy var done = PillButton("Done", filled: true, target: self, action: #selector(doneAction(_:)))

    /// `sheet` adds a Done button and sizes the view to stand alone.
    init(sheet: Bool = false) {
        self.sheet = sheet
        super.init(Theme.pane)
        GlassBackdrop(.bar).install(in: self)

        let icon = NSImageView(image: Resources.appIcon ?? NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityElement(false)
        title.alignment = .center

        let body = Column(spacing: 14)
        body.alignment = .centerX
        body.add(icon, fill: false)
        body.add(title)
        body.add(enter)
        body.add(linking)
        body.setCustomSpacing(18, after: title)
        addSubview(body)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 64),
            icon.heightAnchor.constraint(equalToConstant: 64),
            body.centerXAnchor.constraint(equalTo: centerXAnchor),
            body.centerYAnchor.constraint(equalTo: centerYAnchor, constant: sheet ? 0 : -12),
            body.widthAnchor.constraint(equalToConstant: 430),
        ])
        if sheet {
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: 520),
                body.topAnchor.constraint(equalTo: topAnchor, constant: 28),
                body.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -22),
            ])
        }

        // Not paired: where the pairing text comes from, and somewhere to put it.
        let explain = Make.label("Provider Hub Remote shows the chats running in Provider Hub on another Mac and lets you reply to them. Models, tools and files stay on that Mac.",
                                 Theme.font(13), Theme.secondaryInk, lines: 0)
        explain.alignment = .center
        let steps = Make.label("", Theme.font(12.5), Theme.ink, lines: 0)
        // The buttons' names keep their words on one line (no-break spaces),
        // so each reads as the button it names.
        steps.attributedStringValue = Self.list([
            "In Provider Hub on that Mac, choose Devices… from the settings menu. Under Remote access switch on an address this Mac can reach (a LAN address works on the same network, even without Tailscale), click Enable, then Copy\u{A0}pairing\u{A0}text.",
            "Paste it below and click Connect.",
            "Check that both Macs show the same six-digit code, then click Codes\u{A0}match\u{A0}·\u{A0}Pair on that Mac.",
        ], numbered: true, font: Theme.font(12.5), color: Theme.ink)
        steps.preferredMaxLayoutWidth = 430
        hints.preferredMaxLayoutWidth = 430
        address.preferredMaxLayoutWidth = 430
        field.placeholderString = "Paste the pairing text"
        field.font = Theme.mono(11)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.maximumNumberOfLines = 4
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.lineBreakMode = .byCharWrapping
        field.delegate = self
        field.target = self
        field.action = #selector(connectAction(_:))
        field.setAccessibilityLabel("Pairing text")
        let well = CardView()
        well.fill = Theme.composerFill; well.rim = Theme.composerRim; well.radius = Theme.Radius.code
        well.embed(field, insets: NSEdgeInsets(top: 9, left: 10, bottom: 9, right: 10))
        well.heightAnchor.constraint(equalToConstant: 76).isActive = true
        let paste = PillButton("Paste", target: self, action: #selector(pasteAction(_:)))
        enter.add(explain)
        enter.add(steps)
        enter.add(well)
        enter.add(problem)
        enter.add(Make.stack(.horizontal, spacing: 8, [Make.spacer(), paste, connect]))
        enter.setCustomSpacing(16, after: explain)
        enter.setCustomSpacing(14, after: steps)

        // Paired: where it is connecting to, how that is going, and the code to compare.
        for label in [address, standing, digits, compare] { label.alignment = .center }
        linking.add(address)
        linking.add(standing)
        linking.add(digits)
        linking.add(compare)
        linking.add(hints)
        linking.add(network, fill: false)
        linking.add(reassure)
        let buttons = Make.stack(.horizontal, spacing: 8, [forget, Make.spacer(), retry])
        if sheet { buttons.addArrangedSubview(done) }
        linking.add(buttons)
        linking.setCustomSpacing(4, after: address)
        linking.setCustomSpacing(18, after: standing)
        linking.setCustomSpacing(6, after: digits)
        linking.setCustomSpacing(16, after: compare)
        linking.setCustomSpacing(16, after: hints)
        linking.setCustomSpacing(20, after: reassure)
        reassure.alignment = .center
        done.keyEquivalent = "\r"
        show()
    }
    required init?(coder: NSCoder) { nil }

    /// Numbered or bulleted lines whose second lines hang under their words.
    private static func list(_ items: [String], numbered: Bool, font: NSFont, color: NSColor) -> NSAttributedString {
        let indent: CGFloat = numbered ? 18 : 13
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .left, location: indent, options: [:])]
        style.headIndent = indent
        style.paragraphSpacing = numbered ? 5 : 3
        let lines = items.enumerated().map { (numbered ? "\($0.offset + 1)." : "•") + "\t" + $0.element }
        return NSAttributedString(string: lines.joined(separator: "\n"), attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    func update(_ next: PairingState) {
        guard next != state else { return }
        state = next
        show()
    }

    private func show() {
        let entering = state.mode == .enter
        enter.isHidden = !entering
        linking.isHidden = entering
        connect.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        problem.isHidden = problem.stringValue.isEmpty
        guard !entering else { title.stringValue = "Pair with your Mac"; return }

        let connected = state.mode == .connected
        title.stringValue = connected ? "Connected to your Mac" : state.code == nil ? "Connecting to your Mac" : "Compare the code"
        address.stringValue = state.host + " · port " + String(state.port)
        if connected {
            standing.stringValue = state.hostVersion.isEmpty ? "" : "Provider Hub " + state.hostVersion
        } else {
            // "waiting" says the network path is not there yet, which the
            // status line alone does not.
            let path = state.link.hasPrefix("waiting") && !state.status.hasPrefix("Waiting") ? " Waiting for the network." : ""
            standing.stringValue = state.status + path
        }
        // With the code on screen the line under it says what to do.
        standing.isHidden = standing.stringValue.isEmpty || state.code != nil && !connected
        standing.textColor = connected ? Theme.secondaryInk : Theme.ink
        let code = state.code ?? ""
        digits.stringValue = code.count == 6 ? String(code.prefix(3)) + " " + String(code.suffix(3)) : code
        digits.isHidden = code.isEmpty || connected
        compare.isHidden = digits.isHidden
        digits.setAccessibilityLabel("Pairing code " + code.map(String.init).joined(separator: " "))

        var causes = ["Provider Hub is not open on that Mac, or Remote access is off in its Devices settings.",
                      "The two Macs are not on the same network, or not signed in to the same tailnet.",
                      "A firewall on that Mac is refusing connections to Provider Hub."]
        var permission = false
        // The Local Network permission exists from macOS 15; before that there is nothing to grant.
        if #available(macOS 15, *) {
            permission = true
            causes.append("This Mac has not been allowed to find devices on your local network.")
        }
        let reasons = NSMutableAttributedString(string: "Still trying. The usual reasons:\n",
                                                attributes: [.font: Theme.font(12), .foregroundColor: Theme.secondaryInk])
        reasons.append(Self.list(causes, numbered: false, font: Theme.font(12), color: Theme.secondaryInk))
        hints.attributedStringValue = reasons
        hints.isHidden = !state.slow
        network.isHidden = !(state.slow && permission)
        reassure.isHidden = !connected
        retry.title = connected ? "Disconnect" : "Try Again"
        retry.invalidateIntrinsicContentSize()
    }

    func controlTextDidChange(_ notification: Notification) {
        problem.stringValue = ""
        show()
    }

    @objc private func pasteAction(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        field.stringValue = text.trimmingCharacters(in: .whitespacesAndNewlines)
        problem.stringValue = ""
        show()
    }

    @objc private func connectAction(_ sender: Any?) {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let error = onConnect?(text) { problem.stringValue = error } else { problem.stringValue = ""; field.stringValue = "" }
        show()
    }

    @objc private func retryAction(_ sender: Any?) {
        if state.mode == .connected { onDisconnect?() } else { onRetry?() }
    }
    @objc private func forgetAction(_ sender: Any?) { onForget?() }
    @objc private func doneAction(_ sender: Any?) {
        guard let window, let parent = window.sheetParent else { return }
        parent.endSheet(window)
    }

    @objc private func openNetworkSettings(_ sender: Any?) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") { NSWorkspace.shared.open(url) }
    }
}
