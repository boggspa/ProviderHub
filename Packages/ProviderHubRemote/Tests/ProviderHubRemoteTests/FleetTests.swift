import Foundation
import XCTest
@testable import ProviderHubRemote
@testable import ProviderHubRemoteCore

/// Fleets in the transcript (docs/chat-fleet.md): within a turn, more than
/// one lane one lead dispatched, or more than one helper one speaker
/// delegated, gather into one card where the first of them stood.
final class FleetTests: XCTestCase {
    private struct Item: ChatTranscriptItem {
        var id: String
        var kind = "assistant"
        var text = "Text"
        var route = "claude/opus"
        var tool: String?
        var summary: String?
        var detail: String?
        var memberID: String?
        var memberName: String?
        var agentID: String?
        var agentIDs: [String]?
        var contributionID: String?
        var dispatchID: String?
        var time: Double?
    }
    private typealias Segment = ChatTranscriptSegment<Item>
    private typealias Member = ChatTranscriptFleets.Member

    private func user(_ id: String) -> Item { Item(id: id, kind: "user", text: "Go") }
    private func say(_ id: String, member: String? = "boss", contribution: String = "k") -> Item {
        Item(id: id, memberID: member, memberName: member, contributionID: contribution + (member ?? ""))
    }
    private func dispatch(_ id: String) -> Item {
        Item(id: id, kind: "tool", text: "", tool: "panel_dispatch", summary: "Panel dispatch", detail: "Dispatched",
             memberID: "boss", memberName: "boss", contributionID: "kboss")
    }
    private func lane(_ id: String, _ lane: String, member: String) -> Item {
        Item(id: id, route: "codex/" + member, memberID: member, memberName: member, contributionID: "k" + member, dispatchID: lane)
    }
    private func delegate(_ id: String, _ agents: [String], member: String? = "boss") -> Item {
        Item(id: id, kind: "tool", text: "", tool: "delegate", summary: "Delegate", detail: "Running…", memberID: member,
             memberName: member, agentID: agents.count == 1 ? agents[0] : nil, agentIDs: agents.count > 1 ? agents : nil,
             contributionID: "k" + (member ?? ""))
    }

    private func outline(_ items: [Item], leads: [String: String]) -> [Segment] {
        let lanes = ChatTranscriptLanes.gather(Segment.outline(items, open: true, isLive: { _ in false })) { id, first in
            Item(id: ChatTranscriptLanes.segmentID(id), kind: ChatTranscriptLanes.kind, text: "", route: first.route,
                 memberID: first.memberID, memberName: first.memberName, dispatchID: id)
        }
        return ChatTranscriptFleets.gather(lanes, lead: { leads[$0] }) { id, first, members in
            let lead = first.kind == ChatTranscriptLanes.kind ? first.dispatchID.flatMap { leads[$0] } : nil
            return Item(id: id, kind: ChatTranscriptFleets.kind, text: "", route: first.route, memberID: lead ?? first.memberID,
                        agentIDs: members.map(\.encoded), time: first.time)
        }
    }

