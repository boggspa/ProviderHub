import AppKit
import ProviderHubRemoteCore

// The composer's two popovers: the roster picker from the model chip and the
// schedule panel from the clock (or the docked line of banked messages). Each
// belongs to the chat it was opened on and closes when another is shown. The
// content is opaque; only the popover's own frame and arrow are the system's.
// They do not animate, so nothing moves but the running spinner.

/// Anything shown from a control of the composer: opened by one click on that
/// control and closed by the next, which a transient popover would otherwise
/// read as a click outside it followed by a fresh request to open.
class ComposerPopover: NSObject, NSPopoverDelegate {
    let model: RemoteModel
    /// Called once it has closed, however that happened.
    var onClosed: (() -> Void)?
    private(set) var popover: NSPopover?
    /// The chat it belongs to.
    private(set) var owner: String?
    private var closedAt = Date.distantPast

    init(model: RemoteModel) {
        self.model = model
        super.init()
    }

    var isShown: Bool { popover?.isShown == true }

    /// False when this click only closed it.
    func opens() -> Bool {
        if isShown { close(); return false }
        return Date().timeIntervalSince(closedAt) > 0.3
    }

    func present(_ content: NSViewController, from anchor: NSView) {
        owner = model.selectedChatID
        let popover = NSPopover()
        popover.contentViewController = content
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        self.popover = popover
        // Above the control: the composer sits at the foot of the window.
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: anchor.isFlipped ? .minY : .maxY)
    }

    /// A modal prompt is up over it: it must not close under the prompt.
    func hold(_ held: Bool) { popover?.behavior = held ? .applicationDefined : .transient }

    /// The popover outlived its chat: nothing it drafted belongs to the one now shown.
    var orphaned: Bool { owner != model.selectedChatID }

    func close() { popover?.close() }

    func popoverDidClose(_ notification: Notification) {
        closedAt = Date()
        popover = nil
        owner = nil
        closed()
        onClosed?()
    }

    /// Lets go of what the content held.
    func closed() {}
}

/// The roster picker's popover. A solo choice applies at once without closing
/// it, and the Mac's answer reaches the composer, as on the Mac. A Team change stays open until
/// the Mac has answered, so a refusal shows in the picker's footer: the Mac
/// acknowledges `configure_team` as soon as it takes it, then publishes its
/// Team panel, with the new roster or with the refusal as its notice, and
/// from options version 4 with the request it answers.
final class RosterPopover: ComposerPopover {
    private let presets: UserDefaults
    private(set) var picker: RosterPicker?
    /// The Team change is on its way to the Mac.
    private var sending = false
    /// It was taken: the request whose Team panel answers it, and for an
    /// older Mac, how the Team and the notices stood when it was sent.
    private var awaiting: (team: RemoteValue, notices: [String], request: String?)?
    private var deadline: DispatchWorkItem?
    /// The Mac's refusal of the last Team change.
    private var refusal = ""
    /// What the picker was last given, so a refresh that changes none of it costs nothing.
    private var shown: Inputs?

    private struct Inputs: Equatable {
        var team: RemoteValue
        var configuration: RemoteValue
        var models: [RemoteValue]
        var running: Bool
        var disabled: Bool
        var pending: Bool
        var notice: String
    }

    init(model: RemoteModel, presets: UserDefaults = .standard) {
        self.presets = presets
        super.init(model: model)
    }

    func show(from anchor: NSView) {
        guard opens() else { return }
        let picker = RosterPicker(roster: model.roster, presets: presets)
        picker.onCommit = { [weak self] in self?.commit($0) }
        picker.onApplySolo = { [weak self] in self?.apply(choice: $0, effort: $1, speed: $2) }
        picker.onRefresh = { [weak self] in self?.model.refreshOptions() }
        picker.onClose = { [weak self] in self?.close() }
        picker.onModal = { [weak self] in self?.hold($0) }
        self.picker = picker
        shown = nil
        refusal = ""
        update()
        present(picker, from: anchor)
    }

    /// The picker as `show` opens it, with no popover around it: for the
    /// snapshots, which draw it alone as the Mac's render harness does.
    func detachedPicker(settings: Bool = false) -> RosterPicker {
        let picker = RosterPicker(roster: model.roster, presets: presets)
        // As `show` wires it, so a solo snapshot draws the instant-apply footer.
        picker.onApplySolo = { _, _, _ in }
        self.picker = picker
        shown = nil
        _ = picker.view
        update()
        if settings { picker.showSettings(true) }
        return picker
    }

    /// Reads the model into the picker, on every refresh while it is open.
    func update() {
        guard let picker else { return }
        if popover != nil, orphaned { close(); return }
        if let awaiting {
            if let request = awaiting.request, model.teamAnswersNamed {
                // The Mac names the change its Team panel answers: taken, or
                // kept as it was with the reason as the panel's notice.
                if model.store.controlRequests["team"] == request {
                    stopWaiting()
                    let notice = model.store.controlNotices["team"] ?? ""
                    guard !notice.isEmpty else { close(); return }
                    refusal = notice
                }
            } else if model.store.notices != awaiting.notices, let notice = model.store.notices.last {
                // An older Mac: a new notice says why it kept the Team as it was.
                stopWaiting()
                refusal = notice
            } else if model.team != awaiting.team {
                stopWaiting()
                close()
                return
            }
        }
        let roster = model.roster
        let inputs = Inputs(team: model.team, configuration: model.configuration, models: model.models, running: model.runIsOpen,
                            disabled: roster.teamOn ? !model.teamEditable : !model.canChooseSettings,
                            pending: sending || awaiting != nil, notice: refusal)
        guard inputs != shown else { return }
        shown = inputs
        picker.update(choices: model.pickerChoices, models: inputs.models, roster: roster, disabled: inputs.disabled,
                      pending: inputs.pending, notice: inputs.notice)
    }

