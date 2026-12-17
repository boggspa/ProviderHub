import AppKit
import ProviderHubRemoteCore

/// A transport that goes nowhere, for fixtures. It keeps what it was asked
/// to send, for the tests.
final class NullTransport: RemoteTransport {
    var onMessage: (([String: Any]) -> Void)?
    var onStatus: ((String, String?) -> Void)?
    var onState: ((String) -> Void)?
    var onAddress: ((String?) -> Void)?
    var onPairing: ((String) -> Void)?
    private(set) var sent: [RemoteCommand] = []
    private(set) var snapshots = 0
    func connect(text: String) {}
    func disconnect() {}
    func snapshot() { snapshots += 1 }
    func send(_ command: RemoteCommand) { sent.append(command) }
}

/// `--selftest`: no window and no network. It checks that the bundle carries
/// what the app draws with, then streams a reply into the fixture transcript
/// through the same incremental path the window uses, checks the result is
/// exactly what a full rebuild gives, and prints what each update cost.
enum SelfTest {
    static func run() -> Int32 {
        var failures: [String] = []
        func check(_ condition: Bool, _ message: @autoclosure () -> String) { if !condition { failures.append(message()) } }

        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        print("Provider Hub Remote self-test · \(machine) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")

        // Resources: the branding catalogue and every logo it names.
        check(Branding.catalogue != .null, "provider_branding.json was not found")
        let logos = Branding.logoFiles.sorted()
        var fromCatalogue = 0
        for file in logos {
            check(ProviderMark.artwork(file) != nil, "logo missing: \(file)")
            if let name = ProviderMark.assetName(file), NSImage(named: name) != nil { fromCatalogue += 1 }
        }
        if Resources.bundled != nil {
            check(fromCatalogue == logos.count, "only \(fromCatalogue) of \(logos.count) logos are in the bundle's asset catalogue")
            print("logos: \(fromCatalogue) of \(logos.count) from the bundle's asset catalogue")
        } else {
            print("logos: \(logos.count) read from the repository (no bundle)")
        }
        let claude = Branding.presentation(route: "claude/opus").logo, codex = Branding.presentation(route: "codex/gpt-6.1-sol").logo
        check(claude["light"].text == "provider-logos/provider-logo-claude-spark.png", "Claude must use the spark artwork")
        check(codex["light"].text == "provider-logos/provider-logo-codex-cloud.png" && codex["template"].flag && codex["tint"].text == "accent",
              "Codex must use the cloud artwork as an accent-tinted template")
        for name in ["read_file", "run_shell", "search_files", "web_search", "apply_patch", "memory", "delegate", "team_status", "blackboard", "todo"] {
            check(ToolGlyph.paths[name].map { !$0.isEmpty } ?? false, "tool glyph missing: \(name)")
        }

        let defaults = UserDefaults(suiteName: "com.mistralbridge.providerhub.remote.selftest") ?? .standard
        // Exercise the Panel fixture through the same store and transport as the picker.
        let wire = NullTransport()
        let panel = RemoteModel(transport: wire, preferences: defaults)
        panel.load(Fixtures.scenario("picker-panel") ?? [])
        let roster = panel.roster
        check(roster.panelAvailable && roster.run.panel, "picker-panel did not open as a Panel")
        panel.commitRoster(.team(enabled: true, seats: roster.seats, run: roster.run)) { _, _ in }
        let sent = wire.sent.last { $0.action == "configure_team" }?.arguments
        check(sent?["execution"]?["structure"].text == "panel" && sent?["members"]?.rows.map { $0["rank"].text } == ["boss", "captain", "member"],
              "picker-panel lost its structure or ranks")

        // The transcript: a full build, then 500 streamed deltas.
        let model = RemoteModel(transport: NullTransport(), preferences: defaults)
        model.load(Fixtures.session("chat"))
        let style = TranscriptStyle(zoom: 1, width: Theme.column)
        var expansion = TranscriptExpansion()
        func keys() -> [SegmentKey] {
            model.transcript.map { TranscriptBuilder.keys($0, expansion: expansion, style: style) } ?? []
        }
        func milliseconds(_ work: () -> Void) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            work()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
        let document = TranscriptDocument()
        document.container.size = NSSize(width: style.width, height: CGFloat.greatestFiniteMagnitude)
        let full = milliseconds {
            document.rebuild(keys(), zoom: style.zoom)
            document.layout()
        }
        check(document.storage.length > 800, "the fixture transcript is unexpectedly short")
        func matchesRebuild(_ stage: String) {
            let fresh = TranscriptDocument.attributed(keys(), fonts: document.fonts).text
            guard !document.storage.isEqual(to: fresh) else { return }
            let old = document.storage.string as NSString, new = fresh.string as NSString
            var index = 0
            while index < min(old.length, new.length), old.character(at: index) == new.character(at: index) { index += 1 }
            failures.append("\(stage): incremental text differs from a full rebuild (lengths \(old.length) and \(new.length), first difference at \(index))")
        }

        let text = Array([Fixtures.reply, Fixtures.streamed, Fixtures.reply].joined(separator: "\n\n").unicodeScalars)
        let chat = Fixtures.solo
        var cursor = model.store.cursor, times: [Double] = [], edits: [Int] = [], phases = (0.0, 0.0, 0.0)
        let updates = 500
        for step in 0..<updates {
            let from = step * text.count / updates, to = (step + 1) * text.count / updates
            cursor += 1
            model.receive(["method": "session.delta", "params": ["cursor": cursor, "event": [
                "event": "delta", "chat": chat, "id": "selftest-live", "offset": from,
                "text": String(String.UnicodeScalarView(text[from..<to]))]]])
            // Opening and closing a fold mid-stream is a structural change beside the delta.
            if step == 200, let fold = document.keys.first(where: { $0.kind == .fold }) { expansion.folds[fold.id] = true }
            if step == 320 { expansion.folds.removeAll() }
            var edit: TranscriptDocument.Edit?, next: [SegmentKey] = []
            let outline = milliseconds { next = keys() }
            let replace = milliseconds { edit = document.apply(next) }
            let layout = milliseconds { document.layout() }
            phases.0 += outline; phases.1 += replace; phases.2 += layout
            times.append(outline + replace + layout)
            if let edit, step != 200, step != 320 { edits.append(edit.removed + edit.inserted) }
            if step % 100 == 99 { matchesRebuild("after \(step + 1) deltas") }
        }
        cursor += 1
        model.receive(["method": "session.delta", "params": ["cursor": cursor, "event": ["event": "entry", "chat": chat, "entry": [
            "id": "selftest-live", "role": "assistant", "route": "codex/gpt-6.1-sol",
            "text": String(String.UnicodeScalarView(text[...]))]]]])
        document.apply(keys())
        document.layout()
        matchesRebuild("after the final entry")
        check(model.store.visibleEntries.last?.text.unicodeScalars.count == text.count, "the streamed text did not arrive whole")
        // A delta should replace about what it added, not its whole entry.
        let typical = edits.sorted()[edits.count / 2]
        check(typical < 120, "a streamed delta typically replaced \(typical) characters; it should replace only the new ones")

        let rebuilt = milliseconds {
            let again = TranscriptDocument()
            again.container.size = document.container.size
            again.storage.setAttributedString(TranscriptDocument.attributed(keys(), fonts: document.fonts).text)
            again.layout()
        }
        let average = times.reduce(0, +) / Double(times.count), worst = times.max() ?? 0
        print(String(format: "transcript: %d characters in %d stretches", document.storage.length, document.keys.count))
        print(String(format: "full build with layout: %.2f ms at the start, %.2f ms at the end", full, rebuilt))
        print(String(format: "%d streamed updates: average %.3f ms, worst %.3f ms, typical edit %d characters", updates, average, worst, typical))
        print(String(format: "  of which outline %.3f ms, render and replace %.3f ms, layout %.3f ms",
                     phases.0 / Double(updates), phases.1 / Double(updates), phases.2 / Double(updates)))

        guard failures.isEmpty else {
            for failure in failures { print("FAILED: " + failure) }
            print("SELFTEST FAILED")
            return 1
        }
        print("SELFTEST OK")
        return 0
    }
}
