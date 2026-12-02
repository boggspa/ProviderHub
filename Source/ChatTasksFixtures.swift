import AppKit
import SwiftUI

// Fixture data for the Tasks mock: a board as the Chat Host might publish
// it. Six Teams (single agents and Teams, one folder and several; working,
// waiting on the user, failed, idle) and four tasks in the Inbox. The board
// has no limit, its default, so nothing is queued.
// Only the render harness reads it; the views take any ChatTasksSnapshot.

enum ChatTasksFixtures {
    static let bf2 = "/Users/x/Developer/BF2-Rework"
    static let msh = "/Users/x/Developer/msh-tools"
    static let hub = "/Users/x/Developer/Provider Hub"
    static let site = "/Users/x/Developer/providerhub.dev"

    static func routes() -> [ChatRoute] {
        let json = """
        [{"id":"sol","route":"codex/gpt-6.1-sol","label":"GPT 6.1 Sol","provider":"codex","account":"a","accountLabel":"Personal","scope":"s","efforts":["low","medium","high"],"context":950000,"supportsTools":true,
          "presentation":{"runtimeProvider":"codex","displayProvider":"Codex","hueKey":"codex","accent":"#705AFF","shortCode":"CDX","logo":{"light":"provider-logos/provider-logo-codex-cloud.png","scale":0.88,"template":true,"tint":"accent"}}},
         {"id":"opus","route":"claude/opus","label":"Claude Opus 5.5","provider":"claude","account":"a","accountLabel":"Personal","scope":"s","efforts":["high"],"context":1000000,"supportsTools":true,
          "presentation":{"runtimeProvider":"claude","displayProvider":"Claude","hueKey":"claude","accent":"#B16105","shortCode":"CLD","logo":{"light":"provider-logos/provider-logo-claude-spark.png","scale":1.15}}},
         {"id":"mistral","route":"mistral/mistral-medium","label":"Mistral Medium 3.5","provider":"mistral","account":"a","accountLabel":"Personal","scope":"s","efforts":["high"],"context":256000,"supportsTools":true,
          "presentation":{"runtimeProvider":"mistral","displayProvider":"Mistral","hueKey":"mistral","accent":"#D44404","shortCode":"MST","logo":{"light":"provider-logos/provider-logo-mistral.png","scale":1.08}}},
         {"id":"gemini","route":"gemini/gemini-3.5-pro","label":"Gemini 3.5 Pro","provider":"gemini","account":"a","accountLabel":"Personal","scope":"s","efforts":["high"],"context":1000000,"supportsTools":true,
          "presentation":{"runtimeProvider":"gemini","displayProvider":"Gemini","hueKey":"antigravity","accent":"#308713","shortCode":"GEM","logo":{"light":"provider-logos/provider-logo-gemini.png"}}},
         {"id":"kimi","route":"kimi/kimi-k3","label":"Kimi K3","provider":"kimi","account":"a","accountLabel":"Personal","scope":"s","efforts":["high"],"context":256000,"supportsTools":true,
          "presentation":{"runtimeProvider":"kimi","displayProvider":"Kimi","hueKey":"kimi","accent":"#0073E6","shortCode":"KIM","logo":{"light":"provider-logos/provider-logo-kimi.png"}}},
         {"id":"grok","route":"grok/grok-5","label":"Grok 5","provider":"grok","account":"a","accountLabel":"Personal","scope":"s","efforts":["high"],"context":2000000,"supportsTools":true,
          "presentation":{"runtimeProvider":"grok","displayProvider":"Grok","hueKey":"grok","accent":"#757575","shortCode":"GRK","logo":{"light":"provider-logos/provider-logo-grok-on-light.png","dark":"provider-logos/provider-logo-grok-on-dark.png"}}}]
        """
        do { return try JSONDecoder().decode([ChatRoute].self, from: Data(json.utf8)) }
        catch { fatalError("Tasks fixture routes: \(error)") }
    }

