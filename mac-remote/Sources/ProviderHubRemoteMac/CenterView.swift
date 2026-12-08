import AppKit
import ProviderHubRemoteCore

/// Everything the middle pane shows, worked out from the model once per refresh.
struct CenterState {
    var transcript: TranscriptSnapshot?
    var composer = ComposerState()
    var connected = false
    var approval: RemoteApproval?
    /// The chat an approval belongs to when it is not the one on screen.
    var approvalElsewhere: String?
    var questions: [RemoteQuestion] = []
    /// The live activity line's rows, each route's look, and a line of the remote's own (an upload).
    var activity: [Activity] = []
    var activityBrands: [String: Presentation] = [:]
    var activityNote = ""
    /// Messages banked for later in this chat.
    var scheduled: [RemoteValue] = []
    var accent = Theme.secondaryInk
    var notice: String?
    var noticeIsFailure = false
    var noticeClosable = false
    /// Shown instead of a transcript when no chat is selected.
    var emptyTitle = ""
    var emptyDetail = ""
    /// The welcome: the pane with no chat open, or the New Thread room's greeting.
    var welcome = WelcomeState()
    /// The chat on show has nothing in it yet: the New Thread room.
    var freshChat = false
}

/// How far the New Thread room's composer sits below the middle of the pane,
/// so the greeting above it centres with the composer.
private let freshColumnOffset: CGFloat = 40

/// The middle pane: the transcript, then the live activity line, whatever is
/// waiting on the user, what is banked for later, and the composer. The lines,
/// the cards and the composer keep to the transcript's reading column.
final class CenterView: FillView {
    let header = HeaderView()
    let transcript = TranscriptView(frame: .zero)
    let composer = ComposerView()
    let workspaceFooter = WorkspaceFooter()
    let activity = ActivityStrip()
    let approval = ApprovalCard()
    let notice = NoticeBar()
    let scheduled = ScheduledLine()
    let drafts = QuestionDrafts()
    var onAnswer: ((RemoteQuestion, [String: [String]], Bool) -> Void)?
    var onFiles: (([URL]) -> Void)?
    var onImage: ((String, Data) -> Void)?
    /// A chat dragged from the rail: whether this pane takes it at a zone, and
    /// what it does with it there (beside or under this pane, or in its place).
    var canDropChat: ((String, PaneDropZone) -> Bool)?
    var onDropChat: ((String, PaneDropZone) -> Void)?
    private let dropOverlay = PaneDropOverlay()

    /// The transcript's paper runs under the live line, the cards and the
    /// composer to the window's bottom edge, as on the Mac.
    private let dock = FillView(Theme.paper)
    private let column = Column(spacing: 8)
    private let cards = Column(spacing: 8)
    private let cardScroll = NSScrollView()
    private let emptyTitle = Make.label("", Theme.font(15, .semibold), Theme.ink)
    private let emptyDetail = Make.label("", Theme.font(12.5), Theme.secondaryInk, lines: 0)
    private var questionCards: [QuestionCard] = []
    private var columnWidth: NSLayoutConstraint!
    private var canAttach = false
    /// The Mac's seasonal touches and its sky, behind the reading pane; the
    /// composer's trim over it; the pill that hides them.
    private let sky = SkyBackdropView(frame: .zero)
    private let season = SeasonalBackdropView(frame: .zero)
    private let trim = ComposerTrimView(frame: .zero)
    private let hidePill = SeasonHidePill()
    /// The welcome over the sky: the pane with no chat open, or the New Thread room's greeting.
    let welcome = WelcomeView()
    private var roomy: NSLayoutConstraint!
    private var columnTop: NSLayoutConstraint!
    private var columnBottom: NSLayoutConstraint!
    private var columnCentred: NSLayoutConstraint!
    private var dockUnderHeader: NSLayoutConstraint!
    private var welcomeAbove: NSLayoutConstraint!
    private var welcomeCentred: NSLayoutConstraint!
    /// Whether the pane is laid out as the New Thread room (see `setFreshLayout`).
    private var freshLayout = false
    /// An added chat pane: the window's own pane carries the Hide snow pill.
    var isAdditionalPane = false { didSet { hidePill.allowed = !isAdditionalPane } }