    func testFourLanesFromOneLeadGatherIntoOneFleet() {
        let items = [user("u"), say("s1"), dispatch("t1"), dispatch("t2"), dispatch("t3"), dispatch("t4"),
                     lane("a1", "d1", member: "sol"), lane("b1", "d2", member: "luna"), lane("c1", "d3", member: "terra"),
                     lane("e1", "d4", member: "medium"), lane("a2", "d1", member: "sol")]
        let leads = ["d1": "boss", "d2": "boss", "d3": "boss", "d4": "boss"]
        let segments = outline(items, leads: leads)
        let ids = segments.map(\.id)
        XCTAssertEqual(ids.filter { $0.hasPrefix("fleet-") }, ["fleet-panel-lane-d1"])
        XCTAssertFalse(ids.contains { $0.hasPrefix("panel-lane-") }, "every lane card joined the Fleet")
        guard case .entry(let fleet) = segments[ids.firstIndex(of: "fleet-panel-lane-d1")!].content else { return XCTFail("no Fleet") }
        XCTAssertEqual(fleet.kind, ChatTranscriptFleets.kind)
        XCTAssertEqual(fleet.memberID, "boss", "a Fleet of lanes is its lead's")
        XCTAssertEqual(ChatTranscriptFleets.members(of: fleet), ["d1", "d2", "d3", "d4"].map { Member(kind: .lane, ref: $0) })
        // The lead's own rows stay in the main column.
        XCTAssertTrue(ids.contains("u") && ids.contains("s1"))
        // Lane rows are read for a shown Fleet as for a shown card.
        let rows = ChatTranscriptLanes.rows(items, shown: segments)
        XCTAssertEqual(rows["d1"]?.map(\.id), ["a1", "a2"])
        XCTAssertEqual(rows["d4"]?.map(\.id), ["e1"])
        // A live lane keeps its Fleet in view, and a jump to its row finds the Fleet.
        XCTAssertEqual(ChatTranscriptFleets.holding(["panel-lane-d3"], in: segments), ["fleet-panel-lane-d1"])
        XCTAssertEqual(ChatTranscriptFleets.fleet(holding: items[8], in: segments), "fleet-panel-lane-d1")
        XCTAssertEqual(ChatTranscriptFleets.laneCards(ofFleet: segments[ids.firstIndex(of: "fleet-panel-lane-d1")!]).count, 4)
    }

    func testOneLaneOrLanesSplitAcrossLeadsOrTurnsStayCards() {
        let one = [user("u"), say("s1"), lane("a1", "d1", member: "sol")]
        let leads = ["d1": "boss", "d2": "boss", "d4": "captain"]
        XCTAssertFalse(outline(one, leads: leads).contains { $0.id.hasPrefix("fleet-") })
        // Two leads with one lane each: neither has more than one.
        let split = one + [lane("e1", "d4", member: "medium")]
        XCTAssertFalse(outline(split, leads: leads).contains { $0.id.hasPrefix("fleet-") })
        // The same lead, but across two turns.
        let turns = [user("u"), lane("a1", "d1", member: "sol"), user("v"), lane("b1", "d2", member: "luna")]
        XCTAssertFalse(outline(turns, leads: leads).contains { $0.id.hasPrefix("fleet-") })
        // A lane whose lead is not known yet stays a card.
        let unknown = one + [lane("e1", "d9", member: "medium")]
        XCTAssertFalse(outline(unknown, leads: leads).contains { $0.id.hasPrefix("fleet-") })
        // Two lanes from one lead are a Fleet.
        let two = one + [lane("b1", "d2", member: "luna")]
        XCTAssertEqual(outline(two, leads: leads).filter { $0.id.hasPrefix("fleet-") }.map(\.id), ["fleet-panel-lane-d1"])
    }

    func testThreeHelpersFromOneSpeakerGatherWhereTheFirstDelegateStood() {
        let items = [user("u"), say("s1", member: nil), delegate("g1", ["h1", "h2"], member: nil), say("s2", member: nil),
                     delegate("g2", ["h3"], member: nil), say("s3", member: nil)]
        let segments = outline(items, leads: [:])
        let ids = segments.map(\.id)
        XCTAssertEqual(ids.filter { $0.hasPrefix("fleet-") }, ["fleet-g1"])
        XCTAssertFalse(ids.contains("g1") || ids.contains("g2"))
        XCTAssertLessThan(ids.firstIndex(of: "s1")!, ids.firstIndex(of: "fleet-g1")!)
        guard case .entry(let fleet) = segments[ids.firstIndex(of: "fleet-g1")!].content else { return XCTFail("no Fleet") }
        XCTAssertEqual(ChatTranscriptFleets.members(of: fleet).map(\.encoded), ["helper:h1", "helper:h2", "helper:h3"])
        XCTAssertEqual(ChatTranscriptFleets.fleet(holding: items[4], in: segments), "fleet-g1")
        // One helper is not a Fleet; a continued helper counts once.
        let one = [user("u"), say("s1", member: nil), delegate("g1", ["h1"], member: nil), delegate("g3", ["h1"], member: nil)]
        XCTAssertFalse(outline(one, leads: [:]).contains { $0.id.hasPrefix("fleet-") })
        // Two helpers are.
        let two = [user("u"), say("s1", member: nil), delegate("g1", ["h1"], member: nil), delegate("g2", ["h2"], member: nil)]
        XCTAssertEqual(outline(two, leads: [:]).filter { $0.id.hasPrefix("fleet-") }.map(\.id), ["fleet-g1"])
    }