    @MainActor static func snapshot(now: Date = Date()) -> ChatTasksSnapshot {
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        typealias Seat = ChatTasksTeam.Seat
        let teams = [
            ChatTasksTeam(id: "t1", name: "Kamino renderer", seats: [
                Seat(id: "m1", name: "Sol", choice: "sol", effort: "high", responsibility: "Importer and renderer", status: "working",
                     nextStep: "Reading how the sky file stores the sun.", usage: 172_900, context: 950_000),
                Seat(id: "m2", name: "Opus", choice: "opus", effort: "high", responsibility: "Reviews each change before it lands",
                     status: "working", nextStep: "Checking the quaternion order against the msh readers.", usage: 412_000, context: 1_000_000),
                Seat(id: "m3", name: "Medium", choice: "mistral", effort: "high", responsibility: "Docs", status: "queued",
                     usage: 31_000, context: 256_000)],
                workspaces: [bf2, msh], approvalMode: "accept_edits", state: .working, updated: ago(1), held: 1, busy: true),
            ChatTasksTeam(id: "t2", name: "Release 0.5.72", seats: [
                Seat(id: "r", name: "Opus", choice: "opus", effort: "high", responsibility: "Release captain", status: "waiting",
                     nextStep: "Waiting for approval to build and notarise.", usage: 96_400, context: 1_000_000)],
                workspaces: [hub], approvalMode: "manual", state: .needsApproval,
                approval: ChatApproval(id: "a1", summary: "Run in \(hub):\nbash Source/build.sh && python3 Source/package_macos.py --notarize",
                                       workspace: hub, detail: nil, chat: "t2"),
                approvalSeat: "r", updated: ago(2)),
            ChatTasksTeam(id: "t3", name: "Remote client parity", seats: [
                Seat(id: "p", name: "Sol", choice: "sol", effort: "high", responsibility: "AppKit client", status: "working",
                     nextStep: "Porting the roster strip to AppKit.", usage: 288_000, context: 950_000),
                Seat(id: "q", name: "Opus", choice: "opus", effort: "high", responsibility: "Checks it on Big Sur", status: "ready",
                     usage: 54_000, context: 1_000_000)],
                workspaces: [hub], approvalMode: "yolo", state: .working, updated: ago(3)),
            ChatTasksTeam(id: "t4", name: "Docs sweep", seats: [
                Seat(id: "g1", name: "Gemini", choice: "gemini", effort: "high", responsibility: "Guides", status: "done"),
                Seat(id: "g2", name: "Kimi", choice: "kimi", effort: "high", responsibility: "Links and screenshots", status: "done")],
                workspaces: [hub, site], approvalMode: "manual", state: .idle, updated: ago(64)),
            ChatTasksTeam(id: "t5", name: "Water shader", seats: [
                Seat(id: "s1", name: "Sol", choice: "sol", effort: "medium", responsibility: "", status: "queued")],
                workspaces: [bf2], approvalMode: "manual", state: .idle, updated: ago(15)),
            ChatTasksTeam(id: "t6", name: "Gateway keepalives", seats: [
                Seat(id: "x", name: "Grok", choice: "grok", effort: "high", responsibility: "Stream framing", status: "error",
                     failure: "The provider refused the request (402): no balance left."),
                Seat(id: "y", name: "Opus", choice: "opus", effort: "high", responsibility: "Tests", status: "done")],
                workspaces: [hub], approvalMode: "manual", state: .failed, updated: ago(42)),
        ]
        let original = frame(seam: false), build = frame(seam: true)
        let tasks = [
            // The Inbox.
            ChatTaskItem(id: "i1", title: "Fix the seam where the sky dome meets the horizon",
                         detail: "On Kamino a thin bright line shows where the sky dome meets the water, most visible at dusk. The first screenshot is the original game, the second our build. Match the original: no line, and the haze blends into the water.",
                         references: [ChatTaskReference(id: "f1", kind: .image, name: "kamino-original.png", location: original),
                                      ChatTaskReference(id: "f2", kind: .image, name: "kamino-build.png", location: build),
                                      ChatTaskReference(id: "f3", kind: .link, name: "Sky dome horizon band",
                                                        location: "https://github.com/PrismaticFlower/SWBF-msh-Blender-IO/issues/41")],
                         workspace: bf2, updated: ago(58)),
            ChatTaskItem(id: "i2", title: "Profile transcript scrolling on the 2008 MacBook Pro",
                         detail: "Scrolling a long Team chat drops frames on the Core 2 Duo. Measure first, as the profiling notes describe.",
                         references: [ChatTaskReference(id: "f4", kind: .file, name: "transcript-scroll-profiling.md",
                                                        location: hub + "/docs/transcript-scroll-profiling.md")],
                         workspace: hub, updated: ago(190)),
            ChatTaskItem(id: "i3", title: "Add Kimi K3 to the Claude CLI catalogue", workspace: hub, updated: ago(60 * 26)),
            ChatTaskItem(id: "i4", title: "Write the Tasks tab announcement", updated: ago(60 * 50)),
            // Kamino renderer.
            ChatTaskItem(id: "k1", title: "Read the sun direction from the sky file",
                         detail: "The prototype hard-codes the light. Read it from the level's sky file and hand it to the renderer.",
                         team: "t1", owner: "m1", status: "in_progress", updated: ago(4)),
            ChatTaskItem(id: "k2", title: "Review the importer patch",
                         detail: "Check the quaternion order change against the readers in msh-tools before it lands.",
                         team: "t1", owner: "m2", status: "in_progress", updated: ago(2)),
            ChatTaskItem(id: "k3", title: "Document the msh rotation convention",
                         detail: "A short note in msh-tools for whoever touches the readers next.",
                         team: "t1", owner: "m3", status: "pending", updated: ago(30)),
            ChatTaskItem(id: "k4", title: "Capture a reference frame at dusk",
                         detail: "Same camera as the original game's loading screen.",
                         references: [ChatTaskReference(id: "f5", kind: .image, name: "loading-screen.png", location: original)],
                         team: "t1", status: "pending", updated: ago(40)),
            // Given from the board while the Team works: held until its run ends.
            ChatTaskItem(id: "k5", title: "Check the water shader against −8 m", team: "t1", status: "pending", updated: ago(45),
                         source: "user", delivery: "held"),
            ChatTaskItem(id: "k6", title: "Create the BF2-Rework repo", team: "t1", owner: "m1", status: "completed", updated: ago(300)),
            ChatTaskItem(id: "k7", title: "Fix placement rotations", team: "t1", owner: "m1", status: "completed", updated: ago(120)),
            ChatTaskItem(id: "k8", title: "Agree the coordinate convention", team: "t1", owner: "m2", status: "completed", updated: ago(150)),
            // Release 0.5.72.
            ChatTaskItem(id: "r1", title: "Bump Provider Hub to build 137", team: "t2", owner: "r", status: "completed", updated: ago(25)),
            ChatTaskItem(id: "r2", title: "Build, notarise and staple",
                         detail: "build.sh, then package_macos.py; wait for notarytool before stapling.",
                         team: "t2", owner: "r", status: "in_progress", updated: ago(3)),
            ChatTaskItem(id: "r3", title: "Write the release notes", team: "t2", owner: "r", status: "pending", updated: ago(25)),
            // Remote client parity.
            ChatTaskItem(id: "p1", title: "Give the Remote composer the roster picker",
                         detail: "The same strip, seat fields and browser as the Mac app, in AppKit.",
                         team: "t3", owner: "p", status: "in_progress", updated: ago(6)),
            ChatTaskItem(id: "p2", title: "Match the Team pane on the 2008 MacBook Pro", team: "t3", owner: "q", status: "pending", updated: ago(20)),
            ChatTaskItem(id: "p3", title: "Check Big Sur's text rendering in the transcript", team: "t3", status: "pending", updated: ago(22)),
            ChatTaskItem(id: "p4", title: "Listen on several addresses", team: "t3", owner: "p", status: "completed", updated: ago(200)),
            // Docs sweep, all done.
            ChatTaskItem(id: "d1", title: "Rewrite chat-team.md for the roster picker", team: "t4", owner: "g1", status: "completed", updated: ago(90)),
            ChatTaskItem(id: "d2", title: "Document scheduled messages", team: "t4", owner: "g2", status: "completed", updated: ago(80)),
            ChatTaskItem(id: "d3", title: "Refresh the quick-start screenshots", team: "t4", owner: "g1", status: "completed", updated: ago(70)),
            ChatTaskItem(id: "d4", title: "Check every link on providerhub.dev", team: "t4", owner: "g2", status: "completed", updated: ago(65)),
            // Water shader, idle: its tasks are given and wait for a member.
            ChatTaskItem(id: "w1", title: "Match the water tint to the reference", team: "t5", owner: "s1", status: "pending", updated: ago(15)),
            ChatTaskItem(id: "w2", title: "Add foam where the platforms meet the water", team: "t5", status: "pending", updated: ago(15)),
            // Gateway keepalives, stopped by a provider error.
            ChatTaskItem(id: "g1", title: "Send SSE keepalives as parsed events",
                         detail: "Codex resets its 300 s idle timer only on parsed events; comments are invisible to it.",
                         team: "t6", owner: "x", status: "blocked", updated: ago(42)),
            ChatTaskItem(id: "g2", title: "Add a 300 s idle watchdog test", team: "t6", owner: "y", status: "completed", updated: ago(50)),
        ]
        return ChatTasksSnapshot(teams: teams, tasks: tasks, limit: nil, archived: 37)
    }

