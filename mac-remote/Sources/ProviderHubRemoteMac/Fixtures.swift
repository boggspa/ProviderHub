import AppKit
import ProviderHubRemoteCore

/// Recorded chats in the Mac host's own wire format, for --demo, --snapshot,
/// --selftest and the tests. Everything goes through CompanionStore.receive,
/// exactly as a real Mac's events do; nothing here touches the network.
enum Fixtures {
    static let solo = String(repeating: "ab", count: 16)
    static let team = String(repeating: "cd", count: 16)
    static let idle = String(repeating: "ef", count: 16)
    static let other = String(repeating: "12", count: 16)
    static let workspace = "/Users/x/Developer/BF2-Rework"
    static let approvalID = String(repeating: "a1", count: 8)
    static let questionID = String(repeating: "b2", count: 8)
    /// A pairing with a Mac that listens on its LAN and Tailscale addresses,
    /// as Devices… copies it.
    static let pairing = "{\"host\":\"192.168.1.20\",\"hosts\":[\"192.168.1.20\",\"100.101.102.103\"],\"port\":51820,\"sessionId\":\"demo\",\"macIdentityPubKey\":\"\(Data(count: 32).base64EncodedString())\"}"

    static let models: [[String: Any]] = [
        ["id": "codex/gpt-6.1-sol|", "route": "codex/gpt-6.1-sol", "label": "GPT 6.1 Sol", "provider": "Codex", "accountLabel": "Codex",
         "efforts": ["low", "medium", "high", "xhigh"], "context": 950000, "supportsTools": true,
         "speeds": [["id": "fast", "label": "Fast", "detail": "2x speed, 2x usage"],
                    ["id": "ultrafast", "label": "Ultrafast", "detail": "Up to 4.5x speed · 6x usage"]]],
        ["id": "codex/gpt-6.1-luna|", "route": "codex/gpt-6.1-luna", "label": "GPT 6.1 Luna", "provider": "Codex", "accountLabel": "Codex",
         "efforts": ["low", "high"], "context": 400000, "supportsTools": true],
        ["id": "claude/opus|", "route": "claude/opus", "label": "Claude Opus 5.5", "provider": "Claude", "accountLabel": "Claude",
         "efforts": ["high", "max"], "context": 1000000, "supportsTools": true],
        ["id": "mistral/mistral-medium|", "route": "mistral/mistral-medium", "label": "Mistral Medium 3.5", "provider": "Mistral",
         "accountLabel": "Mistral", "efforts": ["high"], "context": 256000, "supportsTools": true],
    ]

    static let patch = "Applied patch:\nBF2-Rework/tools/import_kamino.py\n\n*** Begin Patch\n*** Update File: BF2-Rework/tools/import_kamino.py\n@@\n-    water = 0\n+    water = level.water_height\n+    sun = level.sun_direction\n*** End Patch"

    static let reply = """
    ## What I found

    The importer treats **world placements** and *mesh-local* rotations the same way, which is why Kamino's platforms sit a quarter-turn off. Two fixes are needed:

    1. Convert placement quaternions from `(x, y, z, w)` to the renderer's `(w, x, y, z)` order.
    2. Read `water_height` from the level instead of assuming zero.
       - The old default was ~~sea level~~ zero.
       - Kamino stores it per level.

    ```swift
    func placement(_ node: MshNode) -> simd_quatf {
        // The file stores x, y, z, w; simd wants the real part separately.
        let q = node.rotation
        return simd_quatf(ix: q.x, iy: q.y, iz: q.z, r: q.w).normalized
    }
    ```

    | Object | Before | After |
    | :--- | ---: | ---: |
    | Platforms | 412 | 412 |
    | Misrotated | 97 | 0 |
    | Water height | 0 m | -8 m |

    > The sun direction is still read from the sky file, so lighting is unchanged.

    See [the msh notes](https://github.com/PrismaticFlower/SWBF-msh-Blender-IO) for the format.

    Sources: [SWBF msh notes](<https://github.com/PrismaticFlower/SWBF-msh-Blender-IO>), [simd quaternions](<https://developer.apple.com/documentation/accelerate/simd>)
    """

    /// What the demo host streams back when a message is sent.
    static let streamed = """
    I checked the sky file. The sun is stored as a **unit vector** in world space, so no conversion is needed:

    - `sun_direction` reads `(0.31, -0.82, 0.48)` for Kamino.
    - The renderer already normalises it.

    ```python
    def sun(level):
        # World space, y up, already unit length.
        return level.sky.sun_direction
    ```

    Nothing to change here. The capture matches the reference.
    """

    private static func numbered(_ rows: [[String: Any]], prefix: String, route: String, start: Double) -> [[String: Any]] {
        rows.enumerated().map { index, row in
            var value: [String: Any] = ["id": "\(prefix)\(index + 1)", "route": route, "time": start + Double(index) * 40]
            for (key, item) in row { value[key] = item }
            return value
        }
    }

    static func entries(_ chat: String, now: Date = Date()) -> [[String: Any]] {
        // Ten minutes ago, so the turn under way has a believable clock.
        let start = now.timeIntervalSince1970 - 600
        switch chat {
        case team:
            let sol: [String: Any] = ["route": "codex/gpt-6.1-sol", "memberID": "m1", "memberName": "Sol"]
            let opus: [String: Any] = ["route": "claude/opus", "memberID": "m2", "memberName": "Opus"]
            func row(_ member: [String: Any], _ fields: [String: Any]) -> [String: Any] { member.merging(fields) { _, new in new } }
            let ask = "Lets make a fresh folder in here 'BF2-Rework' that can be our workspace repo, and get Kamino rendering natively. @Opus please review as Sol goes."
            return numbered([
                ["role": "user", "text": ask,
                 "mentions": [["id": "m2", "name": "Opus", "route": "claude/opus", "start": (ask as NSString).range(of: "@Opus").location, "length": 5]]],
                row(sol, ["role": "assistant", "text": ""]),
                row(sol, ["role": "tool", "tool": "web_search", "summary": "Web search: SWBF2 msh format reader", "detail": "https://github.com/PrismaticFlower/SWBF-msh-Blender-IO"]),
                row(sol, ["role": "assistant", "text": ""]),
                row(sol, ["role": "tool", "tool": "run_shell", "summary": "Run in \(workspace):\nmkdir -p BF2-Rework && cd BF2-Rework && git init", "detail": "Initialized empty Git repository in \(workspace)/.git/"]),
                row(sol, ["role": "assistant", "text": ""]),
                row(sol, ["role": "tool", "tool": "read_file", "summary": "Read BF2-Rework/tools/import_kamino.py (line 85, limit 175)", "detail": "85: def load():"]),
                row(sol, ["role": "assistant", "text": "The map has **412 base objects**; my earlier quick count was high. I also found a rotation convention that matters here: world placements and mesh files store rotations differently. I'm matching the existing `msh` readers before checking the assembled scene."]),
                row(sol, ["role": "tool", "tool": "apply_patch", "summary": "Apply patch:\nUpdate: BF2-Rework/tools/import_kamino.py\nAdd: BF2-Rework/Sources/Renderer.swift", "detail": patch,
                          "changedFiles": ["BF2-Rework/tools/import_kamino.py", "BF2-Rework/Sources/Renderer.swift"]]),
                ["role": "notice", "text": "Team contribution checkpoint reached. The round budget was used up. Send a message to continue."],
                row(opus, ["role": "assistant", "text": ""]),
                row(opus, ["role": "tool", "tool": "search_history", "summary": "search_history", "detail": "2 matches"]),
                row(opus, ["role": "tool", "tool": "run_shell", "summary": "Run in \(workspace):\nls BF2-Rework/Sources", "detail": "Renderer.swift"]),
                row(opus, ["role": "assistant", "text": "I've confirmed Kamino has no visible ground, only water. That water sits at **-8 m**, but the prototype draws it at 0 m. Now I'm checking how the sun direction is stored, then I'll make the changes."]),
                row(opus, ["role": "tool", "tool": "run_shell", "summary": "Run in \(workspace):\ngrep -n sun BF2-Rework/tools/import_kamino.py", "detail": "Running…"]),
            ], prefix: "t", route: "codex/gpt-6.1-sol", start: start)
        case idle:
            return numbered([
                ["role": "user", "text": "Why is the water plane at zero?"],
                ["role": "assistant", "text": "Because the importer never reads `water_height`. It assumes sea level for every map, which happens to be right for most of them and wrong for Kamino."],
            ], prefix: "i", route: "mistral/mistral-medium", start: start - 86400)
        case other:
            return numbered([
                ["role": "user", "text": "Draft the release checklist for build 135."],
                ["role": "assistant", "text": "### Before tagging\n\n1. Run the full Python suite.\n2. Build the universal app and notarise it.\n3. Confirm the companion pairs on LAN and over Tailscale.\n\n---\n\nEverything else is unchanged from build 134."],
            ], prefix: "o", route: "claude/opus", start: start - 172800)
        default:
            return numbered([
                ["role": "user", "text": "Kamino's platforms look rotated and the water is at the wrong height. Can you find out why and fix the importer?",
                 "attachments": [["id": "file", "name": "capture-kamino.png", "kind": "image", "size": 482_000]]],
                ["role": "assistant", "text": ""],
                ["role": "tool", "tool": "read_file", "summary": "Read BF2-Rework/tools/import_kamino.py (line 85, limit 175)", "detail": "85: def load():\n86:     scene = Scene()\n87:     water = 0"],
                ["role": "assistant", "text": ""],
                ["role": "tool", "tool": "search_files", "summary": "Search BF2-Rework for 'water_height' (glob *.py)", "detail": "tools/level.py:12:    water_height: float"],
                ["role": "assistant", "text": ""],
                ["role": "tool", "tool": "run_shell", "summary": "Run in \(workspace):\nswift build -c release 2>&1 | tail -20", "detail": "Compiling Renderer Renderer.swift\nBuild complete! (4.21s)"],
                ["role": "assistant", "text": reply],
                ["role": "tool", "tool": "apply_patch", "summary": "Apply patch:\nUpdate: BF2-Rework/tools/import_kamino.py\nAdd: BF2-Rework/Sources/Renderer.swift", "detail": patch,
                 "changedFiles": ["BF2-Rework/tools/import_kamino.py", "BF2-Rework/Sources/Renderer.swift"]],
                ["role": "assistant", "text": "Both fixes are in. The build passes and the capture now shows the platforms aligned with the water at **-8 m**."],
                ["role": "user", "text": "Nice. Can you also check the sun direction?"],
                ["role": "assistant", "text": ""],
                ["role": "tool", "tool": "run_shell", "summary": "Run in \(workspace):\ngrep -n sun BF2-Rework/tools/import_kamino.py", "detail": "Running…"],
            ], prefix: "e", route: "codex/gpt-6.1-sol", start: start)
        }
    }

