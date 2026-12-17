import AppKit
import ProviderHubRemoteCore
import SystemConfiguration

/// The app's entry point. With no arguments it runs the app. The three other
/// modes are how it is checked without a host or the old Mac it is built for:
///
///     --demo                   the app, filled from fixtures, with no network
///     --snapshot <out.png>     draw one window off screen and write it
///     --selftest               stream into the fixture transcript and time it
public enum RemoteApp {
    public static func main() -> Never {
        let arguments = CommandLine.arguments
        if arguments.contains("--selftest") { exit(SelfTest.run()) }
        if let index = arguments.firstIndex(of: "--snapshot") { exit(Snapshot.run(Array(arguments[(index + 1)...]))) }

        let app = NSApplication.shared
        let delegate: AppDelegate
        if arguments.contains("--demo") {
            // Its own preferences, so trying the demo never touches a real pairing.
            let preferences = UserDefaults(suiteName: "com.mistralbridge.providerhub.remote.demo") ?? .standard
            let host = DemoHost()
            let model = RemoteModel(transport: host, preferences: preferences)
            model.load([])
            host.snapshot()
            delegate = AppDelegate(model: model, preferences: preferences)
        } else {
            // The name in Sharing settings is what the Mac's Devices list shows.
            let name = SCDynamicStoreCopyComputerName(nil, nil) as String?
            delegate = AppDelegate(model: RemoteModel(deviceName: name), preferences: .standard)
        }
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
        exit(0)
    }
}

/// `--snapshot <out.png> [--scenario name] [--appearance dark|light] [--size 1120x720] [--pane name]`:
/// the window as it would look, drawn off screen from the fixtures and written
/// as a PNG. The `connection` and `new-chat` scenarios draw that sheet alone.
/// The composer's set mirrors the Mac render harness's, by the same names:
/// `picker-*` draw the roster picker alone and `sched-later` and `sched-list`
/// the schedule panel alone, at their own sizes; `sched-one` and
/// `sched-three` draw the window with messages banked. `context` is a chat
/// whose Mac sends its token use, for the composer's context ring.
/// The transcript's: `rows` (an error, a notice, a running call),
/// `rows-team` (a parked member, a checkpoint), `history` (a chat far longer
/// than one page) and `history-short` (the quiet row waiting for the page before).
/// Tasks, from a Mac with Tasks and the board's edits (extension 10): `tasks` (the board),
/// `tasks-expanded` (the Kamino Team opened out), `tasks-task` (an Inbox task
/// being given to that Team), `tasks-new-team` (the New Team sheet),
/// `tasks-team-pane` (Code's Team pane with the Team's task board),
/// `tasks-archive` (finished tasks), `tasks-held` (a held task's words being
/// edited) and `tasks-truncated` (a board the Mac cut to fit).
/// `--glass off` (the default) draws the opaque surfaces; `--glass on` draws
/// the glass over a stand-in for the blurred desktop, since a window drawn off
/// screen has no desktop behind it; `--glass flat` draws the glass's own
/// layers on the solid colour a GPU without blur leaves.
/// Appearance: `settings` and `colours` draw those windows alone (`--surface`
/// picks the surface Custom Colours edits); `--hues transcript=205:0.7,bubble=12:0.6`
/// paints custom colours, `--font inter` and `--text-size 15` set the reading
/// font. Panes: `--maximized` fills the window with the first of `--panes`,
/// and `--drop left|right|top|bottom|center` previews a chat held over it.
enum Snapshot {
    static let usage = """
        usage: --snapshot <out.png> [--scenario chat|team|approval|pairing|connecting|welcome|connection|new-chat
                                                |picker-solo|picker-team|picker-panel|picker-six|picker-off|picker-error|picker-run
                                                |sched-one|sched-three|sched-later|sched-list|context
                                                |rows|rows-team|rows-panel|rows-fleet|history|history-short|fresh|start
                                                |tasks|tasks-expanded|tasks-task|tasks-new-team|tasks-team-pane
                                                |tasks-archive|tasks-held|tasks-truncated|settings|colours]
               [--appearance dark|light] [--size 1120x720] [--pane changes|team|todos|blackboard|files|side|processes|browser]
               [--glass off|on|flat] [--season winter|spring|summer|autumn] [--sky on] [--panes 2|3|4] [--maximized]
               [--drop left|right|top|bottom|center] [--hues surface=hue:intensity,...] [--surface transcript|text|composer|bubble]
               [--font system|monospaced|inter|source-serif|jetbrains-mono] [--text-size 10-32]

        """