    func testHelpersGroupByTheTeamMemberThatDelegatedThem() {
        let items = [user("u"), say("s1", member: "sol"), delegate("g1", ["h1", "h2"], member: "sol"),
                     say("t1", member: "luna"), delegate("g2", ["h3"], member: "luna"), delegate("g3", ["h4"], member: "sol")]
        let segments = outline(items, leads: [:])
        let fleets = segments.filter { $0.id.hasPrefix("fleet-") }
        XCTAssertEqual(fleets.map(\.id), ["fleet-g1"])
        XCTAssertEqual(ChatTranscriptFleets.members(ofFleet: fleets[0]).map(\.ref), ["h1", "h2", "h4"])
        // Luna's single helper keeps its own row.
        XCTAssertTrue(segments.contains { $0.id == "g2" })
        // A speaker header left heading nothing is dropped; every header heads a row.
        for (index, segment) in segments.enumerated() where segment.isSpeaker {
            XCTAssertTrue(index + 1 < segments.count && !segments[index + 1].isSpeaker, segment.id)
        }
    }

    // MARK: Waves

    /// Rows enough to carry a later dispatch past a Fleet's wave span.
    private func filler(_ prefix: String, member: String? = "boss") -> [Item] {
        (0...ChatTranscriptFleets.waveSpan).map { say(prefix + String($0), member: member, contribution: prefix + String($0)) }
    }

    func testHelpersFarBelowAFleetStartTheCallersNextWave() {
        var g1 = delegate("g1", ["h1", "h2"], member: nil); g1.time = 10
        var g2 = delegate("g2", ["h3", "h1"], member: nil); g2.time = 20
        let items = [user("u"), say("s1", member: nil), g1] + filler("f", member: nil) + [g2, say("s2", member: nil)]
        let segments = outline(items, leads: [:])
        XCTAssertEqual(segments.filter { $0.id.hasPrefix("fleet-") }.map(\.id), ["fleet-g1", "fleet-g2"],
                       "the first Fleet stops growing; the later delegation stands where it was made")
        let later = segments.first { $0.id == "fleet-g2" }!
        XCTAssertEqual(ChatTranscriptFleets.members(ofFleet: later).map(\.ref), ["h3", "h1"], "a continued helper joins the later wave too")
        XCTAssertEqual(ChatTranscriptFleets.members(ofFleet: segments.first { $0.id == "fleet-g1" }!).map(\.ref), ["h1", "h2"])
        XCTAssertEqual(ChatTranscriptFleets.wave(of: "fleet-g1", in: segments)?.number, 1)
        XCTAssertNil(ChatTranscriptFleets.wave(of: "fleet-g1", in: segments)?.previous)
        XCTAssertEqual(ChatTranscriptFleets.wave(of: "fleet-g2", in: segments)?.number, 2)
        XCTAssertEqual(ChatTranscriptFleets.wave(of: "fleet-g2", in: segments)?.previous, "fleet-g1")
        XCTAssertNil(ChatTranscriptFleets.wave(of: "s2", in: segments))
        // A jump finds the wave its row was made in; without a time, the latest wave.
        XCTAssertEqual(ChatTranscriptFleets.fleet(holding: g1, in: segments), "fleet-g1")
        XCTAssertEqual(ChatTranscriptFleets.fleet(holding: g2, in: segments), "fleet-g2")
        var untimed = g1; untimed.time = nil
        XCTAssertEqual(ChatTranscriptFleets.fleet(holding: untimed, in: segments), "fleet-g2")
        // Within the span, rows apart still share one Fleet.
        let near = [user("u"), say("s1", member: nil), g1] + Array(filler("f", member: nil).prefix(10)) + [g2]
        XCTAssertEqual(outline(near, leads: [:]).filter { $0.id.hasPrefix("fleet-") }.map(\.id), ["fleet-g1"])
        // A new turn starts the waves again.
        let turns = [user("u"), g1] + filler("f", member: nil) + [user("v"), g2]
        let split = outline(turns, leads: [:])
        XCTAssertEqual(ChatTranscriptFleets.wave(of: "fleet-g2", in: split)?.number, 1)
    }

