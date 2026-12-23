import SwiftUI

// The living sky behind the chat pane: a port of TaskWraith's
// transcript sky (AGBench src/shared/skyAstronomy.ts, renderer skyScene.ts and
// the SkyWeatherVisual layer in FxLayers.tsx) to a SwiftUI Canvas.
//
// TaskWraith keys the scene off a host weather snapshot with coordinates;
// Provider Hub Chat has no weather feed or location permission, so this uses
// TaskWraith's own coordinate-free path: a clock-shaped synthetic solar
// elevation, the real lunar phase from the date alone, and the same seeded
// procedural starfield. The layer paints behind conversations and
// the seasonal particles, and has its own "Sky effects" toggle in Appearance.
//
// All math is pure and clock-injected, so every palette and arc is testable
// against TaskWraith's computeSkyScene with fixed instants.

// MARK: - Local astronomy (port of skyAstronomy.ts)

enum ChatSkyAstronomy {
    static let deg = Double.pi / 180
    static let dayMs = 86_400_000.0

    /// Solar elevation below which the sun disc is considered set (standard
    /// 90.833° zenith: refraction + half the disc).
    static let sunsetElevationDeg = -0.833

    struct SolarPosition: Equatable, Sendable {
        /// Degrees above the horizon (refraction-corrected; negative = below).
        var elevationDeg: Double
        /// Degrees clockwise from true north.
        var azimuthDeg: Double
    }

    private static func clamp(_ value: Double, _ min: Double, _ max: Double) -> Double {
        Swift.min(max, Swift.max(min, value))
    }

    /// Declination + equation of time for the instant (NOAA spreadsheet
    /// algorithm, accurate to ~±0.2° for 1900–2100).
    private static func solarBasis(atMs: Double) -> (declinationDeg: Double, eqOfTimeMin: Double) {
        let julianDay = atMs / dayMs + 2440587.5
        let t = (julianDay - 2451545) / 36525

        let meanLong = ((280.46646 + t * (36000.76983 + t * 0.0003032)).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        let meanAnom = 357.52911 + t * (35999.05029 - 0.0001537 * t)
        let eccent = 0.016708634 - t * (0.000042037 + 0.0000001267 * t)
        let eqOfCentre =
            sin(meanAnom * deg) * (1.914602 - t * (0.004817 + 0.000014 * t)) +
            sin(2 * meanAnom * deg) * (0.019993 - 0.000101 * t) +
            sin(3 * meanAnom * deg) * 0.000289
        let trueLong = meanLong + eqOfCentre
        let omega = 125.04 - 1934.136 * t
        let apparentLong = trueLong - 0.00569 - 0.00478 * sin(omega * deg)

        let meanObliq = 23 + (26 + (21.448 - t * (46.815 + t * (0.00059 - t * 0.001813))) / 60) / 60
        let obliqCorr = meanObliq + 0.00256 * cos(omega * deg)

        let declinationDeg = asin(sin(obliqCorr * deg) * sin(apparentLong * deg)) / deg

        let varY = pow(tan((obliqCorr / 2) * deg), 2)
        let eqOfTimeMin =
            4 * (varY * sin(2 * meanLong * deg) -
                2 * eccent * sin(meanAnom * deg) +
                4 * eccent * varY * sin(meanAnom * deg) * cos(2 * meanLong * deg) -
                0.5 * varY * varY * sin(4 * meanLong * deg) -
                1.25 * eccent * eccent * sin(2 * meanAnom * deg)) / deg
        return (declinationDeg, eqOfTimeMin)
    }

    /// Atmospheric refraction correction (degrees) for an apparent elevation.
    private static func refractionDeg(_ elevationDeg: Double) -> Double {
        if elevationDeg > 85 { return 0 }
        let tanE = tan(elevationDeg * deg)
        if elevationDeg > 5 {
            return (58.1 / tanE - 0.07 / pow(tanE, 3) + 0.000086 / pow(tanE, 5)) / 3600
        }
        if elevationDeg > -0.575 {
            return (1735 + elevationDeg *
                (-518.2 + elevationDeg * (103.4 + elevationDeg * (-12.79 + elevationDeg * 0.711)))) / 3600
        }
        return -20.772 / tanE / 3600
    }

    static func solarPosition(atMs: Double, latitudeDeg: Double, longitudeDeg: Double) -> SolarPosition {
        let basis = solarBasis(atMs: atMs)
        let minutesUtc = ((atMs.truncatingRemainder(dividingBy: dayMs)) + dayMs).truncatingRemainder(dividingBy: dayMs) / 60_000
        let trueSolarMin = ((minutesUtc + basis.eqOfTimeMin + 4 * longitudeDeg).truncatingRemainder(dividingBy: 1440) + 1440).truncatingRemainder(dividingBy: 1440)
        let hourAngleDeg = trueSolarMin / 4 < 0 ? trueSolarMin / 4 + 180 : trueSolarMin / 4 - 180

        let latRad = latitudeDeg * deg
        let decRad = basis.declinationDeg * deg
        let cosZenith = clamp(
            sin(latRad) * sin(decRad) + cos(latRad) * cos(decRad) * cos(hourAngleDeg * deg), -1, 1)
        let zenithDeg = acos(cosZenith) / deg
        let rawElevation = 90 - zenithDeg

        let sinZenith = sin(zenithDeg * deg)
        var azimuthDeg = 180.0
        if sinZenith > 1e-6 {
            let cosAz = clamp(
                (sin(latRad) * cosZenith - sin(decRad)) / (cos(latRad) * sinZenith), -1, 1)
            let azFromSouth = acos(cosAz) / deg
            azimuthDeg = hourAngleDeg > 0 ? (azFromSouth + 180).truncatingRemainder(dividingBy: 360) : (540 - azFromSouth).truncatingRemainder(dividingBy: 360)
        }

        return SolarPosition(elevationDeg: rawElevation + refractionDeg(rawElevation), azimuthDeg: azimuthDeg)
    }

    /// TRUE lunar phase from Sun–Moon ecliptic elongation (Meeus ch. 22/25
    /// leading terms, good to ~0.2°): 0 new, 0.25 first quarter, 0.5 full.
    static func moonPhase(atMs: Double) -> (phase: Double, illumination: Double) {
        func norm(_ d: Double) -> Double { (d.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) }
        let t = (atMs / dayMs + 2440587.5 - 2451545) / 36525

        let meanElongation = 297.8501921 + 445267.1114034 * t
        let sunAnomaly = 357.5291092 + 35999.0502909 * t
        let moonAnomaly = 134.9633964 + 477198.8675055 * t
        let moonLatArg = 93.272095 + 483202.0175233 * t

        let moonLongitude =
            218.3164477 +
            481267.88123421 * t +
            6.288774 * sin(moonAnomaly * deg) +
            1.274027 * sin((2 * meanElongation - moonAnomaly) * deg) +
            0.658314 * sin(2 * meanElongation * deg) +
            0.213618 * sin(2 * moonAnomaly * deg) -
            0.185116 * sin(sunAnomaly * deg) -
            0.114332 * sin(2 * moonLatArg * deg)

        let sunLongitude =
            280.46646 +
            36000.76983 * t +
            1.914602 * sin(sunAnomaly * deg) +
            0.019993 * sin(2 * sunAnomaly * deg)

        let elongationDeg = norm(moonLongitude - sunLongitude)
        return (elongationDeg / 360, 0.5 * (1 - cos(elongationDeg * deg)))
    }

    /// Synthetic solar elevation when no coordinates exist: a clock-shaped
    /// curve (day ~06:30–20:00 local), exactly TaskWraith's coordinate-free
    /// fallback without the weather isDay reconciliation.
    static func syntheticElevation(hour: Double) -> Double {
        clamp(55 * sin(2 * .pi * (hour - 6.5) / 24), -28, 55)
    }
}

// MARK: - Sky scene (port of skyScene.ts, weather = null)

struct ChatSkyRGB: Equatable, Sendable {
    /// 0...255 per channel, as TaskWraith's rgb() strings.
    var r, g, b: Double