    /// The New task sheet part-way through: the first Inbox task, as if it
    /// were being written now and given to the Kamino renderer Team.
    @MainActor static func draft() -> ChatTaskItem {
        var task = snapshot().inbox[0]
        task.id = "draft"; task.team = "t1"
        return task
    }

    /// The New Team sheet part-way through.
    static let teamDraft = ChatTasksTeamDraft(name: "Sky and water", folders: [bf2, msh], approval: "accept_edits")

    /// The New Team sheet's roster: a board Team, so one seat stays a Team.
    static func roster() -> ChatRosterState {
        ChatRosterState(seats: [
            ChatRosterSeat(id: "s1", name: "Sol", choice: "sol", effort: "high", responsibility: "Builds the importer and renderer", defaultName: false),
            ChatRosterSeat(id: "s2", name: "Opus", choice: "opus", effort: "high", responsibility: "Reviews each change before it lands", defaultName: false),
        ], board: true)
    }

    /// The archive of finished tasks, newest first.
    static func archive(now: Date = Date()) -> [ChatArchivedTask] {
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        return [
            ChatArchivedTask(task: "a1", chat: "t2", team: "Release 0.5.72", title: "Bump Provider Hub to build 137",
                             owner: "r", ownerName: "Opus", source: "user", completedAt: ago(25)),
            ChatArchivedTask(task: "a2", chat: "t4", team: "Docs sweep", title: "Check every link on providerhub.dev",
                             detail: "Every page, the footer included; fix or remove what is dead.", owner: "g2", ownerName: "Kimi",
                             source: "user", completedAt: ago(65)),
            ChatArchivedTask(task: "a3", chat: "t4", team: "Docs sweep", title: "Refresh the quick-start screenshots",
                             owner: "g1", ownerName: "Gemini", source: "member", completedAt: ago(70)),
            ChatArchivedTask(task: "a4", chat: "t1", team: "Kamino renderer", title: "Fix placement rotations",
                             detail: "World placements store x, y, z, w; the renderer wants w first.", owner: "m1", ownerName: "Sol",
                             source: "user", completedAt: ago(120)),
            ChatArchivedTask(task: "a5", chat: "t1", team: "Kamino renderer", title: "Create the BF2-Rework repo",
                             owner: "m1", ownerName: "Sol", source: "user", completedAt: ago(300)),
        ]
    }