    func testLanesFarBelowAFleetStartANewWaveAndALoneLaneStaysACard() {
        let leads = ["d1": "boss", "d2": "boss", "d3": "boss", "d4": "boss", "d5": "boss"]
        let first = [user("u"), say("s1"), lane("a1", "d1", member: "sol"), lane("b1", "d2", member: "luna")]
        let second = [lane("c1", "d3", member: "terra"), lane("e1", "d4", member: "medium")]
        let items = first + filler("f") + second + filler("g") + [lane("i1", "d5", member: "ivy")]
        let segments = outline(items, leads: leads)
        let ids = segments.map(\.id)
        XCTAssertEqual(ids.filter { $0.hasPrefix("fleet-") }, ["fleet-panel-lane-d1", "fleet-panel-lane-d3"])
        XCTAssertTrue(ids.contains("panel-lane-d5"), "a wave of one lane stays its card")
        XCTAssertEqual(ChatTranscriptFleets.wave(of: "fleet-panel-lane-d3", in: segments)?.previous, "fleet-panel-lane-d1")
        // Every Fleet stands within the span of each of its members' cards.
        let lanes = ChatTranscriptLanes.gather(Segment.outline(items, open: true, isLive: { _ in false })) { id, first in
            Item(id: ChatTranscriptLanes.segmentID(id), kind: ChatTranscriptLanes.kind, text: "", route: first.route,
                 memberID: first.memberID, memberName: first.memberName, dispatchID: id)
        }
        let at = { (id: String) in lanes.firstIndex { $0.id == id }! }
        XCTAssertLessThanOrEqual(at("panel-lane-d4") - at("panel-lane-d3"), ChatTranscriptFleets.waveSpan)
        XCTAssertGreaterThan(at("panel-lane-d3") - at("panel-lane-d1"), ChatTranscriptFleets.waveSpan)
    }

    // MARK: The companion's path (RemoteEntry from the wire)

    private func wire(_ id: String, _ role: String = "assistant", member: String, lane: String? = nil, tool: String? = nil,
                      agent: String? = nil) -> RemoteEntry {
        var value: [String: Any] = ["id": id, "role": role, "text": role == "tool" ? "" : "Text " + id, "route": "codex/" + member,
                                    "memberID": member, "memberName": member, "contributionID": "k" + member]
        if let lane { value["dispatchID"] = lane }
        if let tool { value["tool"] = tool; value["detail"] = "Done" }
        if let agent { value["agentID"] = agent }
        return RemoteEntry.decode(value, fallback: id)
    }
    private func ledger(_ lanes: [(String, String)], from lead: String = "boss") -> [RemoteValue] {
        lanes.map { lane, member in
            .object(["id": .string(lane), "from": .string(lead), "fromName": .string("Boss"), "to": .string(member),
                     "toName": .string(member), "taskTitle": .string("Task " + lane), "status": .string("working")])
        }
    }

