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
                      disabled: model.roster.teamOn ? !model.teamEditable : !model.canChooseSettings, pending: false, notice: "")
        return picker
    }

    private func typed(_ text: String, into field: NSTextField, of picker: RosterPicker) {
        field.stringValue = text
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    // MARK: The roster

    func testFavouritesKeepAccountIdentityAndNeverSelectOrCommitOnToggle() throws {
        let store = defaults()
        func choice(_ route: String, account: String) -> CompanionPickerChoice {
            CompanionPickerChoice(row: .object(["id": .string(route + "|" + account), "route": .string(route),
                "label": .string("Same model"), "accountLabel": .string(account), "efforts": .array([.string("high")])]))
        }
        let primary = choice("codex/example", account: "Personal")
        let work = choice("codex/example", account: "Work")
        let other = choice("claude/example", account: "Other")
        let choices = [primary, work, other]
        let initial = PickerSelection(choice: primary.id, effort: "high")
        var changes: [PickerSelection] = []
        var commits = 0

        func browser() -> ModelBrowser {
            let browser = ModelBrowser(defaults: store)
            browser.onChange = { changes.append($0) }
            browser.onCommit = { commits += 1 }
            browser.update(choices: choices, models: choices.map(\.row), selection: initial, refreshable: true)
            return browser
        }
        func stars(_ browser: ModelBrowser) -> [GlyphButton] {
            views(GlyphButton.self, in: browser).filter { $0.identifier != nil }
        }
        func showBank(_ browser: ModelBrowser) throws {
            try XCTUnwrap(views(NSButton.self, in: browser).first { $0.accessibilityLabel() == "Favourites" }).performClick(nil)
        }
        func search(_ query: String, in browser: ModelBrowser) {
            browser.searchField.stringValue = query
            browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.searchField))
        }

        let first = browser()
        // A model's accounts share one row, whose star stands for its active
        // account, so the Work account is starred from a search for it.
        search("Work", in: first)
        try XCTUnwrap(stars(first).first { $0.identifier?.rawValue == work.id }).performClick(nil)
        search("Other", in: first)
        try XCTUnwrap(stars(first).first).performClick(nil)
        XCTAssertEqual(first.selection, initial)
        XCTAssertTrue(changes.isEmpty)
        XCTAssertEqual(commits, 0)

        let reopened = browser()
        try showBank(reopened)
        XCTAssertEqual(stars(reopened).compactMap { $0.identifier?.rawValue }, [work.id, other.id])
        XCTAssertTrue(stars(reopened).allSatisfy { $0.symbol == "star.fill" })
        search("Personal", in: reopened)
        XCTAssertTrue(stars(reopened).isEmpty)
        search("work", in: reopened)
        XCTAssertEqual(stars(reopened).compactMap { $0.identifier?.rawValue }, [work.id])
        try XCTUnwrap(views(NSButton.self, in: reopened).first { $0.accessibilityLabel() == "Same model, Work" }).performClick(nil)
        XCTAssertEqual(reopened.selection, PickerSelection(choice: work.id, effort: "high"))
        XCTAssertEqual(changes, [reopened.selection])
        try XCTUnwrap(stars(reopened).first).performClick(nil)
        XCTAssertTrue(stars(reopened).isEmpty)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(commits, 0)
        XCTAssertFalse(ChatPickerFavourites(data: store.data(forKey: ChatPickerFavourites.defaultsKey)).contains(work.id))
    }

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
        var answers: [(refusal: String?, request: String?)] = []
        model.commitRoster(.team(enabled: true, seats: seats, run: run)) { answers.append(($0, $1)) }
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
        XCTAssertEqual(answers.map(\.refusal), ["Wait for the active work to stop."])
        XCTAssertEqual(answers.map(\.request), [nil])
        // Taken: the Team panel that answers it will name this request.
        model.commitRoster(.team(enabled: true, seats: seats, run: run)) { answers.append(($0, $1)) }
        let again = control(transport, "configure_team")
        ack(model, again)
        XCTAssertEqual(answers.count, 2)
        XCTAssertNil(answers[1].refusal)
        XCTAssertEqual(answers[1].request, again?.requestId)
    }

    func testOneSeatWithoutATeamConfiguresTheChatItself() {
        let (model, transport) = make("picker-solo")
        var answered = false
        model.commitRoster(.model(choice: "claude/opus|", effort: "max", speed: "")) { _, _ in answered = true }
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
        XCTAssertEqual(marks.states, [.waiting, .working, .waiting])
        XCTAssertTrue(marks.opens, "a working Team still takes changes, at each member's next safe point")
        XCTAssertEqual(marks.value, "3 members: Sol, waiting; Opus, working; Medium, waiting")

        let (solo, _) = make("chat")
        let running = solo.rosterChip(solo.selectedChat!)
        XCTAssertTrue(running.members.isEmpty)
        XCTAssertEqual(running.name, "GPT 6.1 Sol")
        XCTAssertEqual(running.detail, "High")
        XCTAssertTrue(running.opens, "a solo chat can choose the model for its next turn")
        XCTAssertEqual(running.help, "Codex. Model changes apply when the chat is idle.")

        let (idle, _) = make("picker-solo")
        XCTAssertTrue(idle.rosterChip(idle.selectedChat!).opens)
    }

    func testTenMemberChipCapsAtEightAndRefitsWithoutDroppingPickerMembers() {
        let (model, _) = make("team")
        var state = model.rosterChip(model.selectedChat!)
        state.members = Array(repeating: state.members[0], count: 10)
        state.states = Array(repeating: .waiting, count: 10)
        let chip = RosterChip()
        chip.show(state)
        chip.fitTeam(in: 500)
        XCTAssertEqual(chip.visible, 8)
        chip.fitTeam(in: 95)
        XCTAssertLessThan(chip.visible, 8)
        XCTAssertGreaterThanOrEqual(chip.visible, 1)
        XCTAssertEqual(chip.chip.members.count, 10)
        chip.fitTeam(in: 500)
        XCTAssertEqual(chip.visible, 8)
    }

    func testModelContextDistinguishesUnreportedUsageFromZero() {
        let (model, _) = make("context")
        let reported = model.composerContext(model.selectedChat!)
        XCTAssertEqual(reported.total.readout, "172.9K / 950K")
        let (older, _) = make("chat")
        XCTAssertNil(older.composerContext(older.selectedChat!).total.used)
        let ring = ContextButton()
        ring.update(reported, chat: model.selectedChat!.id, brands: [:])
        XCTAssertEqual(ring.accessibilityValue() as? String, "172.9K / 950K")
        ring.update(nil, chat: "", brands: [:])
        XCTAssertTrue(ring.isHidden)
    }

    // MARK: The picker

    func testPanelLeadChipsBossTransferRemovalAndTransport() throws {
        let (model, transport) = make("picker-panel")
        let picker = picker(model)
        picker.view.layoutSubtreeIfNeeded()
        let structure = try XCTUnwrap(views(NSSegmentedControl.self, in: picker.view).first { $0.accessibilityLabel() == "Team or Panel" })
        let rank = try XCTUnwrap(views(NSPopUpButton.self, in: picker.view).first { $0.accessibilityLabel() == "Rank of Sol: Boss" })
        XCTAssertEqual(structure.selectedSegment, 1)
        XCTAssertFalse(structure.isHidden)
        XCTAssertEqual(rank.itemTitles, ["Boss", "Captain", "Member"])
        XCTAssertEqual(rank.itemArray.map(\.isEnabled), [true, false, false])
        XCTAssertTrue(rank.itemArray.allSatisfy { $0.image != nil })
        func chip(_ label: String) -> NSButton? {
            views(NSButton.self, in: picker.view).first { $0.accessibilityLabel() == label }
        }
        XCTAssertNotNil(chip("Sol, Boss, GPT 6.1 Sol"))
        try XCTUnwrap(chip("Opus, Captain, Claude Opus 5.5")).performClick(nil)
        XCTAssertEqual(rank.titleOfSelectedItem, "Captain")
        rank.selectItem(withTitle: "Boss")
        rank.sendAction(rank.action, to: rank.target)
        XCTAssertEqual(picker.shown.seats.map(\.rank), ["member", "boss", "member"])
        XCTAssertNotNil(chip("Opus, Boss, Claude Opus 5.5"))
        picker.onCommit = { model.commitRoster($0) { _, _ in } }
        picker.perform(NSSelectorFromString("commit:"), with: nil)
        let sent = try XCTUnwrap(control(transport, "configure_team")?.arguments)
        XCTAssertEqual(sent["members"]?.rows.map { $0["id"].text }, ["m1", "m2", "m3"])
        XCTAssertEqual(sent["members"]?.rows.map { $0["rank"].text }, ["member", "boss", "member"])
        XCTAssertEqual(sent["execution"]?["structure"], .string("panel"))
        picker.perform(NSSelectorFromString("removeSeat:"), with: nil)
        XCTAssertEqual(picker.shown.seats.map(\.rank), ["boss", "member"])
        structure.selectedSegment = 0
        structure.sendAction(structure.action, to: structure.target)
        picker.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(rank.isHidden)
        XCTAssertNotNil(chip("Sol, GPT 6.1 Sol"))
        picker.perform(NSSelectorFromString("commit:"), with: nil)
        XCTAssertEqual(control(transport, "configure_team")?.arguments?["execution"]?["structure"], .string("team"))
    }

    func testPanelSwitchSeedsBossAndLocksOnlyStructureDuringWork() throws {
        let (model, _) = make("picker-six")
        deliver(model, ["event": "control", "panel": "options", "value": ["version": 6], "notice": ""])
        let picker = picker(model)
        let structure = try XCTUnwrap(views(NSSegmentedControl.self, in: picker.view).first { $0.accessibilityLabel() == "Team or Panel" })
        structure.selectedSegment = 1
        structure.sendAction(structure.action, to: structure.target)
        XCTAssertEqual(picker.shown.seats.first?.rank, "boss")
        var live = model.roster
        live.run.structure = "panel"
        live.working = true
        picker.update(choices: model.pickerChoices, models: model.models, roster: live, disabled: false, pending: false, notice: "")
        picker.view.layoutSubtreeIfNeeded()
        XCTAssertFalse(structure.isEnabled)
        let rank = try XCTUnwrap(views(NSPopUpButton.self, in: picker.view).first { $0.accessibilityLabel() == "Rank of Sol: Boss" })
        XCTAssertTrue(rank.isEnabled)
        for name in ["Opus", "Medium", "Scout", "Pax"] {
            let chip = try XCTUnwrap(views(NSButton.self, in: picker.view).first { $0.accessibilityLabel()?.hasPrefix(name + ", ") == true })
            chip.performClick(nil)
            if name == "Pax" { break }
            rank.selectItem(withTitle: "Captain")
            rank.sendAction(rank.action, to: rank.target)
        }
        XCTAssertEqual(picker.shown.seats.filter { $0.rank == "captain" }.count, 3)
        XCTAssertEqual(rank.item(withTitle: "Captain")?.isEnabled, false)
        XCTAssertTrue(picker.shown.enabled)
    }

    func testPanelPresetOnVersionFiveDraftsATeamAndOmitsUnknownFields() throws {
        let (panel, _) = make("picker-panel")
        let store = defaults()
        let preset = try XCTUnwrap(ChatTeamPreset(name: "Leads", seats: panel.roster.seats, run: panel.roster.run))
        ChatTeamPresets.store([preset], in: store)
        let (model, transport) = make("picker-six")
        deliver(model, ["event": "control", "panel": "options", "value": ["version": 5], "notice": ""])
        XCTAssertFalse(model.roster.panelAvailable)
        let picker = picker(model, presets: store)
        picker.perform(NSSelectorFromString("applyPreset:"), with: picker.presetsMenu().item(withTitle: "Leads"))
        picker.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(views(NSSegmentedControl.self, in: picker.view).allSatisfy(\.isHiddenOrHasHiddenAncestor))
        XCTAssertEqual(views(NSPopUpButton.self, in: picker.view).filter { !$0.isHiddenOrHasHiddenAncestor }.map { $0.accessibilityLabel() }, ["Work mode"])
        picker.onCommit = { commit in
            guard case let .team(_, _, run) = commit else { return XCTFail("Expected a Team") }
            XCTAssertFalse(run.panel)
            model.commitRoster(commit) { _, _ in }
        }
        picker.perform(NSSelectorFromString("commit:"), with: nil)
        let sent = try XCTUnwrap(control(transport, "configure_team")?.arguments)
        XCTAssertEqual(sent["members"]?.rows.map { $0["name"].text }, ["Sol", "Opus", "Medium"])
        XCTAssertTrue(try XCTUnwrap(sent["members"]).rows.allSatisfy { $0.object["rank"] == nil && $0.object["id"] == nil })
        XCTAssertNil(sent["execution"]?.object["structure"])
        XCTAssertTrue(try XCTUnwrap(ChatTeamPresets.load(from: store).first).run.panel)
    }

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
        let name = views(NSTextField.self, in: picker.view).first { $0.placeholderString == "Member name" }!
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

    func testWorkingBoardTeamKeepsItsLastSeatEnabled() throws {
        let (model, transport) = make("tasks")
        XCTAssertTrue(model.roster.board)
        XCTAssertTrue(model.roster.working)
        let picker = picker(model)
        for _ in model.roster.seats.dropFirst() { picker.perform(NSSelectorFromString("removeSeat:"), with: nil) }
        XCTAssertEqual(picker.shown.seats.count, 1)
        XCTAssertEqual(picker.shown.commit, "Save Team")
        XCTAssertTrue(picker.shown.enabled)
        picker.onCommit = { model.commitRoster($0) { _, _ in } }
        picker.perform(NSSelectorFromString("commit:"), with: nil)
        let sent = try XCTUnwrap(control(transport, "configure_team")?.arguments)
        XCTAssertEqual(sent["enabled"], .bool(true))
        XCTAssertEqual(sent["members"]?.rows.map { $0["id"].text }, [try XCTUnwrap(model.roster.seats.last?.member)])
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

    func testPresetsAndTeamOffHaveDedicatedHeaderControls() throws {
        let (model, _) = make("picker-six")
        let store = defaults()
        var custom = model.roster.run
        custom.contextTokens = 400_000
        custom.processes = 5
        let preset = ChatTeamPreset(name: "Kamino crew", seats: Array(model.roster.seats.prefix(3)), run: custom)!
        ChatTeamPresets.store([preset], in: store)
        let picker = picker(model, presets: store)
        func button(_ picker: RosterPicker, _ symbol: String) throws -> GlyphButton {
            picker.view.layoutSubtreeIfNeeded()
            return try XCTUnwrap(views(GlyphButton.self, in: picker.view).first { $0.symbol == symbol && !$0.isHiddenOrHasHiddenAncestor })
        }
        XCTAssertTrue(try button(picker, "bookmark").isEnabled)
        XCTAssertTrue(try button(picker, "power").isEnabled)
        let presets = picker.presetsMenu()
        XCTAssertEqual(presets.items.map(\.title), ["Save as preset…", "", "Kamino crew", "", "Delete preset"])

        // A preset drafts its seats as new members, with its run settings.
        picker.perform(NSSelectorFromString("applyPreset:"), with: presets.items[2])
        XCTAssertEqual(picker.shown.seats.map(\.name), ["Sol", "Opus", "Medium"])
        XCTAssertEqual(picker.shown.seats.map(\.member), [nil, nil, nil])

        var sent: [ChatRosterCommit] = []
        picker.onCommit = { sent.append($0) }
        picker.perform(NSSelectorFromString("turnTeamOff:"), with: nil)
        guard case let .team(enabled, seats, run)? = sent.last else { return XCTFail("no Team commit") }
        XCTAssertFalse(enabled, "off keeps the roster, so it can be restored as it is")
        XCTAssertEqual(run, custom, "Opening a custom ceiling does not snap it to a different value")
        XCTAssertEqual(seats.count, 3)

        // A working Team keeps its presets until it stops, and cannot be switched off.
        let (working, _) = make("picker-team")
        let busy = self.picker(working)
        XCTAssertFalse(try button(busy, "bookmark").isEnabled)
        XCTAssertFalse(try button(busy, "power").isEnabled)
    }

    func testContextUsesTheEffortSliderAndPreservesTheProcessLimit() throws {
        let (solo, _) = make("picker-solo")
        let picker = picker(solo)
        picker.view.layoutSubtreeIfNeeded()
        let context = try XCTUnwrap(views(PickerSlider.self, in: picker.view).first { $0.accessibilityLabel() == "Context per member" })
        XCTAssertTrue(context.isHidden)
        picker.perform(NSSelectorFromString("addSeat:"), with: nil)
        picker.view.layoutSubtreeIfNeeded()
        XCTAssertFalse(context.isHidden)
        XCTAssertGreaterThan(context.frame.minY, picker.browser.frame.maxY)
        XCTAssertTrue(context.allowsTickMarkValuesOnly)
        XCTAssertEqual(context.numberOfTickMarks, ChatRosterRun.contextPresets.count)
        XCTAssertTrue(views(NSStepper.self, in: picker.view).isEmpty)
        let mode = try XCTUnwrap(views(NSPopUpButton.self, in: picker.view).first { $0.accessibilityLabel() == "Work mode" })
        mode.selectItem(at: 1)
        mode.sendAction(mode.action, to: mode.target)
        for _ in ChatRosterRun.contextPresets { _ = context.accessibilityPerformDecrement() }
        XCTAssertEqual(context.selected, 0)
        var commit: ChatRosterCommit?
        picker.onCommit = { commit = $0 }
        for (index, tokens) in ChatRosterRun.contextPresets.enumerated() {
            if index > 0 { XCTAssertTrue(context.accessibilityPerformIncrement()) }
            XCTAssertEqual(context.selected, index)
            XCTAssertEqual(context.accessibilityValueDescription(), Theme.grouped(tokens) + " tokens")
            picker.perform(NSSelectorFromString("commit:"), with: nil)
            guard case let .team(_, _, run)? = commit else { return XCTFail("no Team commit") }
            XCTAssertEqual(run.contextTokens, tokens)
            XCTAssertEqual(run.mode, "contribution")
            XCTAssertEqual(run.processes, 16)
        }
        XCTAssertFalse(context.accessibilityPerformIncrement())
        XCTAssertEqual(context.selected, ChatRosterRun.contextPresets.count - 1)
    }

    func testEllipsisOpensOnlyBudgetsAndEscapeComesBack() throws {
        let (model, _) = make("picker-run")
        let picker = picker(model)
        picker.view.layoutSubtreeIfNeeded()
        let context = try XCTUnwrap(views(PickerSlider.self, in: picker.view).first { $0.accessibilityLabel() == "Context per member" })
        XCTAssertTrue(context.accessibilityPerformIncrement())
        let more = try XCTUnwrap(views(GlyphButton.self, in: picker.view).first { $0.symbol == "ellipsis" })
        more.performClick(nil)
        picker.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(picker.shown.settings)
        XCTAssertTrue(context.isHidden)
        XCTAssertTrue(views(NSPopUpButton.self, in: picker.view).allSatisfy(\.isHiddenOrHasHiddenAncestor))
        let fields = views(NSTextField.self, in: picker.view).filter { $0.placeholderString == "No limit" }
        XCTAssertEqual(fields.map(\.stringValue), ["60", "4000000"])
        // The page's fields answer to the page, which hands the picker the new settings.
        fields[0].stringValue = "0"
        fields[0].delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: fields[0]))
        XCTAssertEqual(picker.shown.status, "Use whole numbers: 1–10,080 minutes or 1–2 billion tokens. Leave run limits blank for no limit.")
        XCTAssertFalse(picker.shown.enabled)
        fields[0].stringValue = "45"
        fields[0].delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: fields[0]))
        picker.cancelOperation(nil)
        XCTAssertFalse(picker.shown.settings)
        var commit: ChatRosterCommit?
        picker.onCommit = { commit = $0 }
        picker.perform(NSSelectorFromString("commit:"), with: nil)
        guard case let .team(_, _, run)? = commit else { return XCTFail("no Team commit") }
        XCTAssertEqual(run.contextTokens, 325_000)
        XCTAssertEqual(run.minutes, "45")
        XCTAssertEqual(run.processes, 8, "Preserve an explicit saved process limit")
    }

    // MARK: The popover

    /// An off-screen window with a view to anchor a popover on. Closing must
    /// not release the window under ARC as well: the over-release crashed a
    /// later test when the window's order-in animation let go of it.
    private func anchored() -> (window: NSWindow, anchor: NSView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 600, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let anchor = NSView(frame: NSRect(x: 200, y: 20, width: 80, height: 26))
        window.contentView?.addSubview(anchor)
        window.orderFrontRegardless()
        return (window, anchor)
    }

    /// The six-seat Team as the Mac kept it.
    private var unchangedSix: [String: Any] {
        Fixtures.teamPanel(Fixtures.trio + [("Scout", "sol", "Find reference captures"), ("Pax", "mistral", "Packaging"),
                                            ("Lin", "opus", "Tests")], working: nil)
    }

    /// A Mac before options version 4 names no request on its Team panels:
    /// the next notice is the refusal, the next changed Team the answer.
    func testATeamChangeWaitsForTheMacAndKeepsItsRefusal() throws {
        let (model, transport) = make("picker-six")
        let (window, anchor) = anchored()
        defer { window.close() }
        XCTAssertFalse(model.teamAnswersNamed)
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
        let unchanged = unchangedSix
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

    /// From options version 4 the Mac names the request each Team panel
    /// answers, so neither another update of the Team nor a stray notice is
    /// taken for the answer.
    func testATeamChangeTakesOnlyTheAnswerThatNamesIt() throws {
        let (model, transport) = make("picker-six")
        deliver(model, ["event": "control", "panel": "options", "value": ["version": 4, "workspaces": [], "host": [:]], "notice": ""])
        XCTAssertTrue(model.teamAnswersNamed)
        let (window, anchor) = anchored()
        defer { window.close() }
        let popover = RosterPopover(model: model, presets: defaults())
        popover.show(from: anchor)
        guard popover.isShown, let picker = popover.picker else { throw XCTSkip("NSPopover does not show in this test host") }

        picker.perform(NSSelectorFromString("commit:"), with: nil)
        let first = try XCTUnwrap(control(transport, "configure_team"))
        ack(model, first)
        popover.update()
        XCTAssertTrue(popover.isShown, "taken, but not yet answered")

        // Another member starts working, and another notice arrives: neither answers this change.
        var other = unchangedSix
        other["status"] = "working"
        deliver(model, ["event": "control", "chat": Fixtures.team, "panel": "team", "value": other, "notice": ""])
        deliver(model, ["event": "notice", "chat": Fixtures.team, "message": "Sol finished its contribution."])
        popover.update()
        XCTAssertTrue(popover.isShown)
        XCTAssertNotEqual(picker.shown.status, "Sol finished its contribution.")

        // The answer names it: kept as it was, and why.
        deliver(model, ["event": "control", "chat": Fixtures.team, "panel": "team", "value": unchangedSix,
                        "notice": "Wait for the active work to stop.", "request": first.requestId])
        popover.update()
        XCTAssertTrue(popover.isShown)
        XCTAssertEqual(picker.shown.status, "Wait for the active work to stop.")
        XCTAssertTrue(picker.shown.warning)

        // Asked again and taken: its own answer closes the picker.
        picker.perform(NSSelectorFromString("commit:"), with: nil)
        let second = try XCTUnwrap(control(transport, "configure_team"))
        XCTAssertNotEqual(second.requestId, first.requestId)
        ack(model, second)
        popover.update()
        XCTAssertTrue(popover.isShown, "the earlier answer is not this one's")
        deliver(model, ["event": "control", "chat": Fixtures.team, "panel": "team", "value": other, "notice": "", "request": second.requestId])
        popover.update()
        XCTAssertFalse(popover.isShown)
        XCTAssertEqual(model.store.controlRequests["team"], second.requestId)
    }

    /// The pretend Mac answers a Team change with a panel that names it.
    func testTheDemoMacNamesTheChangeItsTeamPanelAnswers() throws {
        let host = DemoHost()
        var events: [[String: Any]] = []
        host.onMessage = { events.append($0) }
        var command = RemoteCommand(method: "chat.control", requestId: "team-request", chat: Fixtures.team)
        command.action = "configure_team"
        command.arguments = ["enabled": .bool(true), "members": .array([.object(["name": .string("Sol"), "choice": .string("codex/gpt-6.1-sol|")])])]
        host.send(command)
        let answered = expectation(description: "the demo Mac answered")
        DispatchQueue.main.async { answered.fulfill() }
        wait(for: [answered], timeout: 2)
        let panel = events.compactMap { ($0["params"] as? [String: Any])?["event"] as? [String: Any] }.first { $0["panel"] as? String == "team" }
        XCTAssertEqual(panel?["request"] as? String, "team-request")
        XCTAssertEqual((events.first?["params"] as? [String: Any])?["requestId"] as? String, "team-request", "the ack comes first")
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
