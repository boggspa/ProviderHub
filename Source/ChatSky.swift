import SwiftUI

// The living sky behind the New Thread room: a port of TaskWraith's
// transcript sky (AGBench src/shared/skyAstronomy.ts, renderer skyScene.ts and
// the SkyWeatherVisual layer in FxLayers.tsx) to a SwiftUI Canvas.
//
// TaskWraith keys the scene off a host weather snapshot with coordinates;
// Provider Hub Chat has no weather feed or location permission, so this uses
// TaskWraith's own coordinate-free path: a clock-shaped synthetic solar
// elevation, the real lunar phase from the date alone, and the same seeded
// procedural starfield. The layer paints only in the New Thread room, behind
// the seasonal particles, and is gated by the same "Seasonal touches" toggle.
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

// MARK: - Sky backdrop

/// The sky behind the New Thread room: gradient, twilight glow, stars, sun,
/// moon and drifting clouds, drawn on the top 70% of the pane (max 640 pt)
/// with a soft fade to transparent at the bottom, like TaskWraith's masked
/// `.sky-visual-fx` layer. Pauses automatically when Reduce Motion is active
/// or the app moves to the background, and renders nothing while the
/// seasonal-touches toggle is off.
struct ChatSkyBackdrop: View {
    @Environment(\.chatSeasonal) private var seasonal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appActive = NSApp?.isActive ?? true

    /// The dust field is seeded, so every pane draws the same sky.
    private static let dust = ChatSkyStarfield.make()

    /// The five drifting cloud blobs, as fractions of the sky layer (TaskWraith
    /// positions them in px of a 780×640 layer). Band 1 (the no-weather
    /// minimum) shows the first three.
    private struct CloudDef {
        var topFrac, leftFrac, widthFrac, heightFrac, scaleX, duration, delay, selfAlpha: Double
        var visible: Bool
    }
    private static let clouds: [CloudDef] = [
        CloudDef(topFrac: 48 / 640, leftFrac: -190 / 780, widthFrac: 178 / 780, heightFrac: 62 / 640, scaleX: 1, duration: 148, delay: 0, selfAlpha: 1, visible: true),
        CloudDef(topFrac: 112 / 640, leftFrac: 0.28, widthFrac: 224 / 780, heightFrac: 72 / 640, scaleX: 1.08, duration: 176, delay: -72, selfAlpha: 0.55, visible: true),
        CloudDef(topFrac: 20 / 640, leftFrac: 1 + 210 / 780, widthFrac: 190 / 780, heightFrac: 66 / 640, scaleX: 1, duration: 164, delay: -112, selfAlpha: 0.5, visible: true),
        CloudDef(topFrac: 172 / 640, leftFrac: -230 / 780, widthFrac: 248 / 780, heightFrac: 78 / 640, scaleX: 1.18, duration: 206, delay: -38, selfAlpha: 0.42, visible: false),
        CloudDef(topFrac: 88 / 640, leftFrac: 0.82, widthFrac: 126 / 780, heightFrac: 44 / 640, scaleX: 0.92, duration: 188, delay: -140, selfAlpha: 0.46, visible: false),
    ]

    var body: some View {
        if seasonal.enabled {
            let paused = reduceMotion || !appActive
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: paused)) { timeline in
                // Reduce Motion freezes the scene at a fixed pleasant day sky.
                let date = reduceMotion
                    ? (Calendar.autoupdatingCurrent.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date())
                    : timeline.date
                Canvas { context, size in
                    guard size.width > 40, size.height > 40 else { return }
                    draw(in: &context, size: size, at: date)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                appActive = true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                appActive = false
            }
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, at date: Date) {
        let scene = ChatSkyScene.compute(at: date)
        let w = size.width
        // The sky occupies the top of the pane and fades out toward the foot.
        let skyH = min(size.height * 0.70, 640)
        guard skyH > 40 else { return }
        let elapsed = date.timeIntervalSinceReferenceDate
        context.opacity = 0.9

        drawGradient(in: &context, width: w, skyH: skyH, scene: scene)
        drawGlow(in: &context, width: w, skyH: skyH, scene: scene)
        if scene.starOpacity > 0.01 {
            drawStars(in: &context, width: w, skyH: skyH, scene: scene, elapsed: elapsed)
        }
        if scene.sunOpacity > 0.01 {
            drawSun(in: &context, width: w, skyH: skyH, scene: scene, elapsed: elapsed)
        }
        if scene.moonVisible && scene.moonBright > 0.01 {
            drawMoon(in: &context, width: w, skyH: skyH, scene: scene)
        }
        drawClouds(in: &context, width: w, skyH: skyH, scene: scene, elapsed: elapsed)
    }

