import AppKit
import XCTest
@testable import ProviderHubRemoteMac
@testable import ProviderHubRemoteCore

/// The Mac's seasonal touches and living sky on the remote: the copied scene
/// maths agrees with the Mac's reference values (Source/test_chat_sky.py),
/// the switches behave, and every painter draws something.
final class EffectsTests: RemoteTestCase {
    private func ms(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Double {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        return utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!.timeIntervalSince1970 * 1000
    }
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
    private func rgb(_ c: ChatSkyRGB) -> [Int] { [Int(c.r.rounded()), Int(c.g.rounded()), Int(c.b.rounded())] }

    override func tearDown() {
        Effects.forcedSeason = nil
        Effects.forcedSky = nil
        super.tearDown()
    }

    func testTheCopiedSkyMathsMatchesTheMacsReferenceValues() {
        let summer = ChatSkyAstronomy.solarPosition(atMs: ms(2026, 6, 21, 12), latitudeDeg: 51.48, longitudeDeg: -0.13)
        XCTAssertEqual(summer.elevationDeg, 61.963, accuracy: 0.001)
        let full = ChatSkyAstronomy.moonPhase(atMs: ms(2000, 1, 21, 4, 40))
        XCTAssertEqual(full.phase, 0.5, accuracy: 0.001)

        let day = ChatSkyScene.compute(at: Date(timeIntervalSince1970: 1782043200), calendar: utc)
        XCTAssertEqual(day.phase, .day)
        XCTAssertEqual(rgb(day.top), [36, 104, 206])
        XCTAssertEqual(day.sunX, 42.037, accuracy: 0.01)

        let night = ChatSkyScene.compute(at: Date(timeIntervalSince1970: 1797813000), calendar: utc)
        XCTAssertTrue(night.moonVisible)
        XCTAssertEqual(night.moonPhase, 0.38197, accuracy: 0.0001)
        XCTAssertEqual(night.moonBright, 0.7886, accuracy: 0.001)
        XCTAssertEqual(rgb(night.cloudLit), [108, 124, 163])

        let dusk = ChatSkyScene.compute(at: Date(timeIntervalSince1970: 1782066600), calendar: utc)
        XCTAssertEqual(dusk.edge, .dusk)
        XCTAssertEqual(dusk.glowOpacity, 0.774, accuracy: 0.001)
        XCTAssertEqual(rgb(dusk.horizon), [255, 177, 107])

        XCTAssertEqual(SkyPainter.dust.count, 64, "the seeded dust field")
        XCTAssertNil(ChatSkyMoon.litPath(phase: 0), "a new moon has no lit side")
        XCTAssertNotNil(ChatSkyMoon.litPath(phase: 0.3))
        XCTAssertEqual(ChatSeasonalParticles.winter.count, 52)
    }

    func testSwitchesStartOffAndFollowTheirPreferences() {
        let preferences = defaults()
        Effects.start(preferences: preferences)
        XCTAssertNil(Effects.season, "off until turned on, as on the Mac")
        XCTAssertFalse(Effects.skyEnabled)
        XCTAssertFalse(Effects.drawsBehind)
        Effects.seasonalEnabled = true
        XCTAssertEqual(Effects.season, Effects.calendarSeason())
        Effects.choice = .autumn
        XCTAssertEqual(Effects.season, .autumn)
        XCTAssertEqual(preferences.string(forKey: "chatSeasonalTheme"), "autumn", "the Mac's own key")
        Effects.skyEnabled = true
        XCTAssertTrue(Effects.drawsBehind)
        XCTAssertEqual(Effects.calendarSeason(Date(timeIntervalSince1970: 1796126400), calendar: utc), .winter, "December")
        Effects.start(preferences: .standard)
    }

    func testEveryPainterDrawsSomething() throws {
        func picture(_ size: CGSize, _ paint: (CGContext) -> Void) -> Int {
            let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                    space: FXGradients.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            paint(context)
            let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
            return (0..<(context.bytesPerRow * Int(size.height) / 4)).filter { bytes[$0 * 4 + 3] > 0 }.count
        }
        let night = ChatSkyScene.compute(at: Date(timeIntervalSince1970: 1797813000), calendar: utc)
        XCTAssertGreaterThan(picture(CGSize(width: 400, height: 300)) { SkyPainter.paint($0, size: CGSize(width: 400, height: 300), scene: night, elapsed: 30) }, 40_000)
        for season in ChatSeason.allCases {
            let drawn = picture(CGSize(width: 400, height: 300)) { SeasonPainter.particles($0, size: CGSize(width: 400, height: 300), season: season, elapsed: 40, dark: true) }
            XCTAssertGreaterThan(drawn, 20, "\(season) particles")
            XCTAssertNotNil(SeasonPainter.frost(size: CGSize(width: 500, height: 90), season: season, dark: false, radius: 16, scale: 1), "\(season) frost")
            let cap = picture(CGSize(width: 500, height: SeasonPainter.capHeight)) {
                SeasonPainter.cap($0, width: 500, season: season, t: 3, dark: true, radius: 16)
            }
            XCTAssertGreaterThan(cap, 30, "\(season) trim")
        }
        XCTAssertGreaterThan(picture(SeasonPainter.firSize) { SeasonPainter.fir($0, dark: false) }, 600)
    }

    func testTheReadingPaneLetsTheEffectsThrough() {
        let view = CenterView()
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        Effects.forcedSeason = .some(.winter)
        XCTAssertFalse(view.transcript.textView.drawsBackground, "snow falls behind the transcript")
        XCTAssertFalse(view.composer.isOpaque)
        Effects.forcedSeason = .some(nil)
        XCTAssertTrue(view.transcript.textView.drawsBackground, "the paper is back once they are off")
    }

    /// The sky stays part of the chat's pane once its thread starts, rather
    /// than leaving with the New Thread room as the Mac's does.
    func testTheSkyStaysBehindTheThread() throws {
        Effects.forcedSky = true
        let (model, _) = make("chat")
        let controller = MainWindowController(model: model, preferences: defaults(), fixed: true)
        defer { controller.window?.close() }
        let pane = try XCTUnwrap(views(CenterView.self, in: controller.window!.contentView!).first)
        XCTAssertTrue(pane.skyPlacement.chat && pane.skyPlacement.thread && pane.skyPlacement.showing, "a chat with a thread keeps its sky")
        XCTAssertFalse(pane.transcript.textView.drawsBackground, "the transcript lets it through")

        let (fresh, _) = make("fresh")
        let room = MainWindowController(model: fresh, preferences: defaults(), fixed: true)
        defer { room.window?.close() }
        let roomPane = try XCTUnwrap(views(CenterView.self, in: room.window!.contentView!).first)
        XCTAssertTrue(roomPane.skyPlacement.chat && roomPane.skyPlacement.showing)
        XCTAssertFalse(roomPane.skyPlacement.thread, "the New Thread room keeps the sky as the Mac draws it")

        Effects.forcedSky = false
        XCTAssertFalse(pane.skyPlacement.showing, "Sky Effects off takes it away")
    }

    /// Behind a thread the sky takes only as much of the paper as keeps the
    /// text at 4.5:1 on every band of its gradient, in either appearance.
    func testTheSkyBehindAThreadKeepsItsTextReadable() {
        let night = ChatSkyScene.compute(at: Date(timeIntervalSince1970: 1797813000), calendar: utc)
        let day = ChatSkyScene.compute(at: Date(timeIntervalSince1970: 1782043200), calendar: utc)
        XCTAssertEqual(night.phase, .night)
        XCTAssertEqual(day.phase, .day)
        let darkInk = NSColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1), darkPaper = NSColor(srgbRed: 0.095, green: 0.098, blue: 0.102, alpha: 1)
        let lightInk = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.11, alpha: 1), lightPaper = NSColor(srgbRed: 0.965, green: 0.965, blue: 0.97, alpha: 1)
        let darkNight = SkyWash.alpha(night, ink: darkInk, paper: darkPaper)
        let lightNight = SkyWash.alpha(night, ink: lightInk, paper: lightPaper)
        let darkDay = SkyWash.alpha(day, ink: darkInk, paper: darkPaper)
        XCTAssertLessThanOrEqual(darkNight, 0.15, "a night sky behind Dark's light ink shows nearly as it is")
        XCTAssertGreaterThanOrEqual(lightNight, 0.5, "the same sky behind Light's dark ink becomes a wash")
        XCTAssertGreaterThan(darkDay, darkNight, "a daytime sky behind Dark's light ink takes more paper than the night's")
        for (scene, ink, paper) in [(night, darkInk, darkPaper), (night, lightInk, lightPaper), (day, darkInk, darkPaper), (day, lightInk, lightPaper)] {
            let alpha = SkyWash.alpha(scene, ink: ink, paper: paper)
            for band in [scene.top, scene.upper, scene.mid, scene.horizon] {
                let colour = NSColor(srgbRed: CGFloat(band.r / 255), green: CGFloat(band.g / 255), blue: CGFloat(band.b / 255), alpha: 1)
                let washed = ChatContrast.composite(paper.withAlphaComponent(CGFloat(alpha)), over: colour)
                XCTAssertGreaterThanOrEqual(ChatContrast.ratio(ink, washed), ChatContrast.minimum, "\(scene.phase) band \(rgb(band)) at \(alpha)")
            }
        }
    }
}