    /// Older rows the demo host returns when asked for history.
    static func older(_ chat: String, now: Date = Date()) -> [[String: Any]] {
        numbered([
            ["role": "user", "text": "Before we start: which maps does the importer already handle?"],
            ["role": "assistant", "text": "Three so far: **Naboo**, **Hoth** and **Endor**. Kamino is the first with a water plane below the origin."],
        ], prefix: "h", route: chat == team ? "codex/gpt-6.1-sol" : "codex/gpt-6.1-sol", start: now.timeIntervalSince1970 - 7200)
    }

    static let members: [[String: Any]] = [
        ["id": "m1", "name": "Sol", "label": "GPT 6.1 Sol", "choice": "codex/gpt-6.1-sol|", "route": "codex/gpt-6.1-sol", "effort": "high",
         "responsibility": "Importer and renderer", "status": "queued", "nextStep": "Wire the sun direction once Opus confirms the format.",
         "contributions": 2, "usage": 172900, "context": 950000],
        ["id": "m2", "name": "Opus", "label": "Claude Opus 5.5", "choice": "claude/opus|", "route": "claude/opus", "effort": "high",
         "responsibility": "Review", "status": "working", "nextStep": "Check how the sky file stores the sun.", "contributions": 1,
         "usage": 812000, "context": 1000000],
        ["id": "m3", "name": "Medium", "label": "Mistral Medium 3.5", "choice": "mistral/mistral-medium|", "route": "mistral/mistral-medium",
         "effort": "high", "responsibility": "Docs", "status": "queued", "nextStep": "", "contributions": 0],
    ]

    /// When this pretend Mac came up: its processes' clocks count from here,
    /// so each refresh of the panel agrees with the last.
    private static let opened = Date().timeIntervalSince1970

    /// The control panels of one chat, as `remote_inspect` and its siblings fill them.
    static func panels(_ chat: String, busy: Bool, choice: String? = nil, effort: String = "high", approvalMode: String = "manual") -> [String: Any] {
        let isTeam = chat == team
        let chosen = choice ?? (chat == idle ? "mistral/mistral-medium|" : chat == other ? "claude/opus|" : "codex/gpt-6.1-sol|")
        var panels: [String: Any] = [
            "configuration": ["choice": chosen, "approvalMode": approvalMode, "workspace": chat == other ? hubWorkspace : workspace,
                              "effort": effort, "speed": "", "busy": busy, "runBusy": busy, "interrupting": false, "status": busy ? "Running" : "Ready"],
            // The header's Git line, as the Mac's `git_status` reports it.
            "git": ["branch": chat == other ? "release/0.5" : "main", "files": 3, "added": 60, "deleted": 7, "ahead": 1, "behind": 0,
                    "upstream": "origin/main"],
            "changes": ["files": [
                ["path": "tools/import_kamino.py", "status": "M", "added": 12, "deleted": 7, "binary": false,
                 "diff": "diff --git a/tools/import_kamino.py b/tools/import_kamino.py\n--- a/tools/import_kamino.py\n+++ b/tools/import_kamino.py\n@@ -85,7 +85,9 @@ def load():\n     scene = Scene()\n-    water = 0\n+    water = level.water_height\n+    sun = level.sun_direction\n     return scene"],
                ["path": "Sources/Renderer.swift", "status": "A", "added": 48, "deleted": 0, "binary": false,
                 "diff": "--- /dev/null\n+++ b/Sources/Renderer.swift\n@@ -0,0 +1,4 @@\n+import simd\n+\n+struct Renderer {\n+}"],
                ["path": "captures/kamino.png", "status": "A", "added": 0, "deleted": 0, "binary": true, "diff": ""]],
                "commits": [["hash": "4e7e461a9c", "subject": "Read water height from the level", "author": "Sol",
                             "files": [["path": "tools/level.py", "added": 3, "deleted": 1, "binary": false,
                                        "diff": "@@ -10,3 +10,5 @@\n-    pass\n+    water_height: float\n+    sun_direction: tuple"]]]],
                "truncated": false],
            "processes": [
                ["id": "process1", "pid": 48113, "command": "npm run dev -- --port 5173", "status": "running", "route": "codex/gpt-6.1-sol",
                 "started": opened - 252,
                 "output": "VITE v6.0.3  ready in 412 ms\n\n  ➜  Local:   http://localhost:5173/\n  ➜  Network: use --host to expose"],
                ["id": "process2", "pid": 47950, "command": "swift test --filter ImporterTests", "status": "exited", "code": 0, "route": "codex/gpt-6.1-sol",
                 "started": opened - 540, "ended": opened - 531.7,
                 "output": "Executed 14 tests, with 0 failures (0 unexpected) in 2.318 seconds"]],
            "blackboard": ["posts": [
                ["id": "post1", "key": "coords", "author": "m1", "authorName": "Sol", "route": "codex/gpt-6.1-sol", "category": "decision",
                 "body": "World placements are x, y, z, w. Convert before handing them to simd.", "updated": "2026-12-01T16:20:00Z"],
                ["id": "post2", "key": "water", "author": "m2", "authorName": "Opus", "route": "claude/opus", "category": "fact",
                 "body": "Kamino's water plane is at -8 m. Every other shipped map uses 0.", "updated": "2026-12-01T16:31:00Z",
                 "quote": ["excerpt": "water_height: float", "author": "tools/level.py", "kind": "file"]],
                ["id": "post3", "key": "no-sky-rewrite", "author": "user", "authorName": "You", "category": "do-not-repeat",
                 "body": "Do not rewrite the sky loader; it is shared with the other maps.", "updated": "2026-12-01T15:02:00Z"]],
                "attachments": [
                    ["id": "shot1", "name": "kamino-before.png", "kind": "image", "size": 412_000, "authorName": "Sol", "source": "board"],
                    ["id": "shot2", "name": "kamino-after.png", "kind": "image", "size": 398_000, "authorName": "Opus", "source": "board"],
                    ["id": "shot3", "name": "water-plane.png", "kind": "image", "size": 256_000, "authorName": "You", "source": "message"],
                    ["id": "spec", "name": "level-format.pdf", "kind": "pdf", "size": 1_204_000, "authorName": "Opus", "source": "board"],
                    ["id": "link", "name": "", "kind": "url", "url": "https://github.com/PrismaticFlower/SWBF-msh-Blender-IO", "size": 0,
                     "authorName": "Sol", "source": "board"]],
                "limits": ["posts": 48, "bodyBytes": 1500]],
        ]
        if isTeam {
            panels["team"] = ["enabled": true, "status": "working", "activeMemberID": "m2", "members": members,
                              "execution": ["mode": "contribution", "contextTokens": 200000, "processes": 3]]
            panels["todos"] = ["team": true, "lanes": [
                ["id": "m1", "name": "Sol", "route": "codex/gpt-6.1-sol", "done": 2, "total": 4, "items": [
                    ["id": "a", "content": "Read the msh placement format", "status": "completed"],
                    ["id": "b", "content": "Convert quaternions to simd order", "status": "completed"],
                    ["id": "c", "content": "Read water height from the level", "status": "in_progress"],
                    ["id": "d", "content": "Capture Kamino and compare", "status": "pending"]]],
                ["id": "m2", "name": "Opus", "route": "claude/opus", "done": 1, "total": 2, "items": [
                    ["id": "a", "content": "Review the placement change", "status": "completed"],
                    ["id": "b", "content": "Check how the sky file stores the sun", "status": "in_progress"]]]],
                "shared": ["id": "shared", "name": "Shared", "done": 0, "total": 1, "items": [
                    ["id": "s", "content": "Write up the coordinate conventions", "status": "pending", "ownerName": "Medium"]]]]
            panels["activity"] = ["busy": busy, "interrupting": false, "status": busy ? "Running" : "Ready", "rows": busy ? [
                ["id": "m2", "name": "Opus", "route": "claude/opus", "status": "working", "entryID": "t15", "kind": "tool", "tool": "run_shell",
                 "summary": "Run in \(workspace):\ngrep -n sun BF2-Rework/tools/import_kamino.py", "runningTool": true, "streaming": false, "reason": "", "stopping": false],
                ["id": "m1", "name": "Sol", "route": "codex/gpt-6.1-sol", "status": "waiting", "entryID": "t9", "kind": "tool", "tool": "apply_patch",
                 "summary": "", "runningTool": false, "streaming": false, "reason": "for Opus's review", "stopping": false]] : []]
        } else {
            panels["todos"] = ["team": false, "lanes": [
                ["id": "solo", "name": "", "route": Branding.route(ofChoice: chosen), "done": 2, "total": 3, "items": [
                    ["id": "a", "content": "Find why the platforms are rotated", "status": "completed"],
                    ["id": "b", "content": "Fix the water height", "status": "completed"],
                    ["id": "c", "content": "Check the sun direction", "status": "in_progress"]]]], "shared": NSNull()]
        }
        return panels
    }