    private func drawGradient(in context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) {
        let stops: [Gradient.Stop] = [
            .init(color: scene.top.color(), location: 0),
            .init(color: scene.upper.color(), location: 0.30),
            .init(color: scene.mid.color(), location: 0.56),
            .init(color: scene.horizon.color(), location: 0.74),
            .init(color: scene.horizon.color(0.72), location: 0.84),
            .init(color: scene.horizon.color(0.38), location: 0.92),
            .init(color: scene.horizon.color(0), location: 1.0),
        ]
        context.fill(
            Path(CGRect(x: 0, y: 0, width: width, height: skyH)),
            with: .linearGradient(
                Gradient(stops: stops),
                startPoint: CGPoint(x: width / 2, y: 0),
                endPoint: CGPoint(x: width / 2, y: skyH)))
    }

    /// Warm bloom tracking the sun along the horizon (sunrise/sunset body).
    private func drawGlow(in context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) {
        guard scene.glowOpacity > 0.01 else { return }
        let gx = width * scene.glowX / 100
        for (yFrac, xScale, yScale, radiusFrac, alpha) in [
            (0.96, 0.58, 0.44, 0.5, 0.66),
            (1.02, 1.20, 0.34, 0.5, 0.34),
        ] {
            var layer = context
            layer.translateBy(x: gx, y: skyH * yFrac)
            layer.scaleBy(x: xScale, y: yScale)
            let radius = width * radiusFrac
            layer.fill(
                Path(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius)),
                with: .radialGradient(
                    Gradient(colors: [
                        scene.glowColor.color(scene.glowOpacity * alpha),
                        scene.glowColor.color(scene.glowOpacity * alpha * 0.36),
                        scene.glowColor.color(0),
                    ]),
                    center: .zero, startRadius: 0, endRadius: radius))
        }
    }

    private func drawStars(in context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene, elapsed: Double) {
        let starColor = Color(red: 239 / 255, green: 247 / 255, blue: 1)
        for star in Self.dust {
            let frac = (elapsed / star.durationSec + star.delaySec / star.durationSec).truncatingRemainder(dividingBy: 1)
            // Twinkle: 0.42 → 0.95 → 0.42 over each star's duration.
            let v = 0.5 - 0.5 * cos(2 * .pi * frac)
            let alpha = scene.starOpacity * (0.42 + 0.53 * v)
            guard alpha > 0.01 else { continue }
            let s = star.size * (0.8 + 0.65 * v)
            let center = CGPoint(x: width * star.x / 100, y: skyH * star.y / 100)
            if star.soft {
                let haloR = s * 3
                context.fill(
                    Path(ellipseIn: CGRect(x: center.x - haloR, y: center.y - haloR, width: 2 * haloR, height: 2 * haloR)),
                    with: .radialGradient(
                        Gradient(colors: [starColor.opacity(alpha * 0.5), starColor.opacity(0)]),
                        center: center, startRadius: 0, endRadius: haloR))
            }
            context.fill(
                Path(ellipseIn: CGRect(x: center.x - s / 2, y: center.y - s / 2, width: s, height: s)),
                with: .color(starColor.opacity(alpha)))
        }
    }

    /// Sun disc on its arc: halo, day rays, and the elevation-coloured disc.
    private func drawSun(in context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene, elapsed: Double) {
        let center = CGPoint(x: width * scene.sunX / 100, y: skyH * scene.sunY / 100)
        let r = 34 * scene.sunScale

        // Halo (the CSS box-shadow stack, folded into one radial gradient).
        let haloR = r * 5
        context.fill(
            Path(ellipseIn: CGRect(x: center.x - haloR, y: center.y - haloR, width: 2 * haloR, height: 2 * haloR)),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: scene.sunMid.color(scene.sunOpacity * 0.82), location: 0),
                    .init(color: scene.sunEdge.color(scene.sunOpacity * 0.58), location: 0.35),
                    .init(color: scene.sunEdge.color(scene.sunOpacity * 0.34), location: 0.67),
                    .init(color: scene.sunMid.color(scene.sunOpacity * 0.18), location: 1),
                ]),
                center: center, startRadius: r * 0.8, endRadius: haloR))

        // Slow conic rays in full daylight.
        if scene.sunRayOpacity > 0.05 {
            var rays = Path()
            let base = elapsed / 54 * 2 * .pi + 7 * .pi / 180
            for k in 0..<18 {
                let angle = base + Double(k) * (20 * .pi / 180)
                let dir = CGPoint(x: cos(angle), y: sin(angle))
                rays.move(to: CGPoint(x: center.x + dir.x * r * 1.05, y: center.y + dir.y * r * 1.05))
                rays.addLine(to: CGPoint(x: center.x + dir.x * r * 2.1, y: center.y + dir.y * r * 2.1))
            }
            context.stroke(rays, with: .color(scene.sunMid.color(scene.sunRayOpacity * 0.72 * 0.34)),
                           style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
        }

        // Disc: highlight offset toward 32%/28% like the CSS radial-gradient.
        let discCenter = CGPoint(x: center.x + (0.32 - 0.5) * 2 * r, y: center.y + (0.28 - 0.5) * 2 * r)
        context.fill(
            Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: scene.sunCore.color(scene.sunOpacity), location: 0),
                    .init(color: scene.sunCore.color(scene.sunOpacity), location: 0.13),
                    .init(color: scene.sunMid.color(scene.sunOpacity * 0.98), location: 0.26),
                    .init(color: scene.sunEdge.color(scene.sunOpacity * 0.96), location: 0.58),
                    .init(color: scene.sunEdge.color(scene.sunOpacity * 0.78), location: 0.82),
                    .init(color: scene.sunEdge.color(0), location: 0.84),
                ]),
                center: discCenter, startRadius: 0, endRadius: r * 1.2))
    }

    /// Moon on its night arc: halo, earthshine disc, then the lit phase with
    /// maria, clipped to the lit path so the dark side never silhouettes.
    private func drawMoon(in context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) {
        let center = CGPoint(x: width * scene.moonX / 100, y: skyH * scene.moonY / 100)
        let size: CGFloat = 72
        let r = size / 2
        let bright = scene.moonBright

        // Halo (the CSS drop-shadow stack).
        let haloR = r * 2.6
        context.fill(
            Path(ellipseIn: CGRect(x: center.x - haloR, y: center.y - haloR, width: 2 * haloR, height: 2 * haloR)),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: Color(red: 244 / 255, green: 250 / 255, blue: 1).opacity(bright * 0.72), location: 0),
                    .init(color: Color(red: 178 / 255, green: 220 / 255, blue: 1).opacity(bright * 0.5), location: 0.4),
                    .init(color: Color(red: 99 / 255, green: 157 / 255, blue: 1).opacity(bright * 0.3), location: 0.75),
                    .init(color: .clear, location: 1),
                ]),
                center: center, startRadius: r * 0.5, endRadius: haloR))

        let scale = size / 96
        let toLayer = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: center.x - 48 * scale, y: center.y - 48 * scale))

        // Earthshine: the whole disc at a whisper, beneath the lit limb.
        let discR = 44 * scale
        context.fill(
            Path(ellipseIn: CGRect(x: center.x - discR, y: center.y - discR, width: 2 * discR, height: 2 * discR)),
            with: .color(Color(red: 0.91, green: 0.93, blue: 0.96).opacity(0.09 * bright)))

        guard let lit = ChatSkyMoon.litPath(phase: scene.moonPhase) else { return }
        let litPath = lit.applying(toLayer)

        // Aim the disc's radial highlight at the LIT limb so the phase
        // direction is unmistakable; full-ish moons centre it.
        let litOnRight = scene.moonPhase < 0.5
        let highlightX = litOnRight ? 0.68 : 0.32
        var layer = context
        layer.clip(to: litPath)
        layer.fill(
            litPath,
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: Color(red: 0.99, green: 1, blue: 1).opacity(bright), location: 0),
                    .init(color: Color(red: 0.91, green: 0.93, blue: 0.96).opacity(bright), location: 0.55),
                    .init(color: Color(red: 0.78, green: 0.83, blue: 0.90).opacity(bright), location: 0.85),
                    .init(color: Color(red: 0.68, green: 0.75, blue: 0.85).opacity(bright), location: 1),
                ]),
                center: CGPoint(x: center.x + (highlightX - 0.5) * 2 * discR, y: center.y + (0.40 - 0.5) * 2 * discR),
                startRadius: 0, endRadius: discR * 1.6))
        // Maria, inside the lit limb only.
        let maria: [(x: CGFloat, y: CGFloat, rx: CGFloat, ry: CGFloat)] = [
            (36, 38, 11, 9), (58, 30, 7, 6), (55, 56, 12, 10), (34, 62, 6, 5), (66, 66, 3.4, 3.4),
        ]
        for spot in maria {
            let rect = CGRect(
                x: center.x + (spot.x - 48) * scale - spot.rx * scale,
                y: center.y + (spot.y - 48) * scale - spot.ry * scale,
                width: 2 * spot.rx * scale, height: 2 * spot.ry * scale)
            layer.fill(Path(ellipseIn: rect),
                       with: .color(Color(red: 104 / 255, green: 122 / 255, blue: 152 / 255).opacity(0.2 * bright)))
        }
    }

    private func drawClouds(in context: inout GraphicsContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene, elapsed: Double) {
        for cloud in Self.clouds where cloud.visible {
            // Drift -8% → 112% of the width over each cloud's duration.
            let progress = ((elapsed - cloud.delay) / cloud.duration).truncatingRemainder(dividingBy: 1)
            let x = width * (cloud.leftFrac + (-0.08 + 1.2 * progress))
            let rect = CGRect(x: x, y: skyH * cloud.topFrac,
                              width: width * cloud.widthFrac * cloud.scaleX, height: skyH * cloud.heightFrac)
            let alpha = 0.85 * cloud.selfAlpha * scene.cloudOpacity
            guard alpha > 0.01 else { continue }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let radius = max(rect.width, rect.height) / 2
            context.fill(
                Path(ellipseIn: rect),
                with: .radialGradient(
                    Gradient(colors: [
                        scene.cloudLit.color(alpha * 0.68),
                        scene.cloudLit.color(alpha * 0.34),
                        scene.cloudShade.color(alpha * 0.22),
                        scene.cloudShade.color(0),
                    ]),
                    center: center, startRadius: 0, endRadius: radius))
        }
    }
}