    func color(_ alpha: Double = 1) -> Color {
        Color(red: clamp01(r / 255), green: clamp01(g / 255), blue: clamp01(b / 255), opacity: alpha)
    }

    private func clamp01(_ v: Double) -> Double { Swift.min(1, Swift.max(0, v)) }
}

enum ChatSkyPhase: String, Sendable {
    case day, golden, sunrise, civil, nautical, astro, night
}

enum ChatSkyEdge: String, Sendable {
    case dawn, dusk
}

/// Everything the sky layer paints with for one instant: an
/// elevation-keyed gradient palette, sun/moon arc positions, twilight glow,
/// star density and cloud tint. Mirrors TaskWraith's SkyScene.
struct ChatSkyScene: Equatable, Sendable {
    var isSunUp: Bool
    var phase: ChatSkyPhase
    var edge: ChatSkyEdge?
    var elevationDeg: Double
    /// Gradient stops, zenith → horizon.
    var top, upper, mid, horizon: ChatSkyRGB
    /// Sun disc: container-percent position, scale, opacity and colours.
    var sunX, sunY, sunScale, sunOpacity: Double
    var sunCore, sunMid, sunEdge: ChatSkyRGB
    var sunRayOpacity: Double
    /// Warm horizon bloom that tracks the sun through twilight.
    var glowX, glowOpacity: Double
    var glowColor: ChatSkyRGB
    /// Moon: visibility, container-percent position, phase and brightness.
    var moonVisible: Bool
    var moonX, moonY, moonPhase, moonIllumination, moonBright: Double
    var starOpacity: Double
    var cloudLit, cloudShade: ChatSkyRGB
    var cloudOpacity: Double

    private static func clamp(_ v: Double, _ min: Double, _ max: Double) -> Double {
        Swift.min(max, Swift.max(min, v))
    }

    private static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }

    private static func mix(_ a: ChatSkyRGB, _ b: ChatSkyRGB, _ t: Double) -> ChatSkyRGB {
        ChatSkyRGB(r: lerp(a.r, b.r, t), g: lerp(a.g, b.g, t), b: lerp(a.b, b.b, t))
    }

    /// Elevation-keyed sky palette (shared spine for dawn and dusk).
    private static let palette: [(e: Double, top: ChatSkyRGB, upper: ChatSkyRGB, mid: ChatSkyRGB, horizon: ChatSkyRGB)] = [
        (-30, ChatSkyRGB(r: 2, g: 6, b: 19), ChatSkyRGB(r: 5, g: 11, b: 30), ChatSkyRGB(r: 10, g: 21, b: 48), ChatSkyRGB(r: 16, g: 32, b: 63)),
        (-18, ChatSkyRGB(r: 3, g: 8, b: 22), ChatSkyRGB(r: 7, g: 17, b: 41), ChatSkyRGB(r: 14, g: 27, b: 58), ChatSkyRGB(r: 24, g: 42, b: 78)),
        (-12, ChatSkyRGB(r: 7, g: 17, b: 41), ChatSkyRGB(r: 14, g: 29, b: 66), ChatSkyRGB(r: 27, g: 47, b: 92), ChatSkyRGB(r: 52, g: 68, b: 112)),
        (-6, ChatSkyRGB(r: 14, g: 28, b: 63), ChatSkyRGB(r: 30, g: 53, b: 99), ChatSkyRGB(r: 64, g: 86, b: 127), ChatSkyRGB(r: 178, g: 122, b: 94)),
        (-2, ChatSkyRGB(r: 28, g: 55, b: 102), ChatSkyRGB(r: 63, g: 93, b: 146), ChatSkyRGB(r: 157, g: 123, b: 160), ChatSkyRGB(r: 255, g: 158, b: 88)),
        (2, ChatSkyRGB(r: 42, g: 90, b: 160), ChatSkyRGB(r: 95, g: 138, b: 194), ChatSkyRGB(r: 216, g: 163, b: 127), ChatSkyRGB(r: 255, g: 195, b: 126)),
        (8, ChatSkyRGB(r: 47, g: 111, b: 194), ChatSkyRGB(r: 102, g: 160, b: 221), ChatSkyRGB(r: 169, g: 198, b: 232), ChatSkyRGB(r: 255, g: 217, b: 160)),
        (16, ChatSkyRGB(r: 46, g: 119, b: 208), ChatSkyRGB(r: 95, g: 159, b: 227), ChatSkyRGB(r: 163, g: 205, b: 242), ChatSkyRGB(r: 216, g: 236, b: 251)),
        (35, ChatSkyRGB(r: 43, g: 111, b: 211), ChatSkyRGB(r: 79, g: 151, b: 230), ChatSkyRGB(r: 147, g: 198, b: 244), ChatSkyRGB(r: 207, g: 233, b: 252)),
        (60, ChatSkyRGB(r: 34, g: 102, b: 205), ChatSkyRGB(r: 70, g: 145, b: 228), ChatSkyRGB(r: 140, g: 195, b: 245), ChatSkyRGB(r: 201, g: 231, b: 253)),
    ]

    private static func paletteAt(_ elevationDeg: Double) -> (top: ChatSkyRGB, upper: ChatSkyRGB, mid: ChatSkyRGB, horizon: ChatSkyRGB) {
        let e = clamp(elevationDeg, palette[0].e, palette[palette.count - 1].e)
        var hi = 1
        while hi < palette.count - 1 && palette[hi].e < e { hi += 1 }
        let a = palette[hi - 1]
        let b = palette[hi]
        let t = (e - a.e) / (b.e - a.e)
        return (mix(a.top, b.top, t), mix(a.upper, b.upper, t), mix(a.mid, b.mid, t), mix(a.horizon, b.horizon, t))
    }

    private static let sunColours: [(e: Double, core: ChatSkyRGB, mid: ChatSkyRGB, edge: ChatSkyRGB)] = [
        (0, ChatSkyRGB(r: 255, g: 240, b: 215), ChatSkyRGB(r: 255, g: 180, b: 100), ChatSkyRGB(r: 255, g: 120, b: 50)),
        (8, ChatSkyRGB(r: 255, g: 252, b: 240), ChatSkyRGB(r: 255, g: 224, b: 150), ChatSkyRGB(r: 255, g: 170, b: 80)),
        (25, ChatSkyRGB(r: 255, g: 255, b: 255), ChatSkyRGB(r: 255, g: 244, b: 214), ChatSkyRGB(r: 255, g: 214, b: 120)),
    ]

    private static func sunColoursAt(_ elevationDeg: Double) -> (core: ChatSkyRGB, mid: ChatSkyRGB, edge: ChatSkyRGB) {
        let e = clamp(elevationDeg, sunColours[0].e, sunColours[sunColours.count - 1].e)
        var hi = 1
        while hi < sunColours.count - 1 && sunColours[hi].e < e { hi += 1 }
        let a = sunColours[hi - 1]
        let b = sunColours[hi]
        let t = (e - a.e) / (b.e - a.e)
        return (mix(a.core, b.core, t), mix(a.mid, b.mid, t), mix(a.edge, b.edge, t))
    }