    /// The second folder the pretend Mac's chats work in.
    static let hubWorkspace = "/Users/x/Developer/Provider Hub"

    static func chats(approval: Bool = false, busy: Set<String> = [solo, team]) -> [[String: Any]] {
        let now = Date().timeIntervalSince1970
        return [["id": solo, "title": "Fix Kamino's rotation and water height", "status": busy.contains(solo) ? "Running" : "Ready", "busy": busy.contains(solo),
                 "pendingApproval": approval, "modelLabel": "GPT 6.1 Sol", "providerLabel": "Codex", "accent": "#705AFF", "approvalMode": "manual",
                 "route": "codex/gpt-6.1-sol", "active": busy.contains(solo), "updated": now - 20, "workspace": workspace],
                ["id": team, "title": "Get Kamino rendering natively", "status": busy.contains(team) ? "Running" : "Ready", "busy": busy.contains(team),
                 "pendingApproval": false, "modelLabel": "Team · 3", "providerLabel": "Team", "accent": "#986781", "approvalMode": "manual",
                 "route": "codex/gpt-6.1-sol", "active": busy.contains(team), "updated": now - 300, "workspace": workspace],
                ["id": idle, "title": "Why is the water plane at zero?", "status": "Ready", "busy": false, "pendingApproval": false,
                 "modelLabel": "Mistral Medium 3.5", "providerLabel": "Mistral", "accent": "#D44404", "approvalMode": "accept_edits",
                 "route": "mistral/mistral-medium", "updated": now - 22 * 3600, "workspace": workspace],
                ["id": other, "title": "Release checklist for build 135", "status": "Ready", "busy": false, "pendingApproval": false,
                 "modelLabel": "Claude Opus 5.5", "providerLabel": "Claude", "accent": "#B16105", "approvalMode": "manual", "route": "claude/opus",
                 "updated": now - 2 * 86400, "workspace": hubWorkspace]]
    }

    static let approval: [String: Any] = ["id": approvalID, "summary": "Run in \(workspace):\nrm -rf build && swift build -c release",
                                          "detail": "rm -rf build && swift build -c release"]

    static func question(status: String = "pending", answers: [String: [String]] = [:]) -> [String: Any] {
        ["id": "q-entry", "role": "question", "route": "codex/gpt-6.1-sol", "question": [
            "id": questionID, "status": status, "mode": "wait", "asker": "GPT 6.1 Sol",
            "questions": [["id": "c1", "header": "Scope", "question": "Should the sun direction come from the sky file or the level?",
                           "options": [["label": "Sky file", "description": "Matches the original game"],
                                       ["label": "Level", "description": "One source of truth"]], "multiSelect": false]],
            "answers": answers]]
    }

    /// The Mac's opening snapshot with one chat selected. Between turns its
    /// last exchange (the grep still running) is not there yet. `extra`
    /// panels go over the chat's own, as a Mac with that state would send them.
    static func snapshot(_ chat: String, busy: Bool, approval: Bool = false, optionsVersion: Int = 2, extra: [String: Any] = [:]) -> [String: Any] {
        var controls: [String: Any] = ["version": 1, "extensionVersion": 6, "models": models,
                                       "options": ["version": optionsVersion, "host": ["version": "0.5.70", "build": "135"],
                                                   "workspaces": [["path": workspace, "name": "BF2-Rework"],
                                                                  ["path": "/Users/x/Developer/Provider Hub", "name": "Provider Hub"]]]]
        for (key, value) in panels(chat, busy: busy) { controls[key] = value }
        for (key, value) in extra { controls[key] = value }
        var running = Set([solo, team])
        if !busy { running.remove(chat) }
        var list = chats(approval: approval, busy: running)
        if let banked = extra["scheduled"] as? [[String: Any]], let index = list.firstIndex(where: { $0["id"] as? String == chat }) {
            list[index]["scheduledCount"] = banked.count
            if let next = banked.filter({ $0["state"] as? String != "failed" }).compactMap({ $0["due"] as? Double }).min() {
                list[index]["scheduledNext"] = next
            }
        }
        let rows = entries(chat)
        return ["method": "session.snapshot", "params": [
            "cursor": 0, "chats": list,
            "selected": ["id": chat, "busy": busy, "status": busy ? "Running" : "Ready", "hasMore": true,
                         "entries": busy ? rows : Array(rows.dropLast(2))],
            "controls": controls]]
    }

    /// A complete session for one scenario: "chat", "team" or "approval".
    static func session(_ scenario: String) -> [[String: Any]] {
        let chat = scenario == "team" ? team : solo
        var messages: [[String: Any]] = [snapshot(chat, busy: true, approval: scenario == "approval")]
        if scenario == "approval" {
            messages.append(["method": "session.delta", "params": ["cursor": 1, "event": ["event": "approval", "chat": chat, "approval": approval]]])
            messages.append(["method": "session.delta", "params": ["cursor": 2, "event": ["event": "entry", "chat": chat, "entry": question()]]])
            messages.append(["method": "session.delta", "params": ["cursor": 3, "event": [
                "event": "notice", "chat": chat, "message": "The Mac is low on disk space; the build cache was cleared."]]])
        }
        return messages
    }

    /// The fixture models by the Mac render harness's short names.
    private static let routes = ["sol": "codex/gpt-6.1-sol", "opus": "claude/opus", "mistral": "mistral/mistral-medium"]
    private static let labels = ["sol": "GPT 6.1 Sol", "opus": "Claude Opus 5.5", "mistral": "Mistral Medium 3.5"]

    /// The render harness's Team of three.
    static let trio: [(name: String, model: String, responsibility: String)] = [
        ("Sol", "sol", "Importer and renderer"), ("Opus", "opus", "Review every importer change"), ("Medium", "mistral", "Docs")]

    /// A Team panel of seats on the fixture models, as the Mac's render
    /// harness draws its pickers: the first seat on Fast, `working` the one at work.
    static func teamPanel(_ seats: [(name: String, model: String, responsibility: String)], enabled: Bool = true, working: String? = "m2", ranks: [String] = [],
                          execution: [String: Any] = ["mode": "task", "contextTokens": 200_000, "processes": 8, "minutes": 60]) -> [String: Any] {
        let members: [[String: Any]] = seats.enumerated().map { index, seat in
            let route = routes[seat.model] ?? ""
            var member: [String: Any] = [
                "id": "m\(index + 1)", "name": seat.name, "label": labels[seat.model] ?? "", "choice": route + "|", "route": route,
                "effort": "high", "speed": index == 0 ? "fast" : "", "responsibility": seat.responsibility,
                "status": working == "m\(index + 1)" ? "working" : "queued", "nextStep": "", "contributions": 1]
            if ranks.indices.contains(index) { member["rank"] = ranks[index] }
            return member
        }
        return ["enabled": enabled, "status": working == nil ? "ready" : "working", "activeMemberID": working ?? "",
                "members": members, "execution": execution]
    }

    /// A message banked for later, as the Mac's `scheduled` panel lists it.
    static func banked(_ id: String, in minutes: Double, _ text: String, state: String = "scheduled", reason: String = "",
                       files: [[String: Any]] = [], now: Date = Date()) -> [String: Any] {
        ["id": String(repeating: id, count: 16), "text": text, "attachments": files, "mentions": [Any](), "due": now.timeIntervalSince1970 + minutes * 60,
         "created": now.timeIntervalSince1970, "state": state, "reason": reason, "truncated": false]
    }

