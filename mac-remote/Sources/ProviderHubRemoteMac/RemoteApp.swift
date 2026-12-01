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
enum Snapshot {
    static let usage = """
        usage: --snapshot <out.png> [--scenario chat|team|approval|pairing|connecting|welcome|connection|new-chat]
               [--appearance dark|light] [--size 1120x720] [--pane changes|team|todos|blackboard|side|processes|browser]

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
        let pane = value("--pane").flatMap(InspectorPane.init(rawValue:))
        guard ["chat", "team", "approval", "pairing", "connecting", "welcome"].contains(scenario) || sheets[scenario] != nil,
              value("--pane") == nil || pane != nil else {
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

        let suite = "com.mistralbridge.providerhub.remote.snapshot"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let preferences = UserDefaults(suiteName: suite) ?? .standard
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
        default: model.load(Fixtures.session(sheets[scenario] == nil ? scenario : "chat"))
        }
        let controller = MainWindowController(model: model, preferences: preferences, size: size, fixed: true)
        if let pane { controller.show(pane) }
        guard let window = controller.window else { return 1 }
        window.appearance = app.appearance
        // Far off any screen: nothing appears, and the window still lays out and draws.
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        if let sheet = sheets[scenario] { controller.perform(sheet, with: nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        guard let frame = (window.attachedSheet ?? window).contentView?.superview else { return 1 }
        frame.layoutSubtreeIfNeeded()
        frame.displayIfNeeded()
        guard let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return 1 }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch {
            FileHandle.standardError.write(Data("could not write \(path): \(error.localizedDescription)\n".utf8))
            return 1
        }
        print("wrote \(path) (\(bitmap.pixelsWide) x \(bitmap.pixelsHigh))")
        return 0
    }
}