    init() {
        super.init(Theme.paper)
        header.translatesAutoresizingMaskIntoConstraints = false
        transcript.translatesAutoresizingMaskIntoConstraints = false
        dock.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)
        for effect in [sky, season] as [NSView] {
            effect.translatesAutoresizingMaskIntoConstraints = false
            addSubview(effect)
        }
        welcome.translatesAutoresizingMaskIntoConstraints = false
        addSubview(welcome)
        addSubview(transcript)
        addSubview(dock)
        dock.addSubview(column)
        trim.translatesAutoresizingMaskIntoConstraints = false
        trim.composer = composer
        addSubview(trim)
        addSubview(hidePill)

        // The cards take the height they need, up to half the pane; past that
        // they scroll, so a long question never squeezes the transcript out.
        cards.add(approval)
        cards.add(notice)
        cardScroll.documentView = cards
        cardScroll.hasVerticalScroller = true
        cardScroll.autohidesScrollers = true
        cardScroll.borderType = .noBorder
        cardScroll.drawsBackground = true
        cardScroll.backgroundColor = Theme.paper
        cardScroll.verticalScrollElasticity = .none
        cardScroll.translatesAutoresizingMaskIntoConstraints = false
        column.add(activity)
        column.add(cardScroll)
        column.add(scheduled)
        column.add(composer.mentionList, fill: false)
        column.add(composer)
        column.add(workspaceFooter)
        // The lines bring their own room below them, as the Mac's do.
        column.setCustomSpacing(0, after: activity)
        column.setCustomSpacing(0, after: scheduled)

        emptyTitle.alignment = .center
        emptyDetail.alignment = .center
        addSubview(emptyTitle)
        addSubview(emptyDetail)
        // Over everything: where a chat dragged from the rail would go.
        dropOverlay.frame = bounds
        dropOverlay.autoresizingMask = [.width, .height]
        addSubview(dropOverlay)