    /// The render harness's three: one soon, one held back, one that failed.
    static func three(now: Date = Date()) -> [[String: Any]] {
        [banked("5a", in: 38, "Check whether the sun direction survived the importer change, and post the capture to the Blackboard.", now: now),
         banked("5b", in: 14 * 60, "Run the full capture again.", state: "waiting", reason: "Waiting for one of the 16 running chats to finish.", now: now),
         banked("5c", in: 3 * 24 * 60, "@Opus review the importer notes before the release.", state: "failed",
                reason: "The tagged members are no longer in this Team.",
                files: [["id": "f1", "name": "importer-notes.md", "kind": "file", "size": 2048]], now: now)]
    }

    // MARK: Tasks

    static func hex(_ pair: String) -> String { String(repeating: pair, count: 16) }
    static let kamino = team
    static let release = hex("70"), gateway = hex("71"), parity = hex("72"), water = hex("73"), docs = hex("74")
    /// The Inbox task the `tasks-task` sheet edits.
    static let seamTask = hex("e1")

    /// A board seat as a Mac with extension 10 sends it: its responsibility
    /// too, "" when it has none, which the card's roles chip reads.
    private static func seat(_ id: String, _ name: String, _ route: String, _ status: String, failure: String = "",
                             responsibility: String = "") -> [String: Any] {
        ["id": id, "name": name, "choice": route + "|", "route": route, "status": status, "failure": failure, "responsibility": responsibility]
    }
    private static func row(_ id: String, _ title: String, owner: String = "", ownerName: String = "", status: String = "pending",
                            delivery: Any = "sent", detail: String = "", references: [[String: Any]] = [], updated: Double, pins: Int? = nil) -> [String: Any] {
        var row: [String: Any] = ["id": id, "title": title, "owner": owner, "ownerName": ownerName, "status": status, "source": "user",
                                  "delivery": delivery, "detail": detail, "references": references, "updated": updated]
        if let pins { row["pins"] = pins }
        if status == "completed" { row["completedAt"] = updated }
        return row
    }
    private static func folder(_ path: String) -> [String: Any] { ["path": path, "name": (path as NSString).lastPathComponent] }
    /// One of a board Team's own folders past its primary, which the board can take away.
    private static func ownFolder(_ path: String) -> [String: Any] { folder(path).merging(["own": true]) { $1 } }

    /// The board as the Tasks agent's mocks draw it: a Team waiting on an
    /// approval, one failed, two working, one queued behind the limit of
    /// three, one done; four tasks in the Inbox.
    static func board(now: Date = Date()) -> [String: Any] {
        let t = now.timeIntervalSince1970
        let sol = "codex/gpt-6.1-sol", opus = "claude/opus", medium = "mistral/mistral-medium"
        func team(_ chat: String, _ title: String, _ state: String, folders: [String], own: [String] = [], mode: String = "manual",
                  members: [[String: Any]], tasks: [[String: Any]], approval: Any = NSNull(), failure: String = "", wait: String = "",
                  updated: Double) -> [String: Any] {
            ["chat": chat, "title": title, "state": state, "waitReason": wait, "failure": failure, "approvalMode": mode, "mode": "task",
             "enabled": true, "busy": state == "working", "held": tasks.filter { $0["delivery"] as? String == "held" }.count,
             "folders": folders.map { own.contains($0) ? ownFolder($0) : folder($0) }, "members": members, "approval": approval,
             "counts": [String: Any](), "tasks": tasks, "updated": updated, "place": folders.first == workspace ? 0 : 1]
        }
        let release = team(Self.release, "Release 0.5.72", "needsApproval", folders: [hubWorkspace],
            members: [seat("r1", "Opus", opus, "needs_input", responsibility: "Build, notarise and ship"),
                      seat("r2", "Sol", sol, "queued", responsibility: "Release notes")],
            tasks: [row(hex("a1"), "Notarise and staple the build", owner: "r1", ownerName: "Opus", status: "in_progress", updated: t - 120),
                    row(hex("a2"), "Write the release notes", owner: "r2", ownerName: "Sol", updated: t - 600),
                    row(hex("a3"), "Bump the version lines", owner: "r1", ownerName: "Opus", status: "completed", updated: t - 1800)],
            approval: ["id": hex("a9"), "summary": "Run in \(hubWorkspace):\nSource/build.sh --release && xcrun notarytool submit build/ProviderHub.zip --wait",
                       "detail": "Source/build.sh --release && xcrun notarytool submit build/ProviderHub.zip --wait", "member": "Opus"],
            updated: t - 60)
        let gateway = team(Self.gateway, "Gateway keepalives", "failed", folders: [hubWorkspace],
            members: [seat("g1", "Sol", sol, "error", failure: "The provider refused the request (402): not enough balance.", responsibility: "Keepalives"),
                      seat("g2", "Medium", medium, "queued", responsibility: "Verify against Codex's idle watchdog")],
            tasks: [row(hex("b1"), "Send a comment keepalive every 15 s", owner: "g1", ownerName: "Sol", status: "blocked", updated: t - 900),
                    row(hex("b2"), "Run Codex's idle watchdog test", owner: "g2", ownerName: "Medium", updated: t - 900)],
            failure: "The provider refused the request (402): not enough balance.", updated: t - 900)
        let kamino = team(Self.kamino, "Kamino renderer", "working", folders: [workspace, "/Users/x/Developer/msh-tools"],
            own: ["/Users/x/Developer/msh-tools"], mode: "accept_edits",
            members: [seat("m1", "Sol", sol, "working", responsibility: "Importer and renderer"),
                      seat("m2", "Opus", opus, "working", responsibility: "Review"),
                      seat("m3", "Medium", medium, "queued", responsibility: "Docs")],
            tasks: [row(hex("c1"), "Read the sun direction from the sky file", owner: "m1", ownerName: "Sol", status: "in_progress", detail: "The prototype hard-codes the light. Read it from the sky file, as the original does.", updated: t - 60),
                    row(hex("c2"), "Review the importer patch", owner: "m2", ownerName: "Opus", status: "in_progress", detail: "Check the quaternion order change against the msh readers.", updated: t - 90),
                    row(hex("c3"), "Document the msh rotation convention", owner: "m3", ownerName: "Medium", detail: "A short note in msh-tools for whoever touches the importer next.", updated: t - 300),
                    row(hex("c4"), "Capture Kamino at dusk", detail: "Same camera as the original game's loading screen.", updated: t - 400),
                    row(hex("c5"), "Check the water shader against −8 m", updated: t - 500),
                    row(hex("c6"), "Convert quaternions to simd order", owner: "m1", ownerName: "Sol", status: "completed", updated: t - 3000),
                    row(hex("c7"), "Read the msh placement format", owner: "m1", ownerName: "Sol", status: "completed", updated: t - 3600),
                    row(hex("c8"), "Review the placement change", owner: "m2", ownerName: "Opus", status: "completed", updated: t - 3300)],
            updated: t - 60)
        let parity = team(Self.parity, "Remote client parity", "working", folders: [hubWorkspace], mode: "accept_edits",
            members: [seat("p1", "Opus", opus, "working", responsibility: "Port the Mac's panes"),
                      seat("p2", "Sol", sol, "queued", responsibility: "Review each port on Big Sur")],
            tasks: [row(hex("d1"), "Match the Team pane on the 2008 MacBook Pro", owner: "p1", ownerName: "Opus", status: "in_progress", updated: t - 180),
                    row(hex("d2"), "Check Big Sur's text rendering in the transcript", delivery: "held", updated: t - 200),
                    row(hex("d3"), "Port the glass header", owner: "p2", ownerName: "Sol", status: "completed", updated: t - 4000),
                    row(hex("d4"), "Give the rail the Mac's rows", owner: "p2", ownerName: "Sol", updated: t - 4100)],
            updated: t - 180)
        let water = team(Self.water, "Water shader", "queued", folders: [workspace],
            members: [seat("w1", "Medium", medium, "queued")],
            tasks: [row(hex("e2"), "Match the water tint to the reference", owner: "w1", ownerName: "Medium", delivery: "held", updated: t - 700),
                    row(hex("e3"), "Add foam where the platforms meet the water", delivery: "held", updated: t - 700)],
            wait: "The board starts up to 3 Teams at once.", updated: t - 700)
        let docs = team(Self.docs, "Docs sweep", "idle", folders: [hubWorkspace],
            members: [seat("s1", "Medium", medium, "done", responsibility: "Screenshots"),
                      seat("s2", "Sol", sol, "done", responsibility: "Audit the links")],
            tasks: [row(hex("f1"), "Refresh the quick-start screenshots", owner: "s1", ownerName: "Medium", status: "completed", updated: t - 7200),
                    row(hex("f2"), "Check every link on providerhub.dev", owner: "s2", ownerName: "Sol", status: "completed", updated: t - 7000)],
            updated: t - 7000)
        func inbox(_ id: String, _ title: String, _ detail: String, _ path: String?, _ references: [[String: Any]], _ age: Double) -> [String: Any] {
            ["id": id, "title": title, "detail": detail, "workspace": path.map(folder) ?? NSNull(), "references": references, "updated": t - age,
             "place": path == nil ? 2 : path == workspace ? 0 : 1]
        }
        return ["version": 1, "limit": 3, "ceiling": 16, "running": 3, "archived": 37,
                "inbox": [inbox(seamTask, "Fix the seam where the sky dome meets the horizon",
                                "On Kamino a thin bright line shows where the sky dome meets the water, most visible at dusk. The first screenshot is the original game, the second our build. Match the original: no line, and the haze blends into the water.",
                                workspace, [["id": hex("01"), "kind": "image", "name": "kamino-original.png", "size": 412_000],
                                            ["id": hex("02"), "kind": "image", "name": "kamino-build.png", "size": 398_000],
                                            ["id": hex("03"), "kind": "link", "name": "Sky dome horizon band", "url": "https://github.com/example/msh-tools/issues/41"]], 58 * 60),
                          inbox(hex("e4"), "Profile transcript scrolling on the 2008 MacBook Pro", "", hubWorkspace,
                                [["id": hex("04"), "kind": "link", "name": "Instruments trace", "url": "https://example.com/trace"]], 3 * 3600),
                          inbox(hex("e5"), "Add Kimi K3 to the Claude CLI catalogue", "", hubWorkspace, [], 26 * 3600),
                          inbox(hex("e6"), "Write the Tasks tab announcement", "", nil, [], 2 * 86400 + 600)],
                "teams": [release, gateway, kamino, parity, water, docs], "projects": projects, "request": NSNull(), "created": NSNull()]
    }