    private static let cloudTints: [ChatSkyPhase: (lit: ChatSkyRGB, shade: ChatSkyRGB)] = [
        .day: (ChatSkyRGB(r: 255, g: 255, b: 255), ChatSkyRGB(r: 214, g: 226, b: 240)),
        .golden: (ChatSkyRGB(r: 255, g: 225, b: 180), ChatSkyRGB(r: 226, g: 180, b: 168)),
        .sunrise: (ChatSkyRGB(r: 255, g: 190, b: 140), ChatSkyRGB(r: 178, g: 120, b: 152)),
        .civil: (ChatSkyRGB(r: 216, g: 150, b: 160), ChatSkyRGB(r: 110, g: 105, b: 160)),
        .nautical: (ChatSkyRGB(r: 120, g: 130, b: 175), ChatSkyRGB(r: 58, g: 66, b: 105)),
        .astro: (ChatSkyRGB(r: 92, g: 106, b: 148), ChatSkyRGB(r: 42, g: 52, b: 84)),
        .night: (ChatSkyRGB(r: 86, g: 100, b: 140), ChatSkyRGB(r: 38, g: 48, b: 78)),
    ]

    private static func phaseForElevation(_ elevationDeg: Double) -> ChatSkyPhase {
        if elevationDeg > 10 { return .day }
        if elevationDeg > 2 { return .golden }
        if elevationDeg > ChatSkyAstronomy.sunsetElevationDeg { return .sunrise }
        if elevationDeg > -6 { return .civil }
        if elevationDeg > -12 { return .nautical }
        if elevationDeg > -18 { return .astro }
        return .night
    }

    /// The scene for `date`. TaskWraith feeds a weather snapshot; Chat has
    /// none, so the condition profile is always `unknown` (implied cloud
    /// 0.2, no grey-mix or darkening) and the elevation is synthetic.
    static func compute(at date: Date, calendar: Calendar = .autoupdatingCurrent) -> ChatSkyScene {
        let nowMs = date.timeIntervalSince1970 * 1000
        let hour = Double(calendar.component(.hour, from: date)) + Double(calendar.component(.minute, from: date)) / 60
        let elevationDeg = ChatSkyAstronomy.syntheticElevation(hour: hour)
        let isSunUp = elevationDeg > ChatSkyAstronomy.sunsetElevationDeg
        let phase = phaseForElevation(elevationDeg)

        // Day/night arc fractions (coordinate-free branch of TaskWraith).
        let dayT = clamp((hour - 6.5) / 13.5, 0, 1)
        let nightT = clamp(((hour - 20 + 24).truncatingRemainder(dividingBy: 24)) / 10.5, 0, 1)

        let edge: ChatSkyEdge? =
            phase == .day || phase == .night
                ? nil
                : isSunUp
                    ? (dayT < 0.5 ? .dawn : .dusk)
                    : (nightT >= 0.5 ? .dawn : .dusk)

        // Base palette + dawn hue nudge on the warm band (dawns read cooler/pinker).
        var base = paletteAt(elevationDeg)
        if edge == .dawn && elevationDeg < 8 {
            base.horizon = mix(base.horizon, ChatSkyRGB(r: 255, g: 178, b: 158), 0.35)
            base.mid = mix(base.mid, ChatSkyRGB(r: 190, g: 150, b: 170), 0.2)
        }

        // No weather: the `unknown` profile implies 20% cloud and nothing else.
        let cloud01 = 0.2

        // Sun.
        let maxElevation = 55.0
        let elevationRatio = clamp(elevationDeg / maxElevation, 0, 1)
        let sunX = clamp(7 + 86 * dayT, 2, 98)
        let sunY = clamp(88 - 74 * elevationRatio, 12, 94)
        let sunScale = 1 + 0.22 * clamp((12 - elevationDeg) / 12, 0, 1)
        let sunOpacity = isSunUp ? clamp((elevationDeg + 2) / 3, 0, 1) : 0
        let sunColours = sunColoursAt(elevationDeg)
        let sunRayOpacity = clamp((elevationDeg - 4) / 10, 0, 1) * clamp(1 - cloud01 * 1.05, 0, 1)

        // Twilight bloom that follows the sun below the horizon.
        let glowX = isSunUp ? sunX : (edge == .dawn ? 10 : 90)
        let glowOpacity = clamp(1 - abs(elevationDeg) / 14, 0, 1) * clamp(1 - cloud01 * 0.7, 0.12, 1) * 0.9
        let glowColor = mix(
            ChatSkyRGB(r: 255, g: 148, b: 72),
            elevationDeg >= 0 ? ChatSkyRGB(r: 255, g: 208, b: 130) : ChatSkyRGB(r: 255, g: 110, b: 96),
            clamp(abs(elevationDeg) / 10, 0, 1))

        // Moon (night arc; hidden through daylight).
        let lunar = ChatSkyAstronomy.moonPhase(atMs: nowMs)
        let moonVisible = elevationDeg < -1.5
        let moonX = clamp(8 + 84 * nightT, 4, 96)
        let moonY = clamp(80 - 58 * sin(.pi * nightT), 14, 88)
        let moonBright =
            clamp((-elevationDeg - 1.5) / 6, 0, 1) *
            (0.45 + 0.55 * lunar.illumination) *
            clamp(1 - cloud01 * 0.75, 0.12, 1)

        let starOpacity = clamp((-4 - elevationDeg) / 10, 0, 1) * clamp(1 - cloud01 * 0.9, 0, 1)

        // Clouds: unknown profile's minimum band 1, tinted by phase, with
        // moonlit silvering on clear-ish nights.
        let cloudOpacity = (0.25 + 1 * 0.19) * (isSunUp ? 1 : 0.82)
        let tint = cloudTints[phase]!
        var cloudLit = tint.lit
        let cloudShade = tint.shade
        if !isSunUp && starOpacity > 0.3 {
            cloudLit = mix(cloudLit, ChatSkyRGB(r: 150, g: 170, b: 205), lunar.illumination * 0.4)
        }

        return ChatSkyScene(
            isSunUp: isSunUp, phase: phase, edge: edge, elevationDeg: elevationDeg,
            top: base.top, upper: base.upper, mid: base.mid, horizon: base.horizon,
            sunX: sunX, sunY: sunY, sunScale: sunScale, sunOpacity: sunOpacity,
            sunCore: sunColours.core, sunMid: sunColours.mid, sunEdge: sunColours.edge,
            sunRayOpacity: sunRayOpacity,
            glowX: glowX, glowOpacity: glowOpacity, glowColor: glowColor,
            moonVisible: moonVisible,
            moonX: moonX, moonY: moonY, moonPhase: lunar.phase, moonIllumination: lunar.illumination,
            moonBright: moonBright,
            starOpacity: starOpacity,
            cloudLit: cloudLit, cloudShade: cloudShade, cloudOpacity: cloudOpacity)
    }
}

// MARK: - Procedural starfield (port of createSkyStarfield / mulberry32)

struct ChatSkyStar: Equatable, Sendable {
    /// Container-percent position, px size, twinkle phase/duration, soft halo.
    var x, y, size, delaySec, durationSec: Double
    var soft: Bool
}

