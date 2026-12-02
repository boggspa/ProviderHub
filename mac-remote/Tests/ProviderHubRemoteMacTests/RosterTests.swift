import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The composer's roster on the remote: the chip, the picker and what it
/// sends, over the rules ProviderHubRemoteCore shares with the Mac app and the
/// iOS companion (ChatPickerRules.swift, CompanionPicker.swift).
final class RosterTests: RemoteTestCase {
    private func picker(_ model: RemoteModel, presets: UserDefaults? = nil) -> RosterPicker {
        let picker = RosterPicker(roster: model.roster, presets: presets ?? defaults())
        _ = picker.view
        picker.update(choices: model.pickerChoices, models: model.models, roster: model.roster,
                      disabled: model.roster.teamOn ? !model.teamEditable : !model.configurable, pending: false, notice: "")
        return picker
    }

    private func typed(_ text: String, into field: NSTextField, of picker: RosterPicker) {
        field.stringValue = text
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    // MARK: The roster

    func testATeamReadsAsItsSeatsKeepingEachMembersID() {
        let (model, _) = make("team")
        let roster = model.roster
        XCTAssertTrue(roster.teamOn)
        XCTAssertTrue(roster.working)
        XCTAssertEqual(roster.seats.map(\.name), ["Sol", "Opus", "Medium"])
        XCTAssertEqual(roster.seats.map(\.member), ["m1", "m2", "m3"])
        XCTAssertEqual(roster.seats.map(\.choice), ["codex/gpt-6.1-sol|", "claude/opus|", "mistral/mistral-medium|"])
        XCTAssertEqual(roster.run.mode, "contribution")
        XCTAssertEqual(roster.run.contextTokens, 200_000)
        XCTAssertEqual(roster.run.processes, 3)
        XCTAssertTrue(roster.stored.isEmpty)
    }

    func testASoloChatIsOneSeatAndATeamSwitchedOffIsOfferedBack() {
        let (model, _) = make("picker-off")
        let roster = model.roster
        XCTAssertFalse(roster.teamOn)
        XCTAssertEqual(roster.seats.count, 1)
        XCTAssertEqual(roster.seats[0].choice, "codex/gpt-6.1-sol|")
        XCTAssertEqual(roster.seats[0].effort, "high")
        XCTAssertEqual(roster.seats[0].name, "GPT 6.1 Sol")
        XCTAssertNil(roster.seats[0].member)
        XCTAssertEqual(roster.stored.map(\.name), ["Sol", "Opus", "Medium"])
    }

    func testATeamChangeSendsItsMembersByIDWithTheRunSettings() {
        let (model, transport) = make("team")
        var seats = model.roster.seats
        let added = ChatRoster.newSeat(after: seats[0], taken: seats.map(\.name), choices: model.pickerChoices)
        XCTAssertEqual(added?.name, "GPT 6.1 Sol")
        XCTAssertEqual(added?.effort, "high")
        seats.append(added!)
        let run = ChatRosterRun(mode: "task", minutes: "30", tokens: "", contextTokens: 400_000, processes: 4)
        var answers: [String?] = []
        model.commitRoster(.team(enabled: true, seats: seats, run: run)) { answers.append($0) }
        let sent = control(transport, "configure_team")
        XCTAssertEqual(sent?.chat, Fixtures.team)
        let arguments = sent?.arguments ?? [:]
        XCTAssertEqual(arguments["enabled"], .bool(true))
        XCTAssertEqual(arguments["members"]?.rows.map { $0["id"].text }, ["m1", "m2", "m3", ""])
        XCTAssertEqual(arguments["members"]?.rows.last?["choice"], .string("codex/gpt-6.1-sol|"))
        XCTAssertEqual(arguments["members"]?.rows.first?["responsibility"], .string("Importer and renderer"))
        XCTAssertEqual(arguments["execution"]?["mode"], .string("task"))
        XCTAssertEqual(arguments["execution"]?["minutes"], .number(30))
        XCTAssertEqual(arguments["execution"]?["tokens"], .null)
        XCTAssertEqual(arguments["execution"]?["contextTokens"], .number(400_000))
        XCTAssertEqual(arguments["execution"]?["processes"], .number(4))
        XCTAssertTrue(answers.isEmpty, "nothing is answered before the Mac says so")
        ack(model, sent, ok: false, error: "Wait for the active work to stop.")
        XCTAssertEqual(answers, ["Wait for the active work to stop."])
    }

    func testOneSeatWithoutATeamConfiguresTheChatItself() {
        let (model, transport) = make("picker-solo")
        var answered = false
        model.commitRoster(.model(choice: "claude/opus|", effort: "max", speed: "")) { _ in answered = true }
        let sent = control(transport, "configure")
        XCTAssertEqual(sent?.arguments?["choice"], .string("claude/opus|"))
        XCTAssertEqual(sent?.arguments?["effort"], .string("max"))
        XCTAssertEqual(sent?.arguments?["speed"], .string(""))
        XCTAssertEqual(sent?.arguments?["expectedWorkspace"], .string(Fixtures.workspace))
        XCTAssertTrue(answered, "a model change answers at once and reports through the composer")
    }

    func testPresetsKeepARosterAndItsRunSettingsOnThisMac() {
        let (model, _) = make("team")
        let store = defaults()
        let run = ChatRosterRun(mode: "task", minutes: "45", tokens: "100000", contextTokens: 400_000, processes: 6)
        let preset = ChatTeamPreset(name: "  Kamino crew ", seats: model.roster.seats, run: run)
        XCTAssertEqual(preset?.name, "Kamino crew")
        ChatTeamPresets.store([preset!], in: store)
        let loaded = ChatTeamPresets.load(from: store)
        XCTAssertEqual(loaded.map(\.name), ["Kamino crew"])
        let seats = loaded[0].seats { choice in model.pickerChoices.first { $0.id == choice }?.label ?? "" }
        XCTAssertEqual(seats.map(\.name), ["Sol", "Opus", "Medium"])
        XCTAssertEqual(seats.map(\.member), [nil, nil, nil], "a preset's seats join as new members")
        XCTAssertEqual(seats.map(\.choice), model.roster.seats.map(\.choice))
        XCTAssertEqual(loaded[0].run, run)
        XCTAssertNil(ChatTeamPreset(name: " ", seats: model.roster.seats, run: run))
        XCTAssertNil(ChatTeamPreset(name: "Bad limits", seats: model.roster.seats, run: ChatRosterRun(minutes: "soon")))
    }

    // MARK: The chip

    func testTheChipShowsTheModelOrTheTeamsMarks() {
        let (team, _) = make("team")
        let marks = team.rosterChip(team.selectedChat!)
        XCTAssertEqual(marks.members.count, 3)
        XCTAssertEqual(marks.working, [false, true, false])
        XCTAssertTrue(marks.opens, "a working Team still takes changes, at each member's next safe point")
        XCTAssertEqual(marks.value, "3 members: Sol, Opus, Medium")

        let (solo, _) = make("chat")
        let running = solo.rosterChip(solo.selectedChat!)
        XCTAssertTrue(running.members.isEmpty)
        XCTAssertEqual(running.name, "GPT 6.1 Sol")
        XCTAssertEqual(running.detail, "High")
        XCTAssertFalse(running.opens, "a solo chat keeps the model it is using until the turn ends")
        XCTAssertEqual(running.help, "Codex. The model can change once the chat is idle.")

        let (idle, _) = make("picker-solo")
        XCTAssertTrue(idle.rosterChip(idle.selectedChat!).opens)
    }

    func testTheContextRingWaitsForTheMacsFigure() {
        let (model, _) = make("context")
        XCTAssertEqual(model.contextUse?.used, 172_900)
        XCTAssertEqual(model.contextUse?.limit, 950_000)
        let (today, _) = make("chat")
        XCTAssertNil(today.contextUse, "hosts so far send no token use, so there is no ring")
        let ring = ContextRing()
        ring.show(used: 172_900, limit: 950_000, accent: .systemPurple)
        XCTAssertFalse(ring.isHidden)
        XCTAssertEqual(ring.toolTip, "18% of context used · 172.9K / 950.0K")
        ring.show(used: nil, limit: 950_000, accent: .systemPurple)
        XCTAssertTrue(ring.isHidden)
    }

    // MARK: The picker

    func testThePickerDraftsATeamAndSaysWhatStopsIt() {
        let (model, _) = make("picker-solo")
        let picker = picker(model)
        XCTAssertEqual(picker.shown.commit, "Use model")
        XCTAssertEqual(picker.shown.status, "Enabled in Provider Hub")
        var sent: [ChatRosterCommit] = []
        picker.onCommit = { sent.append($0) }

        picker.perform(NSSelectorFromString("addSeat:"), with: nil)
        XCTAssertEqual(picker.shown.seats.map(\.name), ["GPT 6.1 Sol", "GPT 6.1 Sol 2"])
        XCTAssertEqual(picker.shown.selected, picker.shown.seats[1].id, "the new seat is the one being edited")
        XCTAssertEqual(picker.shown.commit, "Start Team")
        XCTAssertTrue(picker.shown.enabled)

        // Two members one tag cannot tell apart are refused before the Mac sees them.
        let name = views(NSTextField.self, in: picker.view).first { $0.placeholderString == "Name" }!
        typed("gpt 6.1 sol", into: name, of: picker)
        XCTAssertEqual(picker.shown.status, "Give each member a different name, so an @name tag reaches one member.")
        XCTAssertTrue(picker.shown.warning)
        XCTAssertFalse(picker.shown.enabled)

        typed("Scout", into: name, of: picker)
        XCTAssertFalse(picker.shown.warning)
        picker.perform(NSSelectorFromString("commit:"), with: nil)
        guard case let .team(enabled, seats, _)? = sent.last else { return XCTFail("no Team commit") }
        XCTAssertTrue(enabled)
        XCTAssertEqual(seats.map(\.name), ["GPT 6.1 Sol", "Scout"])
    }

    func testAWorkingTeamCannotDropToOneModel() {
        let (model, _) = make("picker-team")
        let picker = picker(model)
        XCTAssertEqual(picker.shown.commit, "Save Team")
        XCTAssertEqual(picker.shown.status, "The Team is working: changes land at each member's next safe point.")
        XCTAssertFalse(picker.shown.warning)
        picker.perform(NSSelectorFromString("removeSeat:"), with: nil)
        picker.perform(NSSelectorFromString("removeSeat:"), with: nil)
        XCTAssertEqual(picker.shown.seats.count, 1)
        XCTAssertEqual(picker.shown.status, "Stop the Team first to go back to one model.")
        XCTAssertFalse(picker.shown.enabled)
    }

    func testTheOptionsMenuOffersRunSettingsPresetsAndTeamOff() {
        let (model, _) = make("picker-six")
        let store = defaults()
        let preset = ChatTeamPreset(name: "Kamino crew", seats: Array(model.roster.seats.prefix(3)), run: model.roster.run)!
        ChatTeamPresets.store([preset], in: store)
        let picker = picker(model, presets: store)
        let menu = picker.optionsMenu()
        XCTAssertEqual(menu.items.map(\.title), ["Run settings…", "Team presets", "", "Turn Team off"])
        XCTAssertTrue(menu.items[1].isEnabled)
        XCTAssertTrue(menu.items[3].isEnabled)
        let presets = menu.items[1].submenu!
        XCTAssertEqual(presets.items.map(\.title), ["Save as preset…", "", "Kamino crew", "", "Delete preset"])

        // A preset drafts its seats as new members, with its run settings.
        picker.perform(NSSelectorFromString("applyPreset:"), with: presets.items[2])
        XCTAssertEqual(picker.shown.seats.map(\.name), ["Sol", "Opus", "Medium"])
        XCTAssertEqual(picker.shown.seats.map(\.member), [nil, nil, nil])

        var sent: [ChatRosterCommit] = []
        picker.onCommit = { sent.append($0) }
        picker.perform(NSSelectorFromString("turnTeamOff:"), with: nil)
        guard case let .team(enabled, seats, _)? = sent.last else { return XCTFail("no Team commit") }
        XCTAssertFalse(enabled, "off keeps the roster, so it can be restored as it is")
        XCTAssertEqual(seats.count, 3)

        // A working Team keeps its presets until it stops, and cannot be switched off.
        let (working, _) = make("picker-team")
        let busy = self.picker(working).optionsMenu()
        XCTAssertFalse(busy.items[1].isEnabled)
        XCTAssertFalse(busy.items[3].isEnabled)
    }

    func testRunSettingsAreTheSecondPageAndEscapeComesBack() {
        let (model, _) = make("picker-run")
        let picker = picker(model)
        picker.showSettings(true)
        XCTAssertTrue(picker.shown.settings)
        let fields = views(NSTextField.self, in: picker.view).filter { $0.placeholderString == "No limit" }
        XCTAssertEqual(fields.map(\.stringValue), ["60", "4000000"])
        // The page's fields answer to the page, which hands the picker the new settings.
        fields[0].stringValue = "0"
        fields[0].delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: fields[0]))
        XCTAssertEqual(picker.shown.status, "Use whole numbers: 1–10,080 minutes or 1–2 billion tokens. Leave run limits blank for no limit.")
        XCTAssertFalse(picker.shown.enabled)
        picker.cancelOperation(nil)
        XCTAssertFalse(picker.shown.settings)
    }

    // MARK: The popover

    func testATeamChangeWaitsForTheMacAndKeepsItsRefusal() throws {
        _ = NSApplication.shared
        let (model, transport) = make("picker-six")
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 600, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        // Closing must not release the window under ARC as well: the over-release
        // crashed a later test when the window's order-in animation let go of it.
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let anchor = NSView(frame: NSRect(x: 200, y: 20, width: 80, height: 26))
        window.contentView?.addSubview(anchor)
        window.orderFrontRegardless()
        defer { window.close() }
        let popover = RosterPopover(model: model, presets: defaults())
        popover.show(from: anchor)
        guard popover.isShown, let picker = popover.picker else { throw XCTSkip("NSPopover does not show in this test host") }

        picker.perform(NSSelectorFromString("commit:"), with: nil)
        let first = control(transport, "configure_team")
        XCTAssertNotNil(first)
        ack(model, first)
        popover.update()
        XCTAssertTrue(popover.isShown, "taken, but not yet answered")

        // The Mac keeps the Team as it was and says why, in its Team panel.
        let unchanged = Fixtures.teamPanel(Fixtures.trio + [("Scout", "sol", "Find reference captures"), ("Pax", "mistral", "Packaging"),
                                                            ("Lin", "opus", "Tests")], working: nil)
        deliver(model, ["event": "control", "chat": Fixtures.team, "panel": "team", "value": unchanged,
                        "notice": "Wait for the active work to stop."])
        popover.update()
        XCTAssertTrue(popover.isShown)
        XCTAssertEqual(picker.shown.status, "Wait for the active work to stop.")
        XCTAssertTrue(picker.shown.warning)

        // Asked again, it is taken: the new Team panel closes the picker.
        picker.perform(NSSelectorFromString("commit:"), with: nil)
        ack(model, control(transport, "configure_team"))
        var changed = unchanged
        changed["status"] = "working"
        deliver(model, ["event": "control", "chat": Fixtures.team, "panel": "team", "value": changed, "notice": ""])
        popover.update()
        XCTAssertFalse(popover.isShown)
    }

    // MARK: The browser and a new chat

    func testTheBrowserMovesWithTheArrowsAndCommitsWithReturn() {
        let (model, _) = make("picker-solo")
        let browser = ModelBrowser()
        browser.frame = NSRect(x: 0, y: 0, width: 524, height: 440)
        var changes: [PickerSelection] = []
        var commits = 0, escapes = 0
        browser.onChange = { changes.append($0) }
        browser.onCommit = { commits += 1 }
        browser.onEscape = { escapes += 1 }
        browser.update(choices: model.pickerChoices, models: model.models, selection: PickerSelection(choice: "codex/gpt-6.1-sol|", effort: "xhigh"),
                       refreshable: true)
        let editor = NSTextView()
        func press(_ selector: Selector) { _ = browser.control(browser.searchField, textView: editor, doCommandBy: selector) }
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(changes.last, PickerSelection(choice: "codex/gpt-6.1-luna|", effort: ""), "Luna has no Extra high, so it takes its own default")
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(commits, 1)
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(escapes, 1)

        // Typing searches every provider at once.
        browser.searchField.stringValue = "opus"
        browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.searchField))
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(changes.last?.choice, "claude/opus|")
    }

    func testANewChatStartsFromTheChatOnScreenAndAsksTheMacForIt() {
        let (model, transport) = make("picker-solo")
        let sheet = NewChatSheet(model: model)
        XCTAssertEqual(sheet.selection, PickerSelection(choice: "codex/gpt-6.1-sol|", effort: "high"))
        sheet.browser.onChange?(PickerSelection(choice: "claude/opus|", effort: "max"))
        sheet.perform(NSSelectorFromString("createChat:"), with: nil)
        XCTAssertEqual(control(transport, "remote_create")?.arguments,
                       ["choice": .string("claude/opus|"), "workspace": .string(Fixtures.workspace), "effort": .string("max")])
    }

    // MARK: The inspector

    func testTheInspectorsTeamTabStopsAndStartsMembers() {
        let (model, transport) = make("team")
        let inspector = InspectorView()
        inspector.frame = NSRect(x: 0, y: 0, width: 320, height: 900)
        inspector.onControl = { model.control($0, $1) }
        inspector.show(.team)
        inspector.update(model)
        inspector.layoutSubtreeIfNeeded()
        let buttons = views(GlyphButton.self, in: inspector)
        let stop = buttons.first { $0.accessibilityLabel() == "Stop Opus" }
        XCTAssertEqual(stop?.isEnabled, true)
        stop?.performClick(nil)
        XCTAssertEqual(control(transport, "team_member_stop")?.arguments, ["member": .string("m2")])
        XCTAssertFalse(buttons.contains { $0.accessibilityLabel()?.hasPrefix("Start") == true }, "queued members wait their turn")

        // Edit opens the roster picker from the pane, as the Mac's does.
        var edited = false
        inspector.onEditTeam = { _ in edited = true }
        let edit = views(PillButton.self, in: inspector).first { $0.title == "Edit" }
        XCTAssertEqual(edit?.isHidden, false)
        XCTAssertEqual(edit?.isEnabled, true)
        edit?.performClick(nil)
        XCTAssertTrue(edited)
    }
}