    /// The projects the board's and the archive's rows point into.
    static let projects: [[String: Any]] = [["id": workspace, "name": (workspace as NSString).lastPathComponent],
                                            ["id": hubWorkspace, "name": (hubWorkspace as NSString).lastPathComponent],
                                            ["id": "providerhub:no-folder", "name": "No Folder"]]

    /// The archive as `remote_tasks_archive` answers: finished tasks, newest first.
    static func archive(now: Date = Date()) -> [[String: Any]] {
        let t = now.timeIntervalSince1970
        func row(_ id: String, _ chat: String, _ team: String, _ title: String, _ owner: String, _ ago: Double, detail: String = "") -> [String: Any] {
            ["id": hex(id), "chat": chat, "team": team, "title": title, "detail": detail, "owner": "", "ownerName": owner, "source": "user",
             "completedAt": t - ago, "place": chat == kamino ? 0 : 1]
        }
        return [row("f2", docs, "Docs sweep", "Check every link on providerhub.dev", "Sol", 2 * 3600),
                row("f1", docs, "Docs sweep", "Refresh the quick-start screenshots", "Medium", 2 * 3600 + 400,
                    detail: "Light and dark, at 1440 by 900, from the current build."),
                row("c6", kamino, "Kamino renderer", "Convert quaternions to simd order", "Sol", 26 * 3600),
                row("d3", parity, "Remote client parity", "Port the glass header", "Sol", 3 * 86400),
                row("a3", release, "Release 0.5.72", "Bump the version lines", "Opus", 4 * 86400)]
    }

    /// The archive's rows as Core reads them.
    static func archiveRows(now: Date = Date()) -> [RemoteArchivedTask] {
        let data = (try? JSONSerialization.data(withJSONObject: ["rows": archive(now: now), "projects": projects])) ?? Data()
        return RemoteArchivedTask.rows((try? JSONDecoder().decode(RemoteValue.self, from: data)) ?? .null)
    }

    /// The Team chat's own task board, as `remote_inspect` sends it to a Mac
    /// with Tasks: the board's Kamino rows with their details.
    static func teamTasks(now: Date = Date()) -> [String: Any] {
        let kamino = (board(now: now)["teams"] as? [[String: Any]])?.first { $0["chat"] as? String == team } ?? [:]
        var rows = kamino["tasks"] as? [[String: Any]] ?? []
        if let index = rows.firstIndex(where: { $0["id"] as? String == hex("c4") }) {
            rows[index]["detail"] = "Same camera as the original's loading screen, so the two line up."
            rows[index]["references"] = [["id": hex("05"), "kind": "image", "name": "loading-screen.png", "size": 220_000]]
        }
        if let index = rows.firstIndex(where: { $0["id"] as? String == hex("c1") }) { rows[index]["pins"] = 2 }
        return ["version": 1, "enabled": true, "onBoard": true, "held": 0, "counts": [String: Any](),
                "members": (kamino["members"] as? [[String: Any]] ?? []).map { $0.filter { $0.key != "failure" } }, "tasks": rows]
    }

    /// What `sched-later` has in the composer.
    static let laterDraft = "Check whether the sun direction survived the importer change."

    /// The snapshot scenarios that mirror the Mac render harness's composer
    /// set: the roster picker (`picker-*`, drawn alone at the picker's size)
    /// and scheduled messages (`sched-one` and `sched-three` in the window,
    /// `sched-later` and `sched-list` the panel alone). Nil for any other name.
    static func scenario(_ name: String) -> [[String: Any]]? {
        let six = trio + [("Scout", "sol", "Find reference captures"), ("Pax", "mistral", "Packaging"), ("Lin", "opus", "Tests")]
        switch name {
        case "picker-solo": return [snapshot(solo, busy: false)]
        case "picker-team": return [snapshot(team, busy: true, extra: ["team": teamPanel(trio)])]
        case "picker-panel":
            let panel = teamPanel(trio, working: nil, ranks: ["boss", "captain", "member"],
                                  execution: ["structure": "panel", "mode": "task", "contextTokens": 200_000, "processes": 8])
            return [snapshot(team, busy: false, optionsVersion: CompanionRoster.panelVersion, extra: ["team": panel])]
        case "picker-six": return [snapshot(team, busy: false, extra: ["team": teamPanel(six, working: nil)])]
        case "picker-off": return [snapshot(solo, busy: false, extra: ["team": teamPanel(trio, enabled: false, working: nil)])]
        case "picker-error":
            return [snapshot(team, busy: false, extra: ["team": teamPanel([("Sol", "sol", "Importer"), ("sol", "opus", "Review"), ("Medium", "mistral", "Docs")],
                                                                        working: nil)])]
        case "picker-run":
            return [snapshot(team, busy: true, extra: ["team": teamPanel(trio, execution: ["mode": "task", "contextTokens": 200_000, "processes": 8,
                                                                                            "minutes": 60, "tokens": 4_000_000])])]
        case "start":
            // Connected with no chats yet and none open: the Mac's welcome with its New chat button.
            // (The remote opens the first chat it is sent, so recents never show over a live list.)
            var start = snapshot(idle, busy: false)
            if var params = start["params"] as? [String: Any] {
                params["selected"] = nil
                params["chats"] = [Any]()
                start["params"] = params
            }
            return [start]
        case "fresh":
            // A new chat with nothing in it yet: the room the Mac's sky fills.
            var fresh = snapshot(idle, busy: false)
            if var params = fresh["params"] as? [String: Any], var selected = params["selected"] as? [String: Any] {
                selected["entries"] = [Any]()
                selected["hasMore"] = false
                params["selected"] = selected
                fresh["params"] = params
            }
            return [fresh]
        case "sched-one", "sched-later": return [snapshot(solo, busy: false, extra: ["scheduled": [three()[0]]])]
        case "sched-three", "sched-list": return [snapshot(solo, busy: true, extra: ["scheduled": three()])]
        case "tasks", "tasks-expanded", "tasks-task", "tasks-new-team", "tasks-team-pane", "tasks-archive", "tasks-held":
            // A Mac with Tasks and the board's edits (extension 10): the board,
            // and the Team chat's task board.
            let version = name == "tasks-new-team" ? CompanionRoster.panelVersion : 2
            return [snapshot(team, busy: true, optionsVersion: version, extra: ["extensionVersion": 10, "tasks": board(), "teamTasks": teamTasks()])]
        case "tasks-truncated":
            // The Kamino Team's lists cut to fit the frame, as the Mac marks them.
            var cut = board()
            var teams = cut["teams"] as? [[String: Any]] ?? []
            if let index = teams.firstIndex(where: { $0["chat"] as? String == kamino }) { teams[index]["truncated"] = true }
            cut["teams"] = teams
            cut["truncated"] = true
            return [snapshot(team, busy: true, extra: ["extensionVersion": 10, "tasks": cut, "teamTasks": teamTasks()])]
        case "context":
            // The chat once the Mac sends its token use, which hosts so far
            // do not: the ring before the turn time, as the Mac draws it.
            var configuration = panels(solo, busy: true)["configuration"] as? [String: Any] ?? [:]
            configuration["usage"] = 172_900
            return [snapshot(solo, busy: true, extra: ["configuration": configuration])]
        default: return transcriptScenario(name)
        }
    }
}

