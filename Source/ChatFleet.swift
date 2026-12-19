import SwiftUI

// A Fleet (docs/chat-fleet.md) on the Mac: one caller's wide fan-out in one
// card, where the first of its lanes or helpers stood. The top row is the
// Fleet itself: a provider mark per member and how the Fleet is doing. A
// click on a mark shows that member below it, as a Panel lane card shows its
// member: name, model, task, status and Stop over a bounded, self-following
// window onto its rows. Until the reader opens it, a Fleet is only that row.

private typealias Semantic = HubTheme.Semantic

enum ChatFleets {
    static let kind = ChatTranscriptFleets.kind

    /// The outline with each wide fan-out in one Fleet segment. `leads` maps
    /// a dispatch to the lead that dispatched it (the Panel's ledger). The
    /// stand-in names its caller: the lead for lanes, the delegating speaker
    /// for helpers.
    static func gather(_ segments: [ChatTranscriptSegment<ChatEntry>], leads: [String: String]) -> [ChatTranscriptSegment<ChatEntry>] {
        ChatTranscriptFleets.gather(segments, lead: { leads[$0] }) { id, first, members in
            let lead = first.kind == ChatPanelLanes.kind ? first.dispatchID.flatMap { leads[$0] } : nil
            return ChatEntry(id: id, time: first.time, kind: kind, text: "", route: first.route, isError: false,
                             changedFiles: [], agentIDs: members.map(\.encoded), memberID: lead ?? first.memberID,
                             memberName: lead == nil ? first.memberName : nil)
        }
    }

    /// What the outline reads beside the rows: each dispatch's lead.
    static func gatherKey(_ leads: [String: String]) -> String {
        leads.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }.joined(separator: ",")
    }

    /// A helper's status (chat_agents) as a Fleet says it.
    static func helperStatus(_ status: String) -> String {
        switch status {
        case "working", "running": return "Working"
        case "approval": return "Needs approval"
        case "ready": return "Done"
        case "error": return "Failed"
        case "stopped", "cancelled": return "Stopped"
        case "interrupted": return "Interrupted"
        case "limit_reached": return "Limit reached"
        case "": return ""
        default: return status.prefix(1).uppercased() + status.dropFirst()
        }
    }

    /// The top row's summary: running while any member runs, otherwise how it ended.
    static func summary(_ members: [ChatFleetMember]) -> String {
        ChatTranscriptFleets.summary(total: members.count, running: members.filter(\.running).count,
                                     failed: members.filter(\.failed).count, done: members.filter { $0.status == "Done" }.count)
    }
}

/// One member of a Fleet as its card draws it.
struct ChatFleetMember: Identifiable {
    /// ChatTranscriptFleets.Member.encoded.
    var id: String
    var name: String
    var modelLabel: String
    var presentation: ProviderPresentation?
    var accent: Color
    var task: String
    var status: String
    var running: Bool
    var failed: Bool
    /// Who sent it, for the header's help.
    var from = ""
    var stop: (() -> Void)?
    var inspect: (() -> Void)?
    /// Settled without finishing: stopped, interrupted, set aside.
    var dimmed: Bool { !running && !failed && status != "Done" && !status.isEmpty }
}