        columnWidth = column.widthAnchor.constraint(lessThanOrEqualToConstant: Theme.column)
        let wide = column.widthAnchor.constraint(equalTo: dock.widthAnchor, constant: -Theme.margin * 2)
        wide.priority = .defaultHigh
        let natural = cardScroll.heightAnchor.constraint(equalTo: cards.heightAnchor)
        natural.priority = .defaultHigh
        roomy = transcript.heightAnchor.constraint(greaterThanOrEqualToConstant: 80)
        roomy.priority = NSLayoutConstraint.Priority(900)
        // The column's top and bottom are pinned to the dock, except in the New
        // Thread room, where the column centres and the greeting sits above it.
        columnTop = column.topAnchor.constraint(equalTo: dock.topAnchor, constant: 6)
        columnBottom = column.bottomAnchor.constraint(equalTo: dock.bottomAnchor, constant: -14)
        columnCentred = column.centerYAnchor.constraint(equalTo: dock.centerYAnchor, constant: freshColumnOffset)
        columnCentred.priority = .defaultHigh
        dockUnderHeader = dock.topAnchor.constraint(equalTo: header.bottomAnchor)
        welcomeAbove = welcome.bottomAnchor.constraint(equalTo: column.topAnchor, constant: -22)
        welcomeCentred = welcome.centerYAnchor.constraint(equalTo: centerYAnchor)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 36),
            transcript.topAnchor.constraint(equalTo: header.bottomAnchor),
            transcript.leadingAnchor.constraint(equalTo: leadingAnchor),
            transcript.trailingAnchor.constraint(equalTo: trailingAnchor),
            transcript.bottomAnchor.constraint(equalTo: dock.topAnchor),
            roomy,
            dock.leadingAnchor.constraint(equalTo: leadingAnchor),
            dock.trailingAnchor.constraint(equalTo: trailingAnchor),
            dock.bottomAnchor.constraint(equalTo: bottomAnchor),
            column.centerXAnchor.constraint(equalTo: dock.centerXAnchor),
            columnTop, columnBottom,
            column.topAnchor.constraint(greaterThanOrEqualTo: dock.topAnchor, constant: 6),
            columnWidth, wide,
            welcome.centerXAnchor.constraint(equalTo: centerXAnchor),
            welcome.topAnchor.constraint(greaterThanOrEqualTo: header.bottomAnchor, constant: 12),
            welcome.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            welcome.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
            welcomeCentred,
            cards.topAnchor.constraint(equalTo: cardScroll.contentView.topAnchor),
            cards.leadingAnchor.constraint(equalTo: cardScroll.contentView.leadingAnchor),
            cards.trailingAnchor.constraint(equalTo: cardScroll.contentView.trailingAnchor),
            natural,
            cardScroll.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, multiplier: 0.5),
            composer.mentionList.widthAnchor.constraint(equalToConstant: 280),
            emptyTitle.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyTitle.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 2),
            emptyDetail.topAnchor.constraint(equalTo: emptyTitle.bottomAnchor, constant: 6),
            emptyDetail.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyDetail.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            emptyDetail.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
        for effect in [sky, season, trim] as [NSView] {
            NSLayoutConstraint.activate([
                effect.topAnchor.constraint(equalTo: header.bottomAnchor),
                effect.leadingAnchor.constraint(equalTo: leadingAnchor),
                effect.trailingAnchor.constraint(equalTo: trailingAnchor),
                effect.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            hidePill.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            hidePill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(effectsChanged(_:)), name: Effects.changed, object: nil)
        effectsChanged(nil)
        registerForDraggedTypes(ComposerDrop.types + [ChatDrag.type])
    }

    /// Seasonal touches or the sky draw behind the reading pane: the
    /// transcript and the dock let them through, over this view's paper.
    @objc private func effectsChanged(_ note: Notification?) {
        let through = Effects.drawsBehind
        transcript.seeThrough = through
        dock.fill = through ? .clear : Theme.paper
        needsLayout = true
    }

    override func layout() {
        super.layout()
        trim.needsDisplay = true
    }
    required init?(coder: NSCoder) { nil }

    var zoom: CGFloat = 1 {
        didSet {
            guard zoom != oldValue else { return }
            columnWidth.constant = (Theme.column * zoom).rounded()
            transcript.zoom = zoom
        }
    }

    func update(_ state: CenterState, header next: HeaderState) {
        header.update(next)
        let chosen = state.transcript != nil
        // The New Thread room is a chat with nothing in it yet. The pane with no
        // chat open shows its welcome too, except in an added pane.
        let fresh = chosen && state.freshChat
        let showsWelcome = fresh || (!chosen && state.welcome.kind == .chooseChat && !isAdditionalPane)
        welcome.isHidden = !showsWelcome
        welcome.update(showsWelcome ? state.welcome : WelcomeState())
        setFreshLayout(fresh)
        transcript.isHidden = !chosen || fresh
        dock.isHidden = !chosen
        trim.isHidden = !chosen
        // The sky stays with the chat: behind the New Thread room's greeting,
        // then behind its thread once the first turn brings the transcript back.
        sky.behindChat = chosen
        sky.behindThread = chosen && !fresh
        emptyTitle.isHidden = chosen || showsWelcome
        emptyDetail.isHidden = chosen || showsWelcome
        emptyTitle.stringValue = state.emptyTitle
        emptyDetail.stringValue = state.emptyDetail
        transcript.show(state.transcript)
        composer.update(state.composer)
        workspaceFooter.update(folder: state.composer.folder, git: state.composer.git)
        guard chosen else { return }
        canAttach = state.composer.canAttach && state.composer.enabled && !state.composer.sendingFiles
        activity.update(rows: state.activity, brands: state.activityBrands, note: state.activityNote, zoom: zoom)
        scheduled.update(state.scheduled, accent: state.accent, zoom: zoom)
        approval.update(state.approval, elsewhere: state.approvalElsewhere, enabled: state.connected)
        notice.update(state.notice, failure: state.noticeIsFailure, closable: state.noticeClosable)
        show(state.questions, accent: state.accent, enabled: state.connected)
        cardScroll.isHidden = cards.arrangedSubviews.allSatisfy(\.isHidden)
    }

    /// The New Thread room lays the greeting and the composer out in the pane's
    /// middle with the transcript gone; the first turn settles the composer to
    /// the bottom and brings the transcript back, as the Mac's room does.
    private func setFreshLayout(_ fresh: Bool) {
        guard fresh != freshLayout else { return }
        freshLayout = fresh
        roomy.isActive = !fresh
        dockUnderHeader.isActive = fresh
        columnTop.isActive = !fresh
        columnBottom.isActive = !fresh
        columnCentred.isActive = fresh
        welcomeAbove.isActive = fresh
        welcomeCentred.isActive = !fresh
        needsLayout = true
    }

    /// One card per pending question, between the approval and the notice.
    /// Cards are rebuilt only when the questions themselves change, so a
    /// half-chosen answer survives everything else that refreshes the pane.
    private func show(_ questions: [RemoteQuestion], accent: NSColor, enabled: Bool) {
        if questionCards.map(\.question) != questions {
            questionCards.forEach { $0.removeFromSuperview() }
            questionCards = questions.map { question in
                QuestionCard(question, accent: accent, drafts: drafts) { [weak self] answers, dismiss in
                    self?.onAnswer?(question, answers, dismiss)
                }
            }
            for (index, card) in questionCards.enumerated() { cards.add(card, at: 1 + index) }
        }
        questionCards.forEach { $0.enabled = enabled }
    }

    // MARK: Dropped files, and chats from the rail

    private func accepts(_ sender: NSDraggingInfo) -> Bool {
        canAttach && !dock.isHidden && ComposerDrop.supports(sender.draggingPasteboard)
    }

    /// The zone a dragged chat would land in, or nil when this pane takes none.
    func chatZone(_ chat: String, at point: NSPoint) -> PaneDropZone? {
        guard let canDropChat else { return nil }
        let zone = PaneDropZone.at(point, in: bounds.size) { canDropChat(chat, $0) }
        return canDropChat(chat, zone) ? zone : nil
    }

    private func chatOperation(_ sender: NSDraggingInfo) -> NSDragOperation? {
        guard let chat = ChatDrag.chat(sender.draggingPasteboard) else { return nil }
        dropOverlay.zone = chatZone(chat, at: convert(sender.draggingLocation, from: nil))
        return dropOverlay.zone == nil ? [] : .copy
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        chatOperation(sender) ?? (accepts(sender) ? .copy : [])
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        chatOperation(sender) ?? (accepts(sender) ? .copy : [])
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropOverlay.zone = nil }
    override func draggingEnded(_ sender: NSDraggingInfo) { dropOverlay.zone = nil }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let chat = ChatDrag.chat(sender.draggingPasteboard) {
            let zone = chatZone(chat, at: convert(sender.draggingLocation, from: nil))
            dropOverlay.zone = nil
            guard let zone else { return false }
            onDropChat?(chat, zone)
            return true
        }
        guard accepts(sender) else { return false }
        return ComposerDrop.receive(sender.draggingPasteboard,
            files: { urls in self.onFiles?(urls); return true },
            image: { name, data in self.onImage?(name, data); return true })
    }

    /// For tests: the zone the overlay previews.
    var previewedDrop: PaneDropZone? { dropOverlay.zone }
    /// For tests: whether the sky sits behind the chat, and behind its thread.
    var skyPlacement: (chat: Bool, thread: Bool, showing: Bool) { (sky.behindChat, sky.behindThread, sky.isShowing) }
    /// For snapshots: the preview as a chat held over `zone` shows it.
    func showDropPreview(_ zone: PaneDropZone?) { dropOverlay.zone = zone }
}