/// A stand-in for the Mac, for --demo: it answers the companion protocol from
/// the fixtures so every control can be tried with no host and no network.
/// Sending a message streams a reply back a few characters at a time.
final class DemoHost: RemoteTransport {
    var onMessage: (([String: Any]) -> Void)?
    var onStatus: ((String, String?) -> Void)?
    var onState: ((String) -> Void)?
    var onAddress: ((String?) -> Void)?
    var onPairing: ((String) -> Void)?

    private var cursor = 0
    private var selected = Fixtures.solo
    private var entries: [String: [[String: Any]]] = [:]
    private var busy: Set<String> = [Fixtures.solo, Fixtures.team]
    private var settings: [String: (choice: String?, effort: String, mode: String)] = [:]
    private var approval: [String: Any]? = Fixtures.approval
    private var stream: (chat: String, id: String, text: [Character], sent: Int)?
    private var counter = 0
    /// Messages banked for later, by chat, in delivery order.
    private var banked: [String: [[String: Any]]] = [:]
    /// Teams configured from here, by chat, over the fixtures' own.
    private var teams: [String: [String: Any]] = [:]
    /// The Tasks board, changed by what the remote asks of it.
    private var board = Fixtures.board()

    init() {
        for chat in [Fixtures.solo, Fixtures.team, Fixtures.idle, Fixtures.other] { entries[chat] = Fixtures.entries(chat) }
        entries[Fixtures.solo]?.append(Fixtures.question())
    }

    func connect(text: String) {
        DispatchQueue.main.async {
            self.onState?("ready")
            self.onAddress?((try? RemoteBootstrap.decodePairingText(text))?.addresses.first)
            self.onStatus?("Connected", nil)
            self.sendSnapshot()
        }
    }
    func disconnect() { stream = nil; onAddress?(nil); onStatus?("Disconnected", nil) }
    func snapshot() { DispatchQueue.main.async { self.sendSnapshot() } }

    private func panels(_ chat: String) -> [String: Any] {
        let setting = settings[chat]
        var panels = Fixtures.panels(chat, busy: busy.contains(chat), choice: setting?.choice, effort: setting?.effort ?? "high",
                                     approvalMode: setting?.mode ?? (chat == Fixtures.idle ? "accept_edits" : "manual"))
        panels["scheduled"] = banked[chat] ?? []
        if let team = teams[chat] { panels["team"] = team }
        panels["teamTasks"] = teamTasks(chat)
        return panels
    }

    /// A value from the remote as the fixtures' own JSON.
    private func json(_ value: RemoteValue) -> Any {
        switch value {
        case .object(let fields): return fields.mapValues(json)
        case .array(let rows): return rows.map(json)
        case .string(let text): return text
        case .number(let number): return number
        case .bool(let flag): return flag
        case .null: return NSNull()
        }
    }

    private func chats() -> [[String: Any]] { Fixtures.chats(approval: approval != nil, busy: busy) }

    private func sendSnapshot() {
        var controls: [String: Any] = ["version": 1, "extensionVersion": 7, "models": Fixtures.models,
                                       "options": ["version": CompanionRoster.panelVersion, "workspaces": [["path": Fixtures.workspace, "name": "BF2-Rework"],
                                                                                ["path": Fixtures.hubWorkspace, "name": "Provider Hub"]]]]
        for (key, value) in panels(selected) where key != "blackboard" { controls[key] = value }
        var params: [String: Any] = ["cursor": cursor, "chats": chats(),
            "selected": ["id": selected, "busy": busy.contains(selected), "status": busy.contains(selected) ? "Running" : "Ready",
                         "hasMore": true, "entries": Array((entries[selected] ?? []).suffix(30))],
            "controls": controls]
        if var pending = approval { pending["chat"] = Fixtures.solo; params["approval"] = pending }
        onMessage?(["method": "session.snapshot", "params": params])
    }

    private func emit(_ event: [String: Any]) {
        cursor += 1
        onMessage?(["method": "session.delta", "params": ["cursor": cursor, "event": event]])
    }

    private func ack(_ command: RemoteCommand, result: [String: Any] = [:], error: String? = nil) {
        var params: [String: Any] = ["requestId": command.requestId, "ok": error == nil, "result": result]
        if let error { params["error"] = error }
        onMessage?(["method": "session.ack", "params": params])
    }

    private func control(_ panel: String, _ chat: String?) {
        guard let chat, let value = panels(chat)[panel] else { return }
        emit(["event": "control", "chat": chat, "panel": panel, "value": value, "notice": ""])
    }

    func send(_ command: RemoteCommand) {
        DispatchQueue.main.async { self.handle(command) }
    }

    private func handle(_ command: RemoteCommand) {
        let chat = command.chat ?? selected
        switch command.method {
        case "chat.select":
            selected = chat
            emit(["event": "selected", "id": chat, "chat": chat, "entries": Array((entries[chat] ?? []).suffix(30)), "hasMore": true,
                  "busy": busy.contains(chat), "interrupting": false, "status": busy.contains(chat) ? "Running" : "Ready"])
            ack(command)
        case "chat.send", "chat.steer":
            ack(command)
            append(chat, ["role": "user", "text": command.text ?? "", "mentions": (command.mentions ?? []).map {
                ["id": $0.id, "name": $0.name, "route": $0.route, "start": $0.start, "length": $0.length] }])
            begin(chat)
        case "chat.stop":
            ack(command)
            finish(chat, stopped: true)
        case "chat.approve":
            approval = nil
            emit(["event": "approval", "chat": chat, "approval": NSNull()])
            emit(["event": "chats", "chats": chats()])
            ack(command)
        case "chat.answer_question":
            let answered = Fixtures.question(status: command.dismiss == true ? "dismissed" : "answered", answers: command.answers ?? [:])
            if let index = entries[chat]?.firstIndex(where: { $0["id"] as? String == "q-entry" }) { entries[chat]?[index] = answered }
            emit(["event": "entry", "chat": chat, "entry": answered])
            ack(command)
        case "chat.control":
            perform(command, chat: chat)
        default: ack(command, error: "unsupported command")
        }
    }

    private func perform(_ command: RemoteCommand, chat: String) {
        let arguments = command.arguments ?? [:]
        switch command.action {
        case "remote_inspect":
            for panel in ["configuration", "team", "todos", "activity", "scheduled", "teamTasks"] { control(panel, chat) }
            ack(command)
        case "team_task_user":
            ack(command, error: teamTaskUser(chat, arguments))
            control("teamTasks", chat)
            sendBoard()
        default:
            if !tasksAction(command, arguments) { perform2(command, chat: chat, arguments: arguments) }
        }
    }