/// The Fleet card: the marks row, then, once opened on a member, that
/// member's header over a window of its rows. The window grows with the
/// rows up to a cap, then scrolls and follows the newest row; "every row"
/// lifts the cap. The rim takes the shown member's accent, or the caller's
/// while closed, and is stronger while the Fleet runs.
struct ChatFleetCard<Preview: View>: View {
    var caller: String
    var callerAccent: Color
    /// "helpers" or "lanes".
    var noun: String
    var members: [ChatFleetMember]
    @Binding var selection: String?
    @Binding var open: Bool
    @Binding var showsAll: Bool
    /// Changes when the shown member's rows do, so the window follows them.
    var revision: Int
    /// The caller's wave in the turn (1 for the first), and a jump to the
    /// wave before, which a later wave offers beside its title.
    var wave = 1
    var earlierWave: (() -> Void)?
    @ViewBuilder var preview: (ChatFleetMember) -> Preview
    @State private var height: CGFloat = 0
    @Environment(\.chatTextStyle) private var textStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var cap: CGFloat { textStyle.scaled(240) }
    private var running: Bool { members.contains(where: \.running) }
    private var shown: ChatFleetMember? {
        guard open else { return nil }
        return members.first { $0.id == selection } ?? members.first(where: \.running) ?? members.first
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: textStyle.scaled(10), style: .continuous)
        let member = shown
        let accent = member?.accent ?? callerAccent
        VStack(alignment: .leading, spacing: 0) {
            marks
            if let member {
                Rectangle().fill(accent.opacity(running ? 0.30 : 0.16)).frame(height: 0.5)
                header(member)
                Rectangle().fill(accent.opacity(member.running ? 0.30 : 0.16)).frame(height: 0.5)
                if showsAll {
                    preview(member).padding(textStyle.scaled(10))
                } else {
                    window(member)
                }
            }
        }
        .background(shape.fill(accent.opacity(running ? 0.05 : 0.025)))
        .background(shape.fill(Semantic.raisedSurface))
        .overlay(shape.strokeBorder(accent.opacity(running ? 0.55 : 0.22), lineWidth: running ? 1.1 : 0.75))
        .clipShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Fleet, " + caller + ", \(members.count) " + noun + ", " + ChatFleets.summary(members))
    }

    // MARK: The marks row

    private var marks: some View {
        HStack(spacing: textStyle.scaled(8)) {
            HStack(spacing: textStyle.scaled(5)) {
                Image(systemName: "square.stack.3d.up.fill").font(.system(size: textStyle.scaled(10.5), weight: .semibold))
                    .foregroundStyle(callerAccent).accessibilityHidden(true)
                Text("Fleet").font(textStyle.system(12.5, weight: .semibold)).foregroundStyle(Semantic.ink).lineLimit(1).fixedSize()
            }
            if wave > 1 { waveLink }
            ViewThatFits(in: .horizontal) {
                icons
                ScrollView(.horizontal, showsIndicators: false) { icons }
            }
            .layoutPriority(1)
            Spacer(minLength: textStyle.scaled(6))
            HStack(spacing: textStyle.scaled(5)) {
                if running { ChatSharedSpinner(accent: callerAccent, size: textStyle.scaled(10)).accessibilityHidden(true) }
                Text(ChatFleets.summary(members)).font(textStyle.system(11, weight: .medium))
                    .foregroundStyle(running ? callerAccent : Semantic.secondaryInk).lineLimit(1)
            }
            Button(action: toggle) {
                Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: textStyle.scaled(9.5), weight: .semibold))
                    .frame(width: textStyle.scaled(20), height: textStyle.scaled(20)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk)
            .help(open ? "Hide the Fleet's members" : "Show the Fleet's members")
            .accessibilityLabel(open ? "Collapse the Fleet" : "Expand the Fleet")
        }
        .padding(.horizontal, textStyle.scaled(10)).padding(.vertical, textStyle.scaled(6))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: toggle)
        .help(caller + " · \(members.count) " + noun)
    }

    /// "Wave 2 ↑": this caller dispatched again further down the turn; the
    /// link scrolls to the wave before.
    private var waveLink: some View {
        Button { earlierWave?() } label: {
            HStack(spacing: textStyle.scaled(3)) {
                Text("Wave \(wave)").font(textStyle.system(11, weight: .medium)).lineLimit(1).fixedSize()
                if earlierWave != nil {
                    Image(systemName: "arrow.up").font(.system(size: textStyle.scaled(8.5), weight: .semibold)).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, textStyle.scaled(5)).padding(.vertical, textStyle.scaled(1.5))
            .background(Capsule().fill(Semantic.secondaryInk.opacity(0.10)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk)
        .disabled(earlierWave == nil)
        .help("Wave \(wave) of " + caller + "’s " + noun + " this turn. Show the wave before.")
        .accessibilityLabel("Wave \(wave). Show the wave before")
    }

    private var icons: some View {
        HStack(spacing: textStyle.scaled(3)) {
            ForEach(members) { member in mark(member) }
        }
    }

    private func mark(_ member: ChatFleetMember) -> some View {
        let chosen = shown?.id == member.id
        let box = textStyle.scaled(24)
        let corner = RoundedRectangle(cornerRadius: textStyle.scaled(6), style: .continuous)
        return Button { choose(member) } label: {
            ChatProviderIcon(presentation: member.presentation, size: textStyle.scaled(15))
                .opacity(member.dimmed ? 0.45 : 1)
                .frame(width: box, height: box)
                .background(corner.fill(chosen ? member.accent.opacity(0.18) : Color.clear))
                .overlay(corner.strokeBorder(chosen ? member.accent.opacity(0.75) : member.running ? member.accent.opacity(0.35) : .clear,
                                             lineWidth: chosen ? 1.1 : 0.75))
                .overlay(alignment: .bottomTrailing) {
                    if member.running || member.failed {
                        Circle().fill(member.failed ? Semantic.approvalYolo : member.accent)
                            .frame(width: textStyle.scaled(6), height: textStyle.scaled(6))
                            .overlay(Circle().strokeBorder(Semantic.surface, lineWidth: 1))
                            .offset(x: textStyle.scaled(1), y: textStyle.scaled(1))
                    }
                }
                .contentShape(corner)
        }
        .buttonStyle(.plain)
        .help(member.name + " · " + member.modelLabel + (member.status.isEmpty ? "" : " · " + member.status)
              + (member.task.isEmpty ? "" : "\n" + member.task))
        .accessibilityLabel(member.name + ", " + member.modelLabel + (member.status.isEmpty ? "" : ", " + member.status))
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    // MARK: The shown member

    private func header(_ member: ChatFleetMember) -> some View {
        HStack(spacing: textStyle.scaled(7)) {
            ChatProviderIcon(presentation: member.presentation, size: textStyle.scaled(15))
            Text(member.name).font(textStyle.system(12.5, weight: .semibold)).foregroundStyle(Semantic.ink).lineLimit(1).layoutPriority(1)
            Text(member.modelLabel).font(textStyle.system(11.5)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
            if !member.task.isEmpty {
                Text("·").font(textStyle.system(11.5)).foregroundStyle(Semantic.secondaryInk)
                Text(member.task).font(textStyle.system(11.5, weight: .medium)).foregroundStyle(Semantic.ink)
                    .lineLimit(1).truncationMode(.tail).help(member.task)
            }
            Spacer(minLength: textStyle.scaled(6))
            HStack(spacing: textStyle.scaled(5)) {
                if member.running { ChatSharedSpinner(accent: member.accent, size: textStyle.scaled(10)).accessibilityHidden(true) }
                Text(member.status).font(textStyle.system(11, weight: .medium))
                    .foregroundStyle(member.running ? member.accent : member.failed ? Semantic.approvalYolo : Semantic.secondaryInk)
                    .lineLimit(1).fixedSize()
            }
            if let inspect = member.inspect {
                iconButton("arrow.up.right.square", help: "Open " + member.name + " in the inspector",
                           label: "Inspect " + member.name, action: inspect)
            }
            if let stop = member.stop {
                iconButton("stop.fill", help: "Stop " + member.name + " only; the rest of the Fleet carries on.",
                           label: "Stop " + member.name, action: stop)
            }
            iconButton(showsAll ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       help: showsAll ? "Show the latest rows" : "Show every row",
                       label: showsAll ? "Show " + member.name + "’s latest rows" : "Show every row of " + member.name) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { showsAll.toggle() }
            }
        }
        .padding(.horizontal, textStyle.scaled(10)).padding(.vertical, textStyle.scaled(7))
        .help(member.from.isEmpty ? member.name : member.from)
    }

    private func iconButton(_ symbol: String, help: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: textStyle.scaled(9), weight: .semibold))
                .frame(width: textStyle.scaled(20), height: textStyle.scaled(20)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk)
        .help(help)
        .accessibilityLabel(label)
    }

    /// The member's rows up to the cap, then a window onto the newest of them.
    private func window(_ member: ChatFleetMember) -> some View {
        let tall = height > cap + 1
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: tall) {
                VStack(alignment: .leading, spacing: 0) {
                    preview(member)
                        .padding(textStyle.scaled(10))
                        .background(GeometryReader { geometry in
                            Color.clear.onChange(of: geometry.size.height, initial: true) { _, value in height = value }
                        })
                    Color.clear.frame(height: 0).id("fleet-end")
                }
            }
            .scrollDisabled(!tall)
            .frame(height: max(min(height, cap), textStyle.scaled(36)))
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(tall ? 0 : 1), .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: textStyle.scaled(22))
                    Color.black
                }
            }
            .onChange(of: revision, initial: true) { _, _ in proxy.scrollTo("fleet-end", anchor: .bottom) }
            .onChange(of: member.id) { _, _ in proxy.scrollTo("fleet-end", anchor: .bottom) }
            .onChange(of: tall) { _, _ in proxy.scrollTo("fleet-end", anchor: .bottom) }
        }
    }

    // MARK: Choosing

    /// A mark shows its member; the shown member's mark closes the Fleet again.
    private func choose(_ member: ChatFleetMember) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
            if open && shown?.id == member.id {
                open = false
            } else {
                selection = member.id
                open = true
            }
        }
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
            if !open, selection == nil { selection = (members.first(where: \.running) ?? members.first)?.id }
            open.toggle()
        }
    }
}