enum ChatSkyStarfield {
    /// mulberry32 PRNG, bit-for-bit with TaskWraith's JS version.
    static func mulberry32(_ seed: UInt32) -> () -> Double {
        func imul(_ x: Int32, _ y: Int32) -> Int32 {
            Int32(bitPattern: UInt32(bitPattern: x) &* UInt32(bitPattern: y))
        }
        func lshr(_ x: Int32, _ n: Int) -> Int32 {
            Int32(bitPattern: UInt32(bitPattern: x) >> n)
        }
        var a = seed
        return {
            a = a &+ 0x6d2b79f5
            var t = imul(Int32(bitPattern: a ^ (a >> 15)), 1 | Int32(bitPattern: a))
            t = Int32(bitPattern: UInt32(bitPattern: t) &+ UInt32(bitPattern: imul(lshr(t, 7) ^ t, 61 | t))) ^ t
            return Double(UInt32(bitPattern: t ^ lshr(t, 14))) / 4294967296.0
        }
    }

    /// The 64-star dust field, seeded so every pane matches (TaskWraith uses
    /// seed 0x5eb0; with no coordinates the catalog stars are unavailable, so
    /// the full dust field shows instead of the 32-star subset).
    static func make(seed: UInt32 = 0x5eb0, count: Int = 64) -> [ChatSkyStar] {
        let rand = mulberry32(seed)
        var stars: [ChatSkyStar] = []
        for _ in 0..<count {
            let sizeRoll = rand()
            stars.append(ChatSkyStar(
                x: 1 + rand() * 98,
                // Bias toward the top of the layer where the sky is deepest.
                y: 2 + pow(rand(), 1.35) * 90,
                size: sizeRoll < 0.62 ? 1.5 : sizeRoll < 0.92 ? 2.5 : 3.5,
                delaySec: -(rand() * 9),
                durationSec: 5 + rand() * 4.5,
                soft: rand() < 0.4))
        }
        return stars
    }
}

// MARK: - Moon glyph (port of moonShadowPath, lit side)

enum ChatSkyMoon {
    /// The lit portion of the disc as a Path in a 96×96 box (disc r=44 at
    /// 48,48). `phase`: 0 new → 0.5 full → 1 new; waxing lights the right
    /// limb, the northern-hemisphere view. nil at new moon, a full circle
    /// at full moon.
    static func litPath(phase: Double) -> Path? {
        let p = ((phase.truncatingRemainder(dividingBy: 1)) + 1).truncatingRemainder(dividingBy: 1)
        let illuminated = 0.5 * (1 - cos(2 * .pi * p))
        if illuminated < 0.015 { return nil }

        let r: CGFloat = 44
        let cx: CGFloat = 48
        let topY: CGFloat = 4
        let bottomY: CGFloat = 92
        if illuminated > 0.985 {
            return Path(ellipseIn: CGRect(x: cx - r, y: cx - r, width: 2 * r, height: 2 * r))
        }

        let terminatorRx = abs(r * cos(2 * .pi * p))
        let waxing = p < 0.5
        let litOnRight = waxing
        let gibbous = illuminated > 0.5
        // The terminator bulges into the shadow side when gibbous (thin
        // shadow), into the lit side when crescent (fat shadow).
        let litSign: CGFloat = litOnRight ? 1 : -1
        let bulgeSign: CGFloat = gibbous ? -litSign : litSign

        var path = Path()
        path.move(to: CGPoint(x: cx, y: topY))
        // Outer limb along the lit side, top → bottom. SwiftUI's clockwise
        // flag is math-sense (y-up), so the right-side sweep is clockwise: false.
        path.addArc(center: CGPoint(x: cx, y: cx), radius: r,
                    startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: !litOnRight)
        // Terminator back to the top; a half-ellipse arc approximated by one
        // cubic with control offset 4/3·rx.
        let k = 4.0 / 3.0 * terminatorRx * bulgeSign
        path.addCurve(to: CGPoint(x: cx, y: topY),
                      control1: CGPoint(x: cx + k, y: bottomY),
                      control2: CGPoint(x: cx + k, y: topY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Sky effects preference

/// The living sky has its own switch in Settings → Appearance, apart from
/// Seasonal touches: one is weather and holidays, the other the time of day.
enum ChatSkySettings {
    /// No dots: @AppStorage observes UserDefaults by key path.
    static let enabledKey = "chatSkyEffects"
    static let defaultEnabled = false

    /// The sky used to ride on Seasonal touches. The first launch that knows
    /// the separate key carries that choice over, so nobody's sky vanishes
    /// or turns up uninvited after the update.
    static func migrateDefaults(_ defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: enabledKey) == nil else { return }
        defaults.set(defaults.bool(forKey: ChatSeasonal.enabledKey), forKey: enabledKey)
    }

    /// Caption for the Appearance settings toggle row.
    static func settingsSubtitle(enabled: Bool) -> String {
        enabled
            ? "Sun, moon, stars and drifting clouds follow your clock in New Thread and conversations."
            : "The sky behind chats is off."
    }
}

extension HubDaylight {
    /// Half of the hour, in minutes: the fade starts this long before the turn.
    static let halfHour = 30.0

    /// The first minute the scene's sun is up, and the first it is down.
    static let turns: (rise: Double, set: Double) = {
        let offset = asin(-ChatSkyAstronomy.sunsetElevationDeg / 55) * 24 / (2 * .pi)
        return (((6.5 - offset) * 60).rounded(.up), ((18.5 + offset) * 60).rounded(.up))
    }()

    /// Where the fade stands at `date`, or nil outside the two hours. It eases
    /// in and out, so the greys in the middle are the quickest part.
    static func reading(at date: Date, calendar: Calendar = .autoupdatingCurrent) -> Double? {
        let now = calendar.dateComponents([.hour, .minute, .second], from: date)
        let minutes = Double(now.hour ?? 0) * 60 + Double(now.minute ?? 0) + Double(now.second ?? 0) / 60
        func eased(_ turn: Double) -> Double? {
            let t = (minutes - turn + halfHour) / (2 * halfHour)
            return t > 0 && t < 1 ? t * t * (3 - 2 * t) : nil
        }
        return eased(turns.rise) ?? eased(turns.set).map { 1 - $0 }
    }
}

extension HubTheme.Appearance {
    @MainActor private static var skyTimer: Timer?

    /// Match the scene's minute-resolution clock even when no chat pane is
    /// open, and step the surfaces every few seconds through the two hours
    /// they fade in. `ticking` is the clock's own call: only a turn that the
    /// clock brings sweeps across the windows, never the user's choice.
    @MainActor static func apply(at now: Date = Date(), ticking: Bool = false) {
        let followsSky = mode == .dynamic && UserDefaults.standard.bool(forKey: ChatSkySettings.enabledKey)
        let sunIsUp = followsSky ? ChatSkyScene.compute(at: now).isSunUp : nil
        let daylight = followsSky ? HubDaylight.reading(at: now) : nil
        let name = mode.appearanceName(sunIsUp: sunIsUp)
        if NSApp.appearance?.name != name {
            let leaving = ticking ? HubDaylightSweep.capture() : []
            _ = HubDaylight.shared.set(daylight)
            NSApp.appearance = name.flatMap { NSAppearance(named: $0) }
            for sweep in leaving { sweep.run(toDay: sunIsUp == true) }
        } else if HubDaylight.shared.set(daylight) {
            repaint()
        }

        skyTimer?.invalidate()
        skyTimer = nil
        guard followsSky else { return }
        let step = daylight == nil ? 60.0 : 15.0
        let next = (floor(now.timeIntervalSinceReferenceDate / step) + 1) * step
        let timer = Timer(fire: Date(timeIntervalSinceReferenceDate: next), interval: 0, repeats: false) { _ in
            MainActor.assumeIsolated { apply(ticking: true) }
        }
        RunLoop.main.add(timer, forMode: .common)
        skyTimer = timer
    }

    /// Resolve every colour on screen again without changing the appearance.
    /// SwiftUI keeps a resolved colour until the appearance's name changes, so
    /// this steps to a sibling and back inside one transaction, laying out
    /// each hosting view between: nothing is drawn in the sibling, and no view
    /// body runs. A few times in each hour, not on every step.
    @MainActor private static func repaint() {
        let base = NSApp.appearance
        let dark = isDark
        let hosts = NSApp.windows.flatMap { window in window.contentView.map(hostingViews) ?? [] }
        func settle() { for host in hosts { host.needsLayout = true; host.layoutSubtreeIfNeeded() } }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        NSApp.appearance = NSAppearance(named: dark ? .vibrantDark : .vibrantLight)
        settle()
        NSApp.appearance = base
        settle()
        CATransaction.commit()
    }

    /// Hidden halves too: each keeps its views, and shows them again as is.
    @MainActor private static func hostingViews(_ view: NSView) -> [NSView] {
        (view is HubHostingView ? [view] : []) + view.subviews.flatMap(hostingViews)
    }
}

private protocol HubHostingView {}
extension NSHostingView: HubHostingView {}

/// The turn itself: the window as it was, wiped away left to right, the way
/// the sun crosses, behind a soft band of light. A picture, so the window
/// under it is already in its new colours and takes every click.
@MainActor final class HubDaylightSweep {
    nonisolated static let duration = 1.8
    /// The soft edge's width, as a share of the window's.
    private static let edge = 0.28

    private final class Veil: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let veil: Veil

    /// A picture of each window the user can see.
    static func capture() -> [HubDaylightSweep] {
        NSApp.windows.compactMap { window in
            guard window.isVisible, window.occlusionState.contains(.visible), let content = window.contentView,
                  let frame = content.superview, content.bounds.width > 200, content.bounds.height > 100,
                  let picture = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return nil }
            content.cacheDisplay(in: content.bounds, to: picture)
            guard let image = picture.cgImage else { return nil }
            return HubDaylightSweep(image, over: content, in: frame)
        }
    }

    private init(_ image: CGImage, over content: NSView, in frame: NSView) {
        veil = Veil(frame: content.frame)
        veil.wantsLayer = true
        veil.autoresizingMask = [.width, .height]
        veil.setAccessibilityElement(false)
        let picture = CALayer()
        picture.frame = veil.bounds
        picture.contents = image
        veil.layer?.addSublayer(picture)
        veil.layer?.masksToBounds = true
        frame.addSubview(veil, positioned: .above, relativeTo: content)
    }

    func run(toDay: Bool) {
        guard let layer = veil.layer, let picture = layer.sublayers?.first else { return }
        let size = veil.bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [veil] in MainActor.assumeIsolated { veil.removeFromSuperview() } }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            picture.opacity = 0
            picture.add(Self.move("opacity", from: 1, to: 0, over: 0.6), forKey: "turn")
        } else {
            // Clear on the left, whole on the right; it starts just off the
            // left edge and ends just off the right one.
            let width = size.width * Self.edge
            let mask = CAGradientLayer()
            mask.startPoint = CGPoint(x: 0, y: 0.5); mask.endPoint = CGPoint(x: 1, y: 0.5)
            mask.colors = [0, 0, 1, 1].map { CGColor(gray: 0, alpha: $0) }
            let span = size.width * 2 + width
            mask.locations = [0, NSNumber(value: size.width / span), NSNumber(value: (size.width + width) / span), 1]
            mask.frame = CGRect(x: 0, y: 0, width: span, height: size.height)
            picture.mask = mask
            let start = span / 2 - size.width - width, end = span / 2
            mask.position.x = end
            mask.add(Self.move("position.x", from: start, to: end), forKey: "turn")

            // Sunlight at dawn, moonlight at dusk, brightest on the edge.
            let light = toDay ? NSColor(srgbRed: 1, green: 0.86, blue: 0.62, alpha: 1) : NSColor(srgbRed: 0.72, green: 0.82, blue: 1, alpha: 1)
            let shimmer = CAGradientLayer()
            shimmer.startPoint = mask.startPoint; shimmer.endPoint = mask.endPoint
            shimmer.colors = [0, 0.12, 0.42, 0.12, 0].map { light.withAlphaComponent($0).cgColor }
            shimmer.locations = [0, 0.3, 0.5, 0.7, 1]
            shimmer.frame = CGRect(x: 0, y: 0, width: width * 1.5, height: size.height)
            layer.addSublayer(shimmer)
            shimmer.position.x = size.width + width
            shimmer.add(Self.move("position.x", from: -width / 2, to: size.width + width / 2), forKey: "turn")
        }
        CATransaction.commit()
    }