    /// A solo choice applies as it is made; the popover stays open for the
    /// next (an effort after a model, say) until Return, Escape or a click away.
    private func apply(choice: String, effort: String, speed: String) {
        guard !orphaned else { close(); return }
        model.commitRoster(.model(choice: choice, effort: effort, speed: speed)) { _, _ in }
    }

    private func commit(_ commit: ChatRosterCommit) {
        guard !orphaned else { close(); return }
        guard case .team = commit else {
            model.commitRoster(commit) { _, _ in }
            close()
            return
        }
        refusal = ""
        sending = true
        let team = model.team, notices = model.store.notices
        model.commitRoster(commit) { [weak self] refused, request in
            guard let self, self.sending else { return }
            self.sending = false
            if let refused {
                self.refusal = refused
            } else {
                self.awaiting = (team, notices, request)
                // An older Mac answers a change that leaves the Team exactly
                // as it was with the same panel, so after a moment it has
                // been taken. A Mac that names its answers is waited for
                // longer, in case the answer is lost to a resync.
                let deadline = DispatchWorkItem { [weak self] in
                    guard let self, self.awaiting != nil else { return }
                    self.stopWaiting()
                    self.close()
                }
                self.deadline = deadline
                let named = request != nil && self.model.teamAnswersNamed
                DispatchQueue.main.asyncAfter(deadline: .now() + (named ? 10 : 2), execute: deadline)
            }
            self.update()
        }
        update()
    }

    private func stopWaiting() {
        awaiting = nil
        deadline?.cancel()
        deadline = nil
    }

    override func closed() {
        stopWaiting()
        sending = false
        refusal = ""
        picker = nil
        shown = nil
    }
}

/// The schedule panel's popover. Send later banks the draft, its files
/// uploaded first (RemoteModel holds Send meanwhile, as for an upload), and
/// closes once the Mac has it; a refusal stays on the panel. Each action on
/// a banked message waits for the Mac's answer.
final class SchedulePopover: ComposerPopover {
    /// A refusal that arrived after the panel had gone.
    var onNotice: ((String) -> Void)?
    private(set) var panel: SchedulePanel?
    /// The draft is on its way to the Mac's bank, its files first.
    private(set) var scheduling = false
    /// An action on a banked message awaits the Mac.
    private var working = false
    private var notice = ""

    func show(from anchor: NSView) {
        guard opens() else { return }
        let panel = SchedulePanel(draft: model.hasDraft)
        panel.onSchedule = { [weak self] in self?.schedule(at: $0) }
        panel.onChangeTime = { [weak self] item, due in
            self?.run { done in
                self?.model.scheduledAction("schedule_edit", item, due: due) { refusal in
                    if refusal == nil { self?.panel?.showList() }
                    done(refusal)
                }
            }
        }
        panel.onSendNow = { [weak self] item in self?.run { done in self?.model.scheduledAction("schedule_send", item, completion: done) } }
        panel.onCancel = { [weak self] item in self?.run { done in self?.model.scheduledAction("schedule_cancel", item, completion: done) } }
        panel.onEdit = { [weak self] item in
            guard let self else { return }
            // It closes onto the composer, so a refusal shows there.
            self.model.editScheduled(item) { [weak self] refusal in if let refusal { self?.onNotice?(refusal) } }
            self.close()
        }
        panel.onClose = { [weak self] in self?.close() }
        self.panel = panel
        notice = ""
        update()
        present(panel, from: anchor)
    }

    /// The panel as `show` opens it, with no popover around it, for the snapshots.
    func detachedPanel() -> SchedulePanel {
        let panel = SchedulePanel(draft: model.hasDraft)
        self.panel = panel
        _ = panel.view
        update()
        return panel
    }

    /// Reads the model into the panel, on every refresh while it is open.
    func update() {
        guard let panel else { return }
        if popover != nil, orphaned { close(); return }
        let items = model.scheduled
        panel.update(draft: model.hasDraft || scheduling, items: items, editable: Set(items.filter(model.editable).map { $0["id"].text }),
                     working: working || scheduling, notice: notice)
    }

    private func schedule(at due: Date) {
        guard !scheduling else { return }
        scheduling = true
        notice = ""
        update()
        model.scheduleDraft(at: due) { [weak self] refusal in
            guard let self else { return }
            self.scheduling = false
            if let refusal {
                if self.panel != nil { self.notice = refusal; self.update() } else { self.onNotice?(refusal) }
            } else {
                self.close()
            }
        }
    }

    /// One action at a time; a refusal stays on the panel.
    private func run(_ action: (@escaping (String?) -> Void) -> Void) {
        guard !working else { return }
        working = true
        notice = ""
        update()
        action { [weak self] refusal in
            guard let self else { return }
            self.working = false
            if let refusal {
                if self.panel != nil { self.notice = refusal } else { self.onNotice?(refusal) }
            }
            self.update()
        }
    }

    override func closed() {
        panel = nil
        notice = ""
    }
}