    /// A frame of Kamino at dusk, drawn here and saved where the sheet reads
    /// screenshots from: the original game, or our build with its seam.
    @MainActor static func frame(seam: Bool) -> String {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("provider-hub-tasks-\(seam ? "build" : "original").png")
        let renderer = ImageRenderer(content: ChatTasksFixtureFrame(seam: seam))
        renderer.scale = 2
        if let image = renderer.nsImage, let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
           let data = bitmap.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
        return path
    }
}

/// Sky, sun, water and three platforms on stilts; our build adds the bright
/// line at the horizon that the task is about.
private struct ChatTasksFixtureFrame: View {
    var seam: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                LinearGradient(colors: [Color(red: 0.10, green: 0.13, blue: 0.24), Color(red: 0.47, green: 0.42, blue: 0.52),
                                        Color(red: 0.88, green: 0.62, blue: 0.47)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 120)
                Rectangle().fill(seam ? Color.white.opacity(0.95) : Color(red: 0.70, green: 0.55, blue: 0.50)).frame(height: seam ? 2 : 1)
                LinearGradient(colors: [Color(red: 0.30, green: 0.33, blue: 0.42), Color(red: 0.05, green: 0.10, blue: 0.17)],
                               startPoint: .top, endPoint: .bottom)
            }
            Circle().fill(Color(red: 1.0, green: 0.86, blue: 0.68)).frame(width: 26, height: 26).offset(x: 214, y: 86)
            ForEach(0..<3, id: \.self) { index in
                let width: CGFloat = index == 1 ? 78 : 58
                VStack(spacing: 0) {
                    Capsule().fill(Color(white: 0.66)).frame(width: width, height: 10)
                    HStack {
                        Rectangle().fill(Color(white: 0.42)).frame(width: 4)
                        Spacer()
                        Rectangle().fill(Color(white: 0.42)).frame(width: 4)
                    }
                    .frame(width: width - 14, height: 34)
                }
                .offset(x: CGFloat(22 + index * 92), y: CGFloat(index == 1 ? 98 : 108))
            }
        }
        .frame(width: 300, height: 200, alignment: .topLeading)
        .clipped()
    }
}