    private static func move(_ key: String, from: CGFloat, to: CGFloat, over seconds: Double = duration) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from; animation.toValue = to
        animation.duration = seconds
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return animation
    }
}

private struct ChatSkyEnabledKey: EnvironmentKey { static let defaultValue = ChatSkySettings.defaultEnabled }

extension EnvironmentValues {
    /// Injected beside `chatSeasonal` by `.chatSeasonal()`, so every split
    /// pane follows the Sky effects switch live.
    var chatSkyEnabled: Bool {
        get { self[ChatSkyEnabledKey.self] }
        set { self[ChatSkyEnabledKey.self] = newValue }
    }
}

// MARK: - Sky backdrop

/// A fading sky above the pane surface. With Reduce Motion the light still
/// follows the clock, while clouds, stars and rays hold still.
struct ChatSkyBackdrop: View {
    @Environment(\.chatSkyEnabled) private var skyEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatAnimationsActive) private var animationsActive

    var body: some View {
        if skyEnabled {
            Group {
                if reduceMotion && animationsActive {
                    TimelineView(.everyMinute) { frame in
                        sky(at: frame.date, elapsed: 0)
                    }
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !animationsActive)) { frame in
                        sky(at: frame.date, elapsed: reduceMotion ? 0 : frame.date.timeIntervalSinceReferenceDate)
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
        }
    }

    private func sky(at date: Date, elapsed: Double) -> some View {
        Canvas { context, size in
            guard size.width > 40, size.height > 40 else { return }
            ChatSkyPainter.paint(&context, size: size, scene: ChatSkyScene.compute(at: date), elapsed: elapsed)
        }
    }
}

// MARK: - Painter

/// Draws one frame of the sky. Pure: the scene and the animation clock come
/// in, so offscreen renders can pin any instant.
///
/// Every soft shape fades to exactly zero through many sampled stops (a
/// gaussian, or a bloom with a bright knee and a long tail), so no halo ever
/// shows a rim. Star and moon light add with `.plusLighter` the way light
/// does; sun and horizon light use `.screen`, which brightens without
/// clipping, so a warm glow over a warm sky stays warm instead of saturating
/// to olive. Solid bodies (sun and moon discs, clouds) paint normally with
/// crisp anti-aliased limbs.
enum ChatSkyPainter {
    /// The dust field is seeded, so every pane draws the same sky.
    static let dust = ChatSkyStarfield.make()

    /// Per-star colour temperature, from its own seed so the TaskWraith dust
    /// positions stay bit-for-bit: mostly white, some warm, some blue.
    static let starTints: [ChatSkyRGB] = {
        let rand = ChatSkyStarfield.mulberry32(0x5eb1)
        return dust.map { _ in
            let roll = rand()
            if roll < 0.22 { return ChatSkyRGB(r: 255, g: 228, b: 196) }
            if roll < 0.50 { return ChatSkyRGB(r: 202, g: 220, b: 255) }
            return ChatSkyRGB(r: 240, g: 246, b: 255)
        }
    }()