    private func perform2(_ command: RemoteCommand, chat: String, arguments: [String: RemoteValue]) {
        switch command.action {
        case "remote_schedule":
            let item: [String: Any] = ["id": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                "text": arguments["text"]?.text ?? "", "due": arguments["due"]?.number ?? Date().timeIntervalSince1970,
                "created": Date().timeIntervalSince1970, "state": "scheduled", "reason": "", "truncated": false, "mentions": [Any](),
                "attachments": (arguments["uploads"]?.rows ?? []).enumerated().map { ["id": $1.text, "name": "Attachment \($0 + 1)", "kind": "file", "size": 0] }]
            banked[chat, default: []].append(item)
            banked[chat]?.sort { ($0["due"] as? Double ?? 0) < ($1["due"] as? Double ?? 0) }
            control("scheduled", chat)
            ack(command)
        case "configure_team":
            // Taken as asked; the first member's model becomes the chat's own, as chat_team.configure does.
            let rows = arguments["members"]?.rows ?? []
            let members: [[String: Any]] = rows.enumerated().map { index, row in
                let choice = row["choice"].text
                let model = Fixtures.models.first { $0["id"] as? String == choice }
                return ["id": row["id"].text.isEmpty ? "demo-m\(counter + index + 1)" : row["id"].text, "name": row["name"].text,
                        "label": model?["label"] as? String ?? "", "choice": choice, "route": model?["route"] as? String ?? "",
                        "effort": row["effort"].text, "speed": row["speed"].text, "responsibility": row["responsibility"].text,
                        "rank": ChatPanelRank(row["rank"].text).rawValue,
                        "status": "queued", "nextStep": "", "contributions": 0]
            }
            counter += rows.count
            teams[chat] = ["enabled": arguments["enabled"]?.flag ?? false, "status": "ready", "members": members,
                           "execution": arguments["execution"].map(json) ?? [String: Any]()]
            if let first = members.first?["choice"] as? String {
                settings[chat, default: (nil, "high", chat == Fixtures.idle ? "accept_edits" : "manual")].choice = first
            }
            ack(command)
            // The Team panel names the change it answers, as the Mac's does.
            if let value = panels(chat)["team"] {
                emit(["event": "control", "chat": chat, "panel": "team", "value": value, "notice": "", "request": command.requestId])
            }
            control("configuration", chat)
        case "schedule_edit", "schedule_cancel", "schedule_send":
            let id = arguments["scheduled"]?.text ?? ""
            guard let index = banked[chat]?.firstIndex(where: { $0["id"] as? String == id }) else {
                ack(command, error: "That scheduled message has already been sent or cancelled.")
                return
            }
            let item = banked[chat]?.remove(at: index) ?? [:]
            if command.action == "schedule_edit", let due = arguments["due"]?.number {
                var moved = item
                moved["due"] = due
                moved["state"] = "scheduled"
                banked[chat]?.append(moved)
                banked[chat]?.sort { ($0["due"] as? Double ?? 0) < ($1["due"] as? Double ?? 0) }
            }
            control("scheduled", chat)
            ack(command)
            if command.action == "schedule_send" {
                append(chat, ["role": "user", "text": item["text"] as? String ?? ""])
                begin(chat)
            }
        case "inspect_git": control("changes", chat); ack(command)
        case "git_status": control("git", chat); ack(command)
        case "processes": control("processes", chat); ack(command)
        case "blackboard": control("blackboard", chat); ack(command)
        case "remote_attachment_thumbnail":
            // A stand-in screenshot: a small sky over a horizon, tinted per file.
            if let data = Self.thumbnail(arguments["attachment"]?.text ?? "") {
                ack(command, result: ["id": arguments["attachment"]?.text ?? "", "data": data.base64EncodedString(), "mime": "image/jpeg"])
            } else { ack(command, error: "No thumbnail available") }
        case "remote_options": ack(command, result: ["version": CompanionRoster.panelVersion])
        case "remote_models": ack(command, result: ["models": Fixtures.models, "nextOffset": NSNull()])
        case "configure":
            var setting = settings[chat] ?? (nil, "high", chat == Fixtures.idle ? "accept_edits" : "manual")
            if let choice = arguments["choice"]?.text, !choice.isEmpty { setting.choice = choice }
            if let effort = arguments["effort"] { setting.effort = effort.text }
            if let mode = arguments["approvalMode"]?.text, !mode.isEmpty { setting.mode = mode }
            settings[chat] = setting
            ack(command)
        case "remote_history":
            emit(["event": "history", "chat": chat, "before": arguments["before"]?.text ?? "", "entries": Fixtures.older(chat), "hasMore": false])
            ack(command)
        case "remote_upload_begin": ack(command, result: ["offset": 0])
        case "remote_upload_chunk":
            let data = Data(base64Encoded: arguments["data"]?.text ?? "") ?? Data()
            ack(command, result: ["offset": (arguments["offset"]?.int ?? 0) + data.count])
        case "remote_send":
            ack(command)
            append(chat, ["role": "user", "text": arguments["text"]?.text ?? "",
                          "attachments": (arguments["uploads"]?.rows ?? []).enumerated().map { ["id": $1.text, "name": "Attachment \($0 + 1)", "kind": "file", "size": 0] }])
            begin(chat)
        case "remote_create": ack(command, error: "The demo host has no workspaces to create a chat in.")
        default: ack(command)
        }
    }