    func testTheCompanionGathersFiveLanesFromOneLeadIntoAFleet() {
        let user = RemoteEntry.decode(["id": "u", "role": "user", "text": "Split it up", "route": "claude/opus"], fallback: "u")
        let lanes = [("d1", "sol"), ("d2", "luna"), ("d3", "terra"), ("d4", "medium"), ("d5", "ivy")]
        var entries = [user, wire("s1", member: "boss")]
        entries += lanes.map { wire("t-" + $0.0, "tool", member: "boss", tool: "panel_dispatch") }
        entries += lanes.map { wire("a-" + $0.0, member: $0.1, lane: $0.0) }
        entries += [wire("b-d3", "tool", member: "terra", lane: "d3", tool: "read_file"), wire("s2", member: "boss")]
        let items = entries.map(RemoteTranscriptItem.init)
        let leads = CompanionTranscript.leads(ledger(lanes))
        XCTAssertEqual(leads["d4"], "boss")
        let segments = CompanionTranscript.outline(items, open: true, live: ["b-d3"], leads: leads)
        let ids = segments.map(\.id)
        XCTAssertEqual(ids.filter { $0.hasPrefix("fleet-") }, ["fleet-panel-lane-d1"])
        XCTAssertFalse(ids.contains { $0.hasPrefix("panel-lane-") }, "every lane card joined the Fleet")
        XCTAssertTrue(ids.contains("u") && ids.contains("s2"))
        // The stand-in exposes its members through agentIDs, and names the lead as its caller.
        guard case .entry(let fleet) = segments[ids.firstIndex(of: "fleet-panel-lane-d1")!].content else { return XCTFail("no Fleet") }
        XCTAssertEqual(fleet.kind, ChatTranscriptFleets.kind)
        XCTAssertEqual(fleet.entry.memberID, "boss")
        XCTAssertEqual(fleet.agentIDs, lanes.map { "lane:" + $0.0 })
        XCTAssertEqual(ChatTranscriptFleets.members(of: fleet).map(\.ref), lanes.map(\.0))
        XCTAssertNil(ChatTranscriptLanes.card(fleet))
        // Every lane's rows are read for the shown Fleet.
        let rows = ChatTranscriptLanes.rows(items, shown: segments)
        XCTAssertEqual(rows["d3"]?.map(\.id), ["a-d3", "b-d3"])
        XCTAssertEqual(rows.keys.sorted(), lanes.map(\.0))
        // A live lane keeps its Fleet on the paged window; a jump to a lane row finds the Fleet.
        let live = ChatTranscriptLanes.liveCards(items, live: ["b-d3"])
        XCTAssertEqual(ChatTranscriptFleets.holding(live, in: segments), ["fleet-panel-lane-d1"])
        XCTAssertEqual(ChatTranscriptFleets.fleet(holding: items.first { $0.id == "b-d3" }!, in: segments), "fleet-panel-lane-d1")
        XCTAssertTrue(ChatTranscriptWindow().visible(segments, liveEntryIDs: live.union(["fleet-panel-lane-d1"])).segments
            .contains { $0.id == "fleet-panel-lane-d1" })
        // Ordinary rows carry no members.
        XCTAssertNil(items[0].agentIDs)
    }

    func testTheCompanionKeepsCardsWithoutALeadAndForOneLane() {
        let lanes = [("d1", "sol"), ("d2", "luna"), ("d3", "terra"), ("d4", "medium")]
        let entries = [wire("s1", member: "boss")] + lanes.map { wire("a-" + $0.0, member: $0.1, lane: $0.0) }
        let items = entries.map(RemoteTranscriptItem.init)
        // An older Mac sends no ledger: no lead is known, so each lane stays a card.
        let none = CompanionTranscript.outline(items, open: false, live: [], leads: CompanionTranscript.leads([]))
        XCTAssertEqual(none.filter { $0.id.hasPrefix("panel-lane-") }.count, 4)
        XCTAssertFalse(none.contains { $0.id.hasPrefix("fleet-") })
        // One lane from its lead stays a card.
        let one = CompanionTranscript.outline(Array(items.prefix(2)), open: false, live: [], leads: CompanionTranscript.leads(ledger(lanes)))
        XCTAssertEqual(one.filter { $0.id.hasPrefix("panel-lane-") }.count, 1)
        XCTAssertFalse(one.contains { $0.id.hasPrefix("fleet-") })
    }