    /// One soft puff of a cloud, in the cloud's own box: x as a fraction of
    /// its width, y and radius as fractions of its height.
    struct Puff { var x, y, r: Double }

    /// The five drifting clouds, as fractions of the sky layer (TaskWraith
    /// positions them in px of a 780×640 layer). Band 1 (the no-weather
    /// minimum) shows the first three.
    struct CloudDef {
        var topFrac, leftFrac, widthFrac, heightFrac, scaleX, duration, delay, selfAlpha: Double
        var visible: Bool
        var puffs: [Puff]
    }

    private static let cumulus: [Puff] = [
        Puff(x: 0.16, y: 0.64, r: 0.34), Puff(x: 0.31, y: 0.47, r: 0.46), Puff(x: 0.50, y: 0.36, r: 0.56),
        Puff(x: 0.68, y: 0.46, r: 0.46), Puff(x: 0.84, y: 0.62, r: 0.32), Puff(x: 0.30, y: 0.72, r: 0.34),
        Puff(x: 0.52, y: 0.70, r: 0.40), Puff(x: 0.71, y: 0.72, r: 0.32),
    ]
    private static let stratus: [Puff] = [
        Puff(x: 0.10, y: 0.62, r: 0.28), Puff(x: 0.25, y: 0.52, r: 0.38), Puff(x: 0.42, y: 0.44, r: 0.44),
        Puff(x: 0.60, y: 0.48, r: 0.40), Puff(x: 0.76, y: 0.54, r: 0.34), Puff(x: 0.91, y: 0.62, r: 0.24),
        Puff(x: 0.36, y: 0.70, r: 0.32), Puff(x: 0.64, y: 0.70, r: 0.32),
    ]
    private static let wisp: [Puff] = [
        Puff(x: 0.18, y: 0.58, r: 0.34), Puff(x: 0.38, y: 0.42, r: 0.48), Puff(x: 0.60, y: 0.46, r: 0.42),
        Puff(x: 0.80, y: 0.60, r: 0.30), Puff(x: 0.46, y: 0.70, r: 0.36),
    ]

    static let clouds: [CloudDef] = [
        CloudDef(topFrac: 48 / 640, leftFrac: -190 / 780, widthFrac: 178 / 780, heightFrac: 62 / 640, scaleX: 1, duration: 148, delay: 0, selfAlpha: 1, visible: true, puffs: cumulus),
        CloudDef(topFrac: 112 / 640, leftFrac: 0.28, widthFrac: 224 / 780, heightFrac: 72 / 640, scaleX: 1.08, duration: 176, delay: -72, selfAlpha: 0.55, visible: true, puffs: stratus),
        CloudDef(topFrac: 20 / 640, leftFrac: 1 + 210 / 780, widthFrac: 190 / 780, heightFrac: 66 / 640, scaleX: 1, duration: 164, delay: -112, selfAlpha: 0.5, visible: true, puffs: wisp),
        CloudDef(topFrac: 172 / 640, leftFrac: -230 / 780, widthFrac: 248 / 780, heightFrac: 78 / 640, scaleX: 1.18, duration: 206, delay: -38, selfAlpha: 0.42, visible: false, puffs: stratus),
        CloudDef(topFrac: 88 / 640, leftFrac: 0.82, widthFrac: 126 / 780, heightFrac: 44 / 640, scaleX: 0.92, duration: 188, delay: -140, selfAlpha: 0.46, visible: false, puffs: wisp),
    ]

    /// The sky occupies the top of the pane and fades out toward the foot.
    static func skyHeight(for size: CGSize) -> CGFloat { min(size.height * 0.80, 760) }

    /// Scene positions are percent of TaskWraith's layer, whose horizon sits
    /// at 88%. The painter lifts them so the horizon lands at ~70% of the
    /// band, above the long fade into the pane, and a setting sun stays clear.
    static let verticalScale = 0.80

    /// Where the fade into the pane starts, as a fraction of the band.
    static let fadeStart = 0.64