    /// A JPEG thumbnail for the demo's Blackboard images.
    static func thumbnail(_ id: String) -> Data? {
        let hues: [String: CGFloat] = ["shot1": 0.58, "shot2": 0.08, "shot3": 0.52, "file": 0.62]
        guard let hue = hues[id],
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 184, pixelsHigh: 108, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let sky = NSGradient(starting: NSColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1),
                             ending: NSColor(hue: hue, saturation: 0.75, brightness: 0.45, alpha: 1))
        sky?.draw(in: NSRect(x: 0, y: 0, width: 184, height: 108), angle: 90)
        NSColor(hue: hue + 0.1, saturation: 0.5, brightness: 0.3, alpha: 1).setFill()
        let land = NSBezierPath()
        land.move(to: NSPoint(x: 0, y: 0)); land.line(to: NSPoint(x: 0, y: 34))
        land.curve(to: NSPoint(x: 184, y: 40), controlPoint1: NSPoint(x: 60, y: 58), controlPoint2: NSPoint(x: 120, y: 22))
        land.line(to: NSPoint(x: 184, y: 0)); land.close(); land.fill()
        NSColor.white.withAlphaComponent(0.85).setFill()
        NSBezierPath(ovalIn: NSRect(x: 128, y: 66, width: 22, height: 22)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    // MARK: Tasks

    private var teamRows: [[String: Any]] {
        get { board["teams"] as? [[String: Any]] ?? [] }
        set { board["teams"] = newValue }
    }
    private var inboxRows: [[String: Any]] {
        get { board["inbox"] as? [[String: Any]] ?? [] }
        set { board["inbox"] = newValue }
    }

    private func sendBoard() {
        cursor += 1
        onMessage?(["method": "session.delta", "params": ["cursor": cursor, "event": ["event": "control", "chat": NSNull(), "panel": "tasks",
                                                                                     "value": board, "notice": ""]]])
    }

    /// A chat's Team task board: the board's rows for a Team on it.
    private func teamTasks(_ chat: String) -> Any {
        guard let team = teamRows.first(where: { $0["chat"] as? String == chat }) else { return NSNull() }
        return ["version": 1, "enabled": true, "onBoard": true, "held": team["held"] ?? 0, "counts": [String: Any](),
                "members": team["members"] ?? [Any](), "tasks": team["tasks"] ?? [Any]()]
    }

    private func newID() -> String { counter += 1; return String(format: "%032x", counter) }

    /// Changes one Team's task rows; the refusal, or nil.
    private func editTasks(_ chat: String, _ change: (inout [[String: Any]], [[String: Any]]) -> String?) -> String? {
        guard let index = teamRows.firstIndex(where: { $0["chat"] as? String == chat }) else { return "Choose a Team on the board." }
        var rows = teamRows
        var tasks = rows[index]["tasks"] as? [[String: Any]] ?? []
        if let refusal = change(&tasks, rows[index]["members"] as? [[String: Any]] ?? []) { return refusal }
        rows[index]["tasks"] = tasks
        rows[index]["updated"] = Date().timeIntervalSince1970
        teamRows = rows
        return nil
    }

    private func teamTaskUser(_ chat: String, _ arguments: [String: RemoteValue]) -> String? {
        editTasks(chat) { tasks, members in
            if let title = arguments["title"]?.text, arguments["task"] == nil {
                tasks.append(["id": newID(), "title": title, "owner": "", "ownerName": "", "status": "pending", "source": "user",
                              "delivery": NSNull(), "detail": "", "references": [Any](), "updated": Date().timeIntervalSince1970])
                return nil
            }
            guard let index = tasks.firstIndex(where: { $0["id"] as? String == arguments["task"]?.text }) else { return "That task is no longer on this Team." }
            guard (tasks[index]["owner"] as? String ?? "") == arguments["expectedOwner"]?.text ?? "" else { return "Someone else moved that task first." }
            if let owner = arguments["owner"]?.text {
                tasks[index]["owner"] = owner
                tasks[index]["ownerName"] = members.first { $0["id"] as? String == owner }?["name"] as? String ?? ""
            }
            if let state = arguments["status"]?.text { tasks[index]["status"] = state }
            if arguments["pin"] != nil { tasks[index]["pins"] = (tasks[index]["pins"] as? Int ?? 0) + 1 }
            return nil
        }
    }

    /// The board's actions; false for any other control.
    private func tasksAction(_ command: RemoteCommand, _ arguments: [String: RemoteValue]) -> Bool {
        let now = Date().timeIntervalSince1970
        var refusal: String?
        var result: [String: Any] = [:]
        switch command.action {
        case "remote_tasks": result = ["version": 1]
        case "task_upload_begin": result = ["offset": 0]
        case "task_upload_chunk":
            let data = Data(base64Encoded: arguments["data"]?.text ?? "") ?? Data()
            result = ["offset": (arguments["offset"]?.int ?? 0) + data.count]
        case "task_upload_finish", "task_upload_drop": break
        case "task_create":
            let id = newID()
            let references: [[String: Any]] = (arguments["uploads"]?.rows ?? []).enumerated().map { ["id": $1.text, "kind": "image", "name": "Screenshot \($0 + 1)"] }
                + (arguments["links"]?.rows ?? []).map { ["id": newID(), "kind": "link", "name": $0["name"].text, "url": $0["url"].text] }
            let path = arguments["workspace"]?.text ?? ""
            var row: [String: Any] = ["id": id, "title": arguments["title"]?.text ?? "", "detail": arguments["detail"]?.text ?? "",
                                      "references": references, "updated": now]
            if let team = arguments["team"]?.text, !team.isEmpty {
                let owner = arguments["owner"]?.text ?? ""
                refusal = editTasks(team) { tasks, members in
                    row["owner"] = owner
                    row["ownerName"] = members.first { $0["id"] as? String == owner }?["name"] as? String ?? ""
                    row["status"] = "pending"; row["source"] = "user"; row["delivery"] = "held"
                    tasks.append(row)
                    return nil
                }
            } else {
                row["workspace"] = path.isEmpty ? NSNull() : ["path": path, "name": (path as NSString).lastPathComponent]
                inboxRows.insert(row, at: 0)
            }
            result = ["task": id]
        case "task_update" where !(arguments["team"]?.text ?? "").isEmpty:
            refusal = editTasks(arguments["team"]?.text ?? "") { tasks, _ in
                guard let index = tasks.firstIndex(where: { $0["id"] as? String == arguments["task"]?.text }),
                      tasks[index]["delivery"] as? String == "held" else { return "That task has already gone to the Team." }
                if let title = arguments["title"]?.text { tasks[index]["title"] = title }
                if let detail = arguments["detail"]?.text { tasks[index]["detail"] = detail }
                tasks[index]["updated"] = now
                return nil
            }
        case "task_update":
            if let index = inboxRows.firstIndex(where: { $0["id"] as? String == arguments["task"]?.text }) {
                var rows = inboxRows
                rows[index]["title"] = arguments["title"]?.text ?? ""
                rows[index]["detail"] = arguments["detail"]?.text ?? ""
                rows[index]["updated"] = now
                inboxRows = rows
            } else { refusal = "This task is no longer in the Inbox." }
        case "task_give":
            if let index = inboxRows.firstIndex(where: { $0["id"] as? String == arguments["task"]?.text }) {
                var row = inboxRows[index]
                let owner = arguments["owner"]?.text ?? ""
                refusal = editTasks(arguments["team"]?.text ?? "") { tasks, members in
                    row["owner"] = owner
                    row["ownerName"] = members.first { $0["id"] as? String == owner }?["name"] as? String ?? ""
                    row["status"] = "pending"; row["source"] = "user"; row["delivery"] = "held"; row["updated"] = now
                    row.removeValue(forKey: "workspace")
                    tasks.append(row)
                    return nil
                }
                if refusal == nil { inboxRows.remove(at: index) }
            } else { refusal = "This task is no longer in the Inbox." }
        case "task_take_back":
            var taken: [String: Any]?
            refusal = editTasks(arguments["team"]?.text ?? "") { tasks, _ in
                guard let index = tasks.firstIndex(where: { $0["id"] as? String == arguments["task"]?.text }),
                      tasks[index]["delivery"] as? String == "held" else { return "That task has already gone to the Team." }
                taken = tasks.remove(at: index)
                return nil
            }
            if var row = taken {
                row["workspace"] = ["path": Fixtures.workspace, "name": "BF2-Rework"]
                row["updated"] = now
                inboxRows.insert(row, at: 0)
            }
        case "task_delete":
            if let team = arguments["team"]?.text, !team.isEmpty {
                refusal = editTasks(team) { tasks, _ in tasks.removeAll { $0["id"] as? String == arguments["task"]?.text }; return nil }
            } else {
                inboxRows.removeAll { $0["id"] as? String == arguments["task"]?.text }
            }
        case "task_assign":
            refusal = teamTaskUser(arguments["team"]?.text ?? "", arguments)
        case "board_limit":
            board["limit"] = arguments["limit"].flatMap { $0 == .null ? nil : $0.int } ?? NSNull()
        case "board_approve":
            var rows = teamRows
            if let index = rows.firstIndex(where: { $0["chat"] as? String == arguments["team"]?.text }), rows[index]["approval"] is [String: Any] {
                rows[index]["approval"] = NSNull()
                rows[index]["state"] = "working"
                teamRows = rows
                result = ["allow": arguments["allow"]?.flag ?? false]
            } else { refusal = "That approval was already answered." }
        case "team_create":
            let chat = newID()
            let members: [[String: Any]] = (arguments["members"]?.rows ?? []).enumerated().map { index, row in
                let model = Fixtures.models.first { $0["id"] as? String == row["choice"].text }
                return ["id": "n\(index + 1)", "name": row["name"].text, "choice": row["choice"].text,
                        "rank": ChatPanelRank(row["rank"].text).rawValue, "effort": row["effort"].text, "speed": row["speed"].text,
                        "responsibility": row["responsibility"].text, "route": model?["route"] as? String ?? "", "status": "", "failure": ""]
            }
            teams[chat] = ["enabled": true, "status": "ready", "members": members,
                           "execution": arguments["execution"].map(json) ?? [String: Any]()]
            let folders: [[String: Any]] = (arguments["folders"]?.rows ?? []).map { ["path": $0.text, "name": ($0.text as NSString).lastPathComponent] }
            teamRows.append(["chat": chat, "title": arguments["name"]?.text ?? "", "state": "idle", "waitReason": "", "failure": "",
                             "approvalMode": arguments["approvalMode"]?.text ?? "manual", "mode": arguments["execution"]?["mode"].text ?? "task",
                             "enabled": true, "busy": false, "held": 0,
                             "folders": folders, "members": members, "approval": NSNull(), "counts": [String: Any](), "tasks": [Any](), "updated": now])
            result = ["chat": chat]
        case "task_send_now":
            refusal = editTasks(arguments["team"]?.text ?? "") { tasks, _ in
                for index in tasks.indices where tasks[index]["delivery"] as? String == "held" { tasks[index]["delivery"] = "sent" }
                return nil
            }
        case "board_remove":
            teamRows.removeAll { $0["chat"] as? String == arguments["team"]?.text }
        case "board_add":
            let chat = arguments["team"]?.text ?? ""
            if !teamRows.contains(where: { $0["chat"] as? String == chat }), let row = chats().first(where: { $0["id"] as? String == chat }) {
                let route = row["route"] as? String ?? ""
                teamRows.append(["chat": chat, "title": row["title"] ?? "", "state": "idle", "waitReason": "", "failure": "",
                                 "approvalMode": row["approvalMode"] ?? "manual", "mode": "task", "enabled": true, "busy": false, "held": 0,
                                 "folders": [["path": row["workspace"] ?? "", "name": ((row["workspace"] as? String ?? "") as NSString).lastPathComponent]],
                                 "members": [["id": "b1", "name": row["modelLabel"] ?? "", "choice": route + "|", "route": route, "status": "", "failure": ""]],
                                 "approval": NSNull(), "counts": [String: Any](), "tasks": [Any](), "updated": now])
            }
        case "remote_tasks_archive": result = ["rows": Fixtures.archive()]
        default: return false
        }
        ack(command, result: result, error: refusal)
        let action = command.action ?? ""
        if !action.hasPrefix("task_upload") { sendBoard() }
        if action != "remote_tasks", !action.hasPrefix("task_upload") { control("teamTasks", selected) }
        return true
    }

    private func append(_ chat: String, _ row: [String: Any]) {
        counter += 1
        var entry = row
        entry["id"] = "demo-\(counter)"
        entry["route"] = "codex/gpt-6.1-sol"
        entry["time"] = Date().timeIntervalSince1970
        entries[chat, default: []].append(entry)
        emit(["event": "entry", "chat": chat, "entry": entry])
    }

    private func setBusy(_ chat: String, _ value: Bool) {
        if value { busy.insert(chat) } else { busy.remove(chat) }
        emit(["event": "state", "chat": chat, "busy": value, "interrupting": false, "status": value ? "Running" : "Ready"])
        control("configuration", chat)
        control("activity", chat)
        emit(["event": "chats", "chats": chats()])
    }

    /// Streams the canned reply at about twenty deltas a second.
    private func begin(_ chat: String) {
        counter += 1
        stream = (chat, "demo-\(counter)", Array(Fixtures.streamed), 0)
        // The grep that was "running" when the demo opened is over.
        if let index = entries[chat]?.lastIndex(where: { $0["detail"] as? String == "Running…" }) {
            entries[chat]?[index]["detail"] = "12:    sun = level.sun_direction"
            if let row = entries[chat]?[index] { emit(["event": "entry", "chat": chat, "entry": row]) }
        }
        setBusy(chat, true)
        tick()
    }

    private func tick() {
        guard var current = stream else { return }
        guard current.sent < current.text.count else { finish(current.chat, stopped: false); return }
        let end = min(current.text.count, current.sent + 9)
        let piece = String(current.text[current.sent..<end])
        emit(["event": "delta", "chat": current.chat, "id": current.id, "text": piece,
              "offset": String(current.text[..<current.sent]).unicodeScalars.count])
        current.sent = end
        stream = current
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.tick() }
    }

    private func finish(_ chat: String, stopped: Bool) {
        if let current = stream, current.chat == chat {
            let text = String(current.text[..<current.sent])
            let entry: [String: Any] = ["id": current.id, "role": "assistant", "text": text, "route": "codex/gpt-6.1-sol", "time": Date().timeIntervalSince1970]
            entries[chat, default: []].append(entry)
            emit(["event": "entry", "chat": chat, "entry": entry])
            stream = nil
        }
        if stopped, let index = entries[chat]?.lastIndex(where: { $0["detail"] as? String == "Running…" }) {
            entries[chat]?[index]["detail"] = "Stopped."
            if let row = entries[chat]?[index] { emit(["event": "entry", "chat": chat, "entry": row]) }
        }
        setBusy(chat, false)
    }
}