    func testTheCompanionLeavesHelperDelegateRowsInline() {
        // The wire carries a single delegate's agentID but not a parallel one's
        // agentIDs, so the companion never gathers helpers.
        let entries = [wire("s1", member: "boss"), wire("g1", "tool", member: "boss", tool: "delegate", agent: "h1"),
                       wire("g2", "tool", member: "boss", tool: "delegate", agent: "h2"),
                       wire("g3", "tool", member: "boss", tool: "delegate", agent: "h3"), wire("s2", member: "boss")]
        let items = entries.map(RemoteTranscriptItem.init)
        let segments = CompanionTranscript.outline(items, open: false, live: [], leads: [:])
        XCTAssertFalse(segments.contains { $0.id.hasPrefix("fleet-") })
        XCTAssertEqual(segments.map(\.id), ChatTranscriptSegment<RemoteTranscriptItem>.outline(items, open: false, isLive: { _ in false }).map(\.id))
        // The Mac's rule, which shows helpers, still gathers them.
        XCTAssertTrue(ChatTranscriptFleets.gather(ChatTranscriptSegment<RemoteTranscriptItem>.outline(items, open: false, isLive: { _ in false }),
                                                  lead: { _ in nil }) { id, first, members in
            RemoteTranscriptItem(entry: .fleet(id, first: first.entry, members: members.map(\.encoded), lead: nil))
        }.contains { $0.id == "fleet-g1" })
    }

    func testFleetSummaryWords() {
        XCTAssertEqual(ChatTranscriptFleets.summary(total: 5, running: 3, failed: 1, done: 1), "Fleet running · 3 of 5")
        XCTAssertEqual(ChatTranscriptFleets.summary(total: 5, running: 0, failed: 1, done: 3), "Fleet finished · 3 done · 1 failed · 1 stopped")
        XCTAssertEqual(ChatTranscriptFleets.summary(total: 4, running: 0, failed: 0, done: 4), "Fleet finished · 4 done")
    }

    func testMemberEncodingRoundTrips() {
        let member = Member(kind: .helper, ref: "abc:def")
        XCTAssertEqual(Member(encoded: member.encoded), member)
        XCTAssertNil(Member(encoded: "nope"))
        XCTAssertNil(Member(encoded: "lane:"))
    }

    /// Four or more members share the overview's states, each still drawn with
    /// the icon of every member it counts.
    func testOverviewGroupsKeepEveryMemberBesideItsCount() {
        let rows = [("1", "Sol", "Running"), ("2", "Luna", "Editing"), ("3", "Opus", "Waiting"), ("4", "Ivy", "Thinking…"),
                    ("5", "Nova", "Stopping…")]
        let buckets = ChatActivityBuckets.group(rows.map {
            ChatActivityBuckets.Row(id: $0.0, name: $0.1, route: "codex/" + $0.1, verb: $0.2, live: $0.2 != "Waiting")
        })
        let groups = ChatActivityBuckets.overviewGroups(buckets)
        XCTAssertEqual(groups.map(\.title), ["working", "waiting", "stopping"])
        XCTAssertEqual(groups[0].participants.map(\.name), ["Sol", "Luna", "Ivy"])
        XCTAssertTrue(groups[0].live)
        XCTAssertFalse(groups[1].live)
        XCTAssertEqual(ChatActivityBuckets.overview(buckets), "3 working · 1 waiting · 1 stopping")
    }
}