/// The Blackboard's images in the inspector, as tiles that fetch their thumbnails.
final class InspectorAttachmentTests: RemoteTestCase {
    func testBlackboardImagesAreTilesThatAskForTheirThumbnails() throws {
        let (model, _) = make("team")
        let inspector = InspectorView()
        inspector.frame = NSRect(x: 0, y: 0, width: 320, height: 1600)
        var asked: [String] = []
        inspector.onThumbnail = { id, _, done in asked.append(id); done(DemoHost.thumbnail(id)) }
        var opened: [String] = []
        inspector.onOpenAttachment = { file, _ in opened.append(file["id"].text) }
        inspector.show(.team)
        inspector.reveal(.files)
        inspector.update(model)
        inspector.layoutSubtreeIfNeeded()
        let tiles = views(AttachmentTile.self, in: inspector)
        XCTAssertEqual(tiles.count, 5, "every file is a tile, not a line of names")
        XCTAssertEqual(Set(asked), ["shot1", "shot2", "shot3"], "only images ask for a thumbnail")
        let expectation = expectation(description: "thumbnails land")
        DispatchQueue.main.async { expectation.fulfill() }
        wait(for: [expectation], timeout: 1)
        XCTAssertEqual(tiles.filter { $0.image != nil }.count, 3)
        XCTAssertTrue(tiles[0].accessibilityPerformPress())
        XCTAssertEqual(opened, ["shot1"])
        // A rebuilt pane reuses what arrived rather than asking again.
        asked.removeAll()
        inspector.update(model)
        XCTAssertTrue(asked.isEmpty)
    }
}