    static func paint(_ context: inout GraphicsContext, size: CGSize, scene: ChatSkyScene, elapsed: Double) {
        let w = size.width
        let skyH = skyHeight(for: size)
        guard w > 40, skyH > 40 else { return }
        context.opacity = 0.95

        // Paint the whole sky into one layer, then mask it: everything (sun,
        // glow, cloud) eases out together, so nothing floats over the pane.
        context.drawLayer { sky in
            drawGradient(&sky, width: w, skyH: skyH, scene: scene)
            drawGlow(&sky, width: w, skyH: skyH, scene: scene)
            if scene.starOpacity > 0.01 {
                drawStars(&sky, width: w, skyH: skyH, scene: scene, elapsed: elapsed)
            }
            if scene.moonVisible && scene.moonBright > 0.01 {
                drawMoon(&sky, width: w, skyH: skyH, scene: scene)
            }
            if scene.sunOpacity > 0.01 {
                drawSun(&sky, width: w, skyH: skyH, scene: scene, elapsed: elapsed)
            }
            drawClouds(&sky, width: w, skyH: skyH, scene: scene, elapsed: elapsed)

            sky.blendMode = .destinationIn
            sky.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .linearGradient(fadeMask, startPoint: CGPoint(x: w / 2, y: 0),
                                           endPoint: CGPoint(x: w / 2, y: skyH)))
        }
    }

    /// Opaque down to `fadeStart`, then a smootherstep (zero slope at both
    /// ends) to clear, so the sky has no visible start or end to its fade.
    static let fadeMask: Gradient = {
        var stops: [Gradient.Stop] = [.init(color: .black, location: 0), .init(color: .black, location: fadeStart)]
        for i in 1...16 {
            let t = Double(i) / 16
            let eased = t * t * t * (t * (t * 6 - 15) + 10)
            stops.append(.init(color: Color.black.opacity(1 - eased), location: fadeStart + (1 - fadeStart) * t))
        }
        return Gradient(stops: stops)
    }()

    // MARK: Falloffs

    /// A gaussian fade that reaches exactly zero at the rim (no visible edge).
    static func gaussian(_ rgb: ChatSkyRGB, _ peak: Double, sharpness k: Double = 2.4, samples: Int = 14) -> Gradient {
        let floor = exp(-k * k)
        return Gradient(stops: (0...samples).map { i in
            let t = Double(i) / Double(samples)
            let a = max(0, (exp(-pow(t * k, 2)) - floor) / (1 - floor))
            return Gradient.Stop(color: rgb.color(peak * a), location: t)
        })
    }

    /// Light bloom: a bright knee with a long 1/(1+x²) tail, windowed so it
    /// still lands on zero at the rim. Reads like light scattering in air.
    static func bloom(_ rgb: ChatSkyRGB, _ peak: Double, knee: Double = 5, samples: Int = 18) -> Gradient {
        Gradient(stops: (0...samples).map { i in
            let t = Double(i) / Double(samples)
            let window = pow(1 - t * t, 2)
            let a = (1 / (1 + pow(t * knee, 2))) * window
            return Gradient.Stop(color: rgb.color(peak * a), location: t)
        })
    }

    /// A soft-edged solid disc: flat to `inner`, then a smoothstep to zero.
    static func softDisc(_ rgb: ChatSkyRGB, _ peak: Double, inner: Double = 0.38, samples: Int = 10) -> Gradient {
        Gradient(stops: (0...samples).map { i in
            let t = Double(i) / Double(samples)
            let u = max(0, min(1, (t - inner) / (1 - inner)))
            let a = 1 - u * u * (3 - 2 * u)
            return Gradient.Stop(color: rgb.color(peak * a), location: t)
        })
    }

    /// Fills a circle (or, with `scaleY`/`angle`, a rotated ellipse) with a
    /// radial gradient centred on it.
    static func fillRadial(_ context: inout GraphicsContext, center: CGPoint, radius: CGFloat,
                           gradient: Gradient, scaleY: CGFloat = 1, angle: Double = 0) {
        guard radius > 0.2 else { return }
        var layer = context
        layer.translateBy(x: center.x, y: center.y)
        if angle != 0 { layer.rotate(by: .radians(angle)) }
        if scaleY != 1 { layer.scaleBy(x: 1, y: scaleY) }
        layer.fill(
            Path(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius)),
            with: .radialGradient(gradient, center: .zero, startRadius: 0, endRadius: radius))
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(hi, max(lo, v)) }

    private static func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let t = clamp((x - e0) / (e1 - e0), 0, 1)
        return t * t * (3 - 2 * t)
    }

    private static func mix(_ a: ChatSkyRGB, _ b: ChatSkyRGB, _ t: Double) -> ChatSkyRGB {
        ChatSkyRGB(r: a.r + (b.r - a.r) * t, g: a.g + (b.g - a.g) * t, b: a.b + (b.b - a.b) * t)
    }

    // MARK: Layers

    /// Zenith-to-horizon gradient (opaque; the layer mask does the fade).
    private static func drawGradient(_ context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) {
        let stops: [Gradient.Stop] = [
            .init(color: scene.top.color(), location: 0),
            .init(color: mix(scene.top, scene.upper, 0.55).color(), location: 0.16),
            .init(color: scene.upper.color(), location: 0.30),
            .init(color: mix(scene.upper, scene.mid, 0.5).color(), location: 0.42),
            .init(color: scene.mid.color(), location: 0.54),
            .init(color: mix(scene.mid, scene.horizon, 0.55).color(), location: 0.63),
            .init(color: scene.horizon.color(), location: 0.70),
            // Below the horizon the colour settles back toward the deeper sky
            // as the mask fades it, so no pale band hangs over the pane.
            .init(color: mix(scene.horizon, scene.mid, 0.35).color(), location: 0.84),
            .init(color: mix(scene.mid, scene.upper, 0.45).color(), location: 1),
        ]
        context.fill(
            Path(CGRect(x: 0, y: 0, width: width, height: skyH)),
            with: .linearGradient(Gradient(stops: stops),
                                  startPoint: CGPoint(x: width / 2, y: 0),
                                  endPoint: CGPoint(x: width / 2, y: skyH)))
    }

    /// Warm bloom tracking the sun along the horizon (sunrise/sunset body).
    private static func drawGlow(_ context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) {
        guard scene.glowOpacity > 0.01 else { return }
        var light = context
        light.blendMode = .screen
        let gx = width * scene.glowX / 100
        // A tight band hugging the horizon and a wide, faint wash above it.
        fillRadial(&light, center: CGPoint(x: gx, y: skyH * 0.71), radius: width * 0.42,
                   gradient: bloom(scene.glowColor, scene.glowOpacity * 0.55, knee: 2.6), scaleY: 0.30)
        fillRadial(&light, center: CGPoint(x: gx, y: skyH * 0.66), radius: width * 0.75,
                   gradient: gaussian(scene.glowColor, scene.glowOpacity * 0.26, sharpness: 2.0), scaleY: 0.48)
    }

    private static func drawStars(_ context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene, elapsed: Double) {
        var light = context
        light.blendMode = .plusLighter
        // The moon's disc, lit or not, hides the stars behind it.
        if scene.moonVisible && scene.moonBright > 0.01 {
            light.clip(to: Path(ellipseIn: moonDisc(width: width, skyH: skyH, scene: scene)), options: .inverse)
        }
        for (index, star) in dust.enumerated() {
            let frac = ((elapsed + star.delaySec) / star.durationSec).truncatingRemainder(dividingBy: 1)
            // Gentle twinkle: 0.55 → 1 → 0.55 over each star's own period.
            let v = 0.5 - 0.5 * cos(2 * .pi * frac)
            // Stars thin out into the horizon haze rather than sitting in it.
            let haze = 1 - smoothstep(0.50, 0.90, star.y / 100)
            let alpha = scene.starOpacity * (0.55 + 0.45 * v) * haze
            guard alpha > 0.015 else { continue }
            let tint = starTints[index]
            let center = CGPoint(x: width * star.x / 100, y: skyH * star.y / 100 * verticalScale)
            let core = CGFloat(star.size) * 0.42
            // Point of light: a tight gaussian with a brighter pinpoint.
            fillRadial(&light, center: center, radius: core * 2.6, gradient: gaussian(tint, alpha * 0.9, sharpness: 2.2, samples: 8))
            fillRadial(&light, center: center, radius: core * 0.9, gradient: gaussian(ChatSkyRGB(r: 255, g: 255, b: 255), alpha, sharpness: 1.6, samples: 6))
            if star.soft {
                fillRadial(&light, center: center, radius: core * 7, gradient: gaussian(tint, alpha * 0.16, samples: 8))
            }
            // The brightest few carry a faint four-point glint that breathes.
            if star.size >= 3.5 {
                let length = core * (5 + 4 * v)
                for angle in [0.0, .pi / 2] {
                    fillRadial(&light, center: center, radius: length,
                               gradient: gaussian(tint, alpha * 0.45 * v, sharpness: 2.0, samples: 8),
                               scaleY: 0.07, angle: angle)
                }
            }
        }
    }

    /// Sun on its arc: scattered daylight, bloom, slow soft rays, then a
    /// crisp limb-darkened disc that flattens a touch near the horizon.
    private static func drawSun(_ context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene, elapsed: Double) {
        let center = CGPoint(x: width * scene.sunX / 100, y: skyH * scene.sunY / 100 * verticalScale)
        let o = scene.sunOpacity
        let r = 21 * scene.sunScale
        // Refraction squashes a setting sun slightly.
        let low = clamp((5 - scene.elevationDeg) / 6, 0, 1)
        let squash = 1 - 0.09 * low
        // A low sun burns orange through more air; a high one is white-hot.
        let core = mix(scene.sunCore, scene.sunMid, 0.45 * low)
        let mid = mix(scene.sunMid, scene.sunEdge, 0.35 * low)

        var light = context
        // High sun: light adds (bright, sparkling). Low sun: screen, so the
        // warm bloom over a warm sky brightens without clipping to olive.
        light.blendMode = scene.elevationDeg < 8 ? .screen : .plusLighter
        // Sky brightening around the sun: wide, faint, no rim.
        fillRadial(&light, center: center, radius: max(width * 0.40, r * 12),
                   gradient: bloom(mid, (0.20 + 0.14 * low) * o, knee: 4.5))
        // Bloom and inner corona.
        fillRadial(&light, center: center, radius: r * 5.2, gradient: bloom(mid, (0.42 + 0.08 * low) * o, knee: 3.6 - 1.0 * low))
        fillRadial(&light, center: center, radius: r * (2.0 + 0.5 * low), gradient: gaussian(core, (0.50 + 0.32 * low) * o, sharpness: 2.1 + 0.2 * low))

        // Slow soft rays: six streaks through the disc (twelve rays), each a
        // thin gaussian ellipse that breathes in length; no hard strokes.
        if scene.sunRayOpacity > 0.04 {
            let turn = elapsed / 240 * 2 * .pi
            for k in 0..<6 {
                let phase = Double(k) * 1.7
                let long = k % 2 == 0
                let length = r * (long ? 3.9 : 2.7) * (1 + 0.12 * sin(elapsed * 0.23 + phase))
                fillRadial(&light, center: center, radius: length,
                           gradient: gaussian(scene.sunMid, 0.20 * scene.sunRayOpacity * o, sharpness: 2.0, samples: 10),
                           scaleY: long ? 0.075 : 0.055, angle: turn + Double(k) * .pi / 6)
            }
        }

        // Disc: white-hot core, limb darkening to the edge colour, crisp edge.
        let disc = CGRect(x: center.x - r, y: center.y - r * squash, width: 2 * r, height: 2 * r * squash)
        context.fill(
            Path(ellipseIn: disc),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: core.color(o), location: 0),
                    .init(color: core.color(o), location: 0.55),
                    .init(color: mix(core, mid, 0.45).color(o), location: 0.80),
                    .init(color: mix(core, mid, 0.75).color(o), location: 0.94),
                    .init(color: mix(core, mid, 0.9).color(o), location: 1),
                ]),
                center: center, startRadius: 0, endRadius: r))
        // Light bleeding over the limb: too bright to look perfectly sharp.
        fillRadial(&light, center: center, radius: r * 1.5, gradient: gaussian(core, 0.42 * o, sharpness: 1.7), scaleY: squash)
    }

    static let moonRadius: CGFloat = 20

    static func moonDisc(width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) -> CGRect {
        let center = CGPoint(x: width * scene.moonX / 100, y: skyH * scene.moonY / 100 * verticalScale)
        return CGRect(x: center.x - moonRadius, y: center.y - moonRadius, width: 2 * moonRadius, height: 2 * moonRadius)
    }

    /// Moon on its night arc: moonlit air, a disc that hides the stars behind
    /// it, faint earthshine, then the lit phase with soft maria.
    private static func drawMoon(_ context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) {
        let discRect = moonDisc(width: width, skyH: skyH, scene: scene)
        let center = CGPoint(x: discRect.midX, y: discRect.midY)
        let discR = discRect.width / 2
        let bright = scene.moonBright
        // The lit surface stays bright once the sky is dark; brightness
        // mostly drives the glow around it.
        let surface01 = min(1, bright * 1.8)
        // Glow follows how much of the disc is lit: a new moon has none.
        let lit = pow(scene.moonIllumination, 0.8)
        let glowTint = ChatSkyRGB(r: 196, g: 218, b: 255)

        var light = context
        light.blendMode = .plusLighter
        fillRadial(&light, center: center, radius: discR * 10, gradient: bloom(glowTint, 0.26 * bright * lit, knee: 4.5))
        fillRadial(&light, center: center, radius: discR * 2.3, gradient: gaussian(ChatSkyRGB(r: 226, g: 236, b: 255), 0.40 * bright * lit, sharpness: 2.2))

        // Earthshine: the dark side at a whisper.
        context.fill(Path(ellipseIn: discRect),
                     with: .radialGradient(Gradient(colors: [ChatSkyRGB(r: 150, g: 166, b: 196).color(0.08 * surface01),
                                                             ChatSkyRGB(r: 120, g: 136, b: 170).color(0.05 * surface01)]),
                                           center: center, startRadius: 0, endRadius: discR))

        guard let litShape = ChatSkyMoon.litPath(phase: scene.moonPhase) else { return }
        let scale = discR / 44
        let toLayer = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: center.x - 48 * scale, y: center.y - 48 * scale))
        let litPath = litShape.applying(toLayer)

        // Aim the radial highlight at the lit limb so the phase reads at once.
        let litOnRight = scene.moonPhase < 0.5
        let highlightX = litOnRight ? 0.66 : 0.34
        var surface = context
        surface.clip(to: litPath)
        surface.fill(
            litPath,
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: Color(red: 1, green: 1, blue: 0.99).opacity(surface01), location: 0),
                    .init(color: Color(red: 0.93, green: 0.94, blue: 0.96).opacity(surface01), location: 0.5),
                    .init(color: Color(red: 0.80, green: 0.84, blue: 0.90).opacity(surface01), location: 0.85),
                    .init(color: Color(red: 0.70, green: 0.76, blue: 0.85).opacity(surface01), location: 1),
                ]),
                center: CGPoint(x: center.x + (highlightX - 0.5) * 2 * discR, y: center.y - 0.2 * discR),
                startRadius: 0, endRadius: discR * 1.7))
        // Maria and a couple of bright craters, soft-edged, inside the lit limb.
        let maria: [(x: CGFloat, y: CGFloat, r: CGFloat, a: Double)] = [
            (36, 37, 12, 0.30), (57, 30, 8, 0.24), (55, 55, 13, 0.28), (35, 61, 7, 0.22), (67, 64, 5, 0.18), (46, 47, 6, 0.16),
        ]
        let mareTint = ChatSkyRGB(r: 92, g: 108, b: 138)
        for spot in maria {
            fillRadial(&surface,
                       center: CGPoint(x: center.x + (spot.x - 48) * scale, y: center.y + (spot.y - 48) * scale),
                       radius: spot.r * scale, gradient: softDisc(mareTint, spot.a * surface01, inner: 0.25))
        }
        var glint = surface
        glint.blendMode = .plusLighter
        for crater in [(x: CGFloat(44), y: CGFloat(76), r: CGFloat(3.2)), (x: 70, y: 44, r: 2.4)] {
            fillRadial(&glint,
                       center: CGPoint(x: center.x + (crater.x - 48) * scale, y: center.y + (crater.y - 48) * scale),
                       radius: crater.r * scale * 1.6, gradient: gaussian(ChatSkyRGB(r: 255, g: 255, b: 255), 0.28 * surface01))
        }
    }

    /// Clouds as clusters of soft puffs: lit on top, shaded underneath, so
    /// they read as volume instead of a single flat ellipse.
    private static func drawClouds(_ context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene, elapsed: Double) {
        for cloud in clouds where cloud.visible {
            let alpha = 0.85 * cloud.selfAlpha * scene.cloudOpacity
            guard alpha > 0.01 else { continue }
            // Drift -8% → 112% of the width over each cloud's duration.
            let progress = ((elapsed - cloud.delay) / cloud.duration).truncatingRemainder(dividingBy: 1)
            let boxW = width * cloud.widthFrac * cloud.scaleX
            let boxH = skyH * cloud.heightFrac
            let originX = width * (cloud.leftFrac + (-0.08 + 1.2 * progress))
            let originY = skyH * cloud.topFrac
            // A soft shaded base under the puffs keeps the underside flat.
            fillRadial(&context, center: CGPoint(x: originX + boxW * 0.5, y: originY + boxH * 0.74),
                       radius: boxW * 0.50, gradient: softDisc(scene.cloudShade, alpha * 0.34, inner: 0.3), scaleY: 0.22)
            for puff in cloud.puffs {
                let shade = clamp((puff.y - 0.34) / 0.42, 0, 1)
                let tint = mix(scene.cloudLit, scene.cloudShade, shade * 0.8)
                fillRadial(&context,
                           center: CGPoint(x: originX + boxW * puff.x, y: originY + boxH * puff.y),
                           radius: boxH * puff.r * 1.5,
                           gradient: softDisc(tint, alpha * 0.34, inner: 0.42))
            }
        }
    }
}