    static func run(_ arguments: [String]) -> Int32 {
        guard let path = arguments.first, !path.hasPrefix("--") else {
            FileHandle.standardError.write(Data(usage.utf8))
            return 2
        }
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        let scenario = value("--scenario") ?? "chat"
        let sheets = ["connection": #selector(MainWindowController.showConnection(_:)), "new-chat": #selector(MainWindowController.newChat(_:))]
        // To-dos and the Blackboard are sections of the Team pane, as on the Mac.
        let section = value("--pane").flatMap(InspectorSection.init(rawValue:))
        let pane = value("--pane").flatMap(InspectorPane.init(rawValue:)) ?? section.map { _ in .team }
        let composed = Fixtures.scenario(scenario)
        let windows = ["settings", "colours"]
        let drop = value("--drop").map(dropZone)
        guard ["chat", "team", "approval", "pairing", "connecting", "welcome"].contains(scenario) || sheets[scenario] != nil || composed != nil
                || windows.contains(scenario),
              value("--pane") == nil || pane != nil, drop == nil || drop! != nil,
              value("--font").map({ font in Typography.choices.contains { $0.id == font } }) ?? true,
              value("--text-size").map({ Double($0).map { (10...32).contains($0) } ?? false }) ?? true,
              value("--surface").map({ ChatHueSurface(rawValue: $0) != nil }) ?? true else {
            FileHandle.standardError.write(Data(usage.utf8))
            return 2
        }
        var size = NSSize(width: 1120, height: 720)
        if let parts = value("--size")?.split(separator: "x").compactMap({ Double($0) }), parts.count == 2, parts[0] >= 400, parts[1] >= 300 {
            size = NSSize(width: parts[0], height: parts[1])
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(named: value("--appearance") == "light" ? .aqua : .darkAqua)
        let glass = value("--glass") ?? "off"
        guard ["off", "on", "flat"].contains(glass) else {
            FileHandle.standardError.write(Data(usage.utf8))
            return 2
        }
        Glass.render = glass == "flat" ? .flat : .backdrop
        Glass.forced = glass != "off"
        // --season winter|spring|summer|autumn draws seasonal touches; --sky on the sky.
        if let name = value("--season") {
            guard let season = ChatSeason(rawValue: name) else {
                FileHandle.standardError.write(Data(usage.utf8))
                return 2
            }
            Effects.forcedSeason = .some(season)
        } else { Effects.forcedSeason = .some(nil) }
        Effects.forcedSky = value("--sky") == "on"

        let suite = "com.mistralbridge.providerhub.remote.snapshot"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let preferences = UserDefaults(suiteName: suite) ?? .standard
        // The switches read this run's own preferences, never the app's.
        Glass.start(preferences: preferences)
        Glass.preferred = glass != "off"
        Effects.start(preferences: preferences)
        if value("--season") != nil { preferences.set(true, forKey: Effects.seasonalKey) }
        if value("--sky") == "on" { preferences.set(true, forKey: Effects.skyKey) }
        if let font = value("--font") { preferences.set(font, forKey: Typography.choiceKey) }
        if let points = value("--text-size").flatMap(Double.init) { preferences.set(points, forKey: Typography.sizeKey) }
        Typography.start(preferences: preferences)
        Hues.start(preferences: preferences)
        if let spec = value("--hues") {
            guard let hues = hues(spec) else {
                FileHandle.standardError.write(Data(usage.utf8))
                return 2
            }
            for surface in ChatHueSurface.allCases { Hues.set(hues[surface], for: surface) }
        }
        if windows.contains(scenario) { return window(scenario, surface: value("--surface"), glass: glass, to: path) }
        let model = RemoteModel(transport: NullTransport(), preferences: preferences)
        switch scenario {
        case "welcome": break
        case "pairing":
            // The LAN address answered first; the code is on both screens.
            model.stage(status: "Compare code and approve on your Mac", code: "482913", linkState: "ready", pairing: Fixtures.pairing,
                        address: "192.168.1.20", since: Date())
        case "connecting":
            // A first connection that has waited long enough to explain itself,
            // still trying every address the pairing names.
            model.stage(status: "Connecting…", code: nil, linkState: "waiting(POSIXErrorCode(rawValue: 50): Network is down)",
                        pairing: Fixtures.pairing, address: nil, since: Date().addingTimeInterval(-12))
        default: model.load(composed ?? Fixtures.session(sheets[scenario] == nil ? scenario : "chat"))
        }
        if scenario == "sched-later" { model.setDraft(Fixtures.laterDraft) }
        let controller = MainWindowController(model: model, preferences: preferences, size: size, fixed: true)
        controller.answerThumbnails(DemoHost.thumbnail)
        if let section { controller.reveal(section) } else if let pane { controller.show(pane) }
        else if scenario == "tasks-team-pane" { controller.show(.team) }
        if scenario.hasPrefix("tasks"), scenario != "tasks-team-pane" { controller.setTasksMode(true) }
        if scenario == "tasks-expanded" || scenario == "tasks-truncated" { controller.tasks.board.expand(Fixtures.kamino) }
        // --panes 2|3|4: the chat beside others, the last two below the second, each pane filled from the demo.
        if let count = value("--panes").flatMap(Int.init), (2...4).contains(count) {
            model.load([Fixtures.snapshot(model.selectedChatID ?? Fixtures.solo, busy: false, extra: ["extensionVersion": 8])])
            let others: [String] = [Fixtures.team, Fixtures.idle, Fixtures.other].filter { $0 != model.selectedChatID }
            controller.showChatPane(others[0], sideBySide: true)
            if count >= 3 { controller.showChatPane(others[1], sideBySide: false, splitting: 1) }
            if count >= 4 { controller.showChatPane(others[2], sideBySide: false, splitting: 0) }
            for (pane, chat) in zip(controller.paneModels, others) {
                pane.load([Fixtures.snapshot(chat, busy: chat == Fixtures.team, extra: ["extensionVersion": 8])])
            }
        }
        if arguments.contains("--maximized") { controller.toggleMaximized(0) }
        if let zone = drop ?? nil { controller.previewDrop(zone) }
        if scenario == "tasks-archive" { controller.tasks.board.showArchive(Fixtures.archiveRows()) }
        guard let window = controller.window else { return 1 }
        window.appearance = app.appearance
        // Far off any screen: nothing appears, and the window still lays out and draws.
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        if let sheet = sheets[scenario] { controller.perform(sheet, with: nil) }
        if scenario == "tasks-new-team" { controller.newTeam(nil) }
        if scenario == "tasks-task", let task = model.board?.inbox.first(where: { $0.id == Fixtures.seamTask }) {
            var draft = TaskSheet.draft(editing: task)
            draft.team = Fixtures.kamino
            controller.openTask(draft)
        }
        if scenario == "tasks-held", let team = model.board?.team(Fixtures.water), let task = team.tasks.first(where: \.isHeld) {
            controller.openTask(TaskSheet.draft(editingHeld: task, team: team.chat))
        }
        if glass == "on", let root = window.contentView { SnapshotBackdrop.add(to: root) }
        if glass == "on", let sheet = window.attachedSheet?.contentView { SnapshotBackdrop.add(to: sheet) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        // The roster picker and the schedule panel alone, in a window of their own size.
        if scenario.hasPrefix("picker-") || ["sched-later", "sched-list"].contains(scenario) {
            let content: NSViewController = scenario.hasPrefix("picker-") ? controller.roster.detachedPicker(settings: scenario == "picker-run")
                                                                          : controller.schedule.detachedPanel()
            let panel = NSWindow(contentRect: NSRect(origin: .zero, size: content.preferredContentSize), styleMask: [.borderless],
                                 backing: .buffered, defer: false)
            panel.appearance = app.appearance
            panel.contentViewController = content
            panel.setContentSize(content.preferredContentSize)
            panel.setFrameOrigin(NSPoint(x: -30000, y: -29000))
            if glass == "on", let view = panel.contentView { SnapshotBackdrop.add(to: view) }
            panel.orderFrontRegardless()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            guard let view = panel.contentView else { return 1 }
            return write(view, to: path)
        }
        guard let frame = (window.attachedSheet ?? window).contentView?.superview else {
            FileHandle.standardError.write(Data("no window to draw\n".utf8))
            return 1
        }
        return write(frame, to: path)
    }

    /// `--drop`'s zone, or nil for a name that is none.
    private static func dropZone(_ name: String) -> PaneDropZone? {
        ["left": .left, "right": .right, "top": .top, "bottom": .bottom, "center": .center][name]
    }

    /// `--hues`: "surface=hue:intensity" pairs, comma-separated; nil when one is not.
    static func hues(_ spec: String) -> ChatHues? {
        var hues = ChatHues()
        for part in spec.split(separator: ",") {
            let pair = part.split(separator: "=")
            guard pair.count == 2, let surface = ChatHueSurface(rawValue: String(pair[0])),
                  let hue = ChatHue(stored: pair[1].replacingOccurrences(of: ":", with: ",")) else { return nil }
            hues[surface] = hue
        }
        return hues.isDefault ? nil : hues
    }

    /// Settings or Custom Colours alone, in its own window.
    private static func window(_ scenario: String, surface: String?, glass: String, to path: String) -> Int32 {
        let settings = scenario == "settings" ? SettingsWindowController.make() : nil
        let colours = scenario == "colours" ? ColoursWindowController.make() : nil
        if let surface = surface.flatMap(ChatHueSurface.init(rawValue:)) { colours?.choose(surface) }
        guard let window = settings?.window ?? colours?.window else { return 1 }
        window.appearance = NSApp.appearance
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        if glass == "on", let view = window.contentView { SnapshotBackdrop.add(to: view) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        guard let frame = window.contentView?.superview else { return 1 }
        return write(frame, to: path)
    }

    /// Draws a view, laid out as it stands, into a PNG at `path`.
    private static func write(_ view: NSView, to path: String) -> Int32 {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            FileHandle.standardError.write(Data("nothing to draw: the view is \(view.bounds.size)\n".utf8))
            return 1
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch {
            FileHandle.standardError.write(Data("could not write \(path): \(error.localizedDescription)\n".utf8))
            return 1
        }
        print("wrote \(path) (\(bitmap.pixelsWide) x \(bitmap.pixelsHigh))")
        return 0
    }
}

/// A stand-in for the blurred desktop behind a glass window, for snapshots
/// only: soft colour fields as a wallpaper looks through the blur.
final class SnapshotBackdrop: NSView {
    static func add(to view: NSView) {
        let backdrop = SnapshotBackdrop(frame: view.bounds)
        backdrop.autoresizingMask = [.width, .height]
        view.addSubview(backdrop, positioned: .below, relativeTo: nil)
    }
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
            CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
        }
        let base = dark ? [color(0x16243F), color(0x3B1D47)] : [color(0xDCE8FA), color(0xF8E3EE)]
        if let gradient = CGGradient(colorsSpace: space, colors: base as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: bounds.minX, y: bounds.minY), end: CGPoint(x: bounds.maxX, y: bounds.maxY), options: [])
        }
        let blobs: [(CGFloat, CGFloat, CGFloat, UInt32)] = dark
            ? [(0.1, 0.8, 0.45, 0xFF7A2F), (0.55, 0.15, 0.5, 0x1FB5A8), (0.92, 0.55, 0.4, 0xC2185B), (0.4, 0.5, 0.3, 0x3D5AFE)]
            : [(0.1, 0.8, 0.45, 0xFFB38A), (0.55, 0.15, 0.5, 0x8FE3D8), (0.92, 0.55, 0.4, 0xF7A8C8), (0.4, 0.5, 0.3, 0xA9B8FF)]
        for (x, y, r, hex) in blobs {
            let center = CGPoint(x: bounds.width * x, y: bounds.height * y), radius = max(bounds.width, bounds.height) * r
            if let gradient = CGGradient(colorsSpace: space, colors: [color(hex, dark ? 0.8 : 0.9), color(hex, 0)] as CFArray, locations: [0, 1]) {
                context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
            }
        }
    }
}
