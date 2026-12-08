import AppKit

// The scene maths of the Mac app's living sky and seasonal touches, copied
// from Source/ChatSky.swift and Source/ChatSeasonal.swift with SwiftUI's
// Color and Path swapped for Core Graphics, so Big Sur can draw them. The
// numbers are the Mac's own (its tests pin them to TaskWraith's reference
// values); change them there first, then here. SkyModelTests checks that the
// copy still agrees.

// MARK: - Astronomy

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

// MARK: - Scene

struct ChatSkyRGB: Equatable, Sendable {
    /// 0...255 per channel, as TaskWraith's rgb() strings.
    var r, g, b: Double

    /// The colour in sRGB with `alpha`, for Core Graphics.
    func cg(_ alpha: Double = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(r / 255), green: CGFloat(g / 255), blue: CGFloat(b / 255), alpha: CGFloat(max(0, min(1, alpha))))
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

// MARK: - Starfield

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

// MARK: - Moon

enum ChatSkyMoon {
    /// The lit portion of the disc in a 96×96 box (disc r=44 at 48,48), y
    /// down. `phase`: 0 new → 0.5 full → 1 new; waxing lights the right limb,
    /// the northern-hemisphere view. nil at new moon, a full circle at full.
    static func litPath(phase: Double) -> CGPath? {
        let p = ((phase.truncatingRemainder(dividingBy: 1)) + 1).truncatingRemainder(dividingBy: 1)
        let illuminated = 0.5 * (1 - cos(2 * .pi * p))
        if illuminated < 0.015 { return nil }
        let r: CGFloat = 44, cx: CGFloat = 48, topY: CGFloat = 4, bottomY: CGFloat = 92
        if illuminated > 0.985 { return CGPath(ellipseIn: CGRect(x: cx - r, y: cx - r, width: 2 * r, height: 2 * r), transform: nil) }
        let terminatorRx = abs(r * CGFloat(cos(2 * .pi * p)))
        let litOnRight = p < 0.5
        let gibbous = illuminated > 0.5
        let litSign: CGFloat = litOnRight ? 1 : -1
        let bulgeSign: CGFloat = gibbous ? -litSign : litSign
        let path = CGMutablePath()
        path.move(to: CGPoint(x: cx, y: topY))
        // Same sweep as SwiftUI's Path, which wraps this call.
        path.addArc(center: CGPoint(x: cx, y: cx), radius: r, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: !litOnRight)
        let k = 4.0 / 3.0 * terminatorRx * bulgeSign
        path.addCurve(to: CGPoint(x: cx, y: topY), control1: CGPoint(x: cx + k, y: bottomY), control2: CGPoint(x: cx + k, y: topY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Seasons

enum ChatSeason: String, CaseIterable, Equatable, Sendable, Identifiable {
    case winter
    case spring
    case summer
    case autumn

    var id: String { rawValue }

    var title: String {
        switch self {
        case .winter: "Winter"
        case .spring: "Spring"
        case .summer: "Summer"
        case .autumn: "Autumn"
        }
    }

    var symbol: String {
        switch self {
        case .winter: "snowflake"
        case .spring: "camera.macro"
        case .summer: "sun.max"
        case .autumn: "leaf"
        }
    }

    /// Label shown on the quiet dismiss pill in the upper-right of the chat pane.
    var hideLabel: String {
        switch self {
        case .winter: "Hide snow"
        case .spring: "Hide petals"
        case .summer: "Hide glow"
        case .autumn: "Hide leaves"
        }
    }

    /// Short description shown in Appearance settings.
    var summary: String {
        switch self {
        case .winter: "Falling snow, composer frost and a settled snowdrift"
        case .spring: "Drifting cherry blossom petals and soft floral accents"
        case .summer: "Warm drifting fireflies and a subtle sunlit shimmer"
        case .autumn: "Drifting autumn leaves and warm seasonal trim"
        }
    }
}

/// User preference in Appearance settings: follow the calendar automatically
/// or pin a specific seasonal theme year-round.
enum ChatSeasonChoice: String, CaseIterable, Equatable, Sendable, Identifiable {
    case auto
    case winter
    case spring
    case summer
    case autumn

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Auto"
        case .winter: "Winter"
        case .spring: "Spring"
        case .summer: "Summer"
        case .autumn: "Autumn"
        }
    }

    var pinnedSeason: ChatSeason? {
        switch self {
        case .auto: nil
        case .winter: .winter
        case .spring: .spring
        case .summer: .summer
        case .autumn: .autumn
        }
    }
}

struct ChatSeasonalRNG: Sendable {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double {
        Double(nextUInt64() >> 11) / Double(1 << 53)
    }

    mutating func range(_ lo: Double, _ hi: Double) -> Double {
        lo + (hi - lo) * unit()
    }

    mutating func cgRange(_ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
        CGFloat(range(Double(lo), Double(hi)))
    }
}

/// Pure snowdrift contour math for the settled snow bed resting atop the
/// composer shell. Tested directly for smooth tapering and bounded relief.
enum ChatSeasonalSnowGeometry {
    static func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
        let span = edge1 - edge0
        guard abs(span) > 1e-6 else { return x < edge0 ? 0 : 1 }
        let t = max(0, min(1, (x - edge0) / span))
        return t * t * (3 - 2 * t)
    }

    /// Vertical drop along the composer's rounded top corners at horizontal
    /// position `x` across a shell of width `width` and corner radius `radius`.
    static func cornerDrop(x: CGFloat, width: CGFloat, radius: CGFloat) -> CGFloat {
        let r = max(0, min(radius, width / 2))
        if x < r {
            let dx = r - x
            return r - sqrt(max(0, r * r - dx * dx))
        }
        if x > width - r {
            let dx = x - (width - r)
            return r - sqrt(max(0, r * r - dx * dx))
        }
        return 0
    }

    /// Height of the front snowdrift crest (in points above the composer rim)
    /// at normalized horizontal coordinate `u` in `0...1`.
    static func frontCrestHeight(u: CGFloat) -> CGFloat {
        let clamped = max(0, min(1, u))
        // A longer taper on the right lets the deeper bank ease round the corner.
        let shoulder = smoothstep(0.0, 0.055, clamped) * smoothstep(1.0, 0.91, clamped)
        // Lopsided on purpose: thin through the middle, one wind-blown hump
        // near the left, and a deeper bank piling up toward the fir on the right.
        let pileUp = 3.0 * smoothstep(0.30, 0.92, clamped)
        let hump = 2.1 * exp(-pow((clamped - 0.17) / 0.045, 2) / 2)
        let wave1 = sin(clamped * .pi * 2.3 + 0.9) * 0.9
        let wave2 = sin(clamped * .pi * 8.6 + 0.4) * 0.7
        let wave3 = cos(clamped * .pi * 15.1 + 1.2) * 0.35
        let base: CGFloat = 4.4
        return max(0, (base + pileUp + hump + wave1 + wave2 + wave3) * shoulder)
    }

    /// Slightly phase-shifted secondary snow bank crest behind the main drift
    /// for dimensional layering.
    static func backCrestHeight(u: CGFloat) -> CGFloat {
        let clamped = max(0, min(1, u))
        let shoulder = smoothstep(0.02, 0.09, clamped) * smoothstep(0.98, 0.91, clamped)
        let wave1 = sin(clamped * .pi * 2.6 + 1.75) * 1.35
        let wave2 = cos(clamped * .pi * 6.3 + 0.6) * 0.85
        let wave3 = sin(clamped * .pi * 11.8 + 2.1) * 0.35
        let base: CGFloat = 6.8
        return max(0, (base + wave1 + wave2 + wave3) * shoulder)
    }

    /// Subtle organic lip where the settled snow hugs the top edge of the
    /// composer shell (points below the rim).
    static func rimOverlap(u: CGFloat) -> CGFloat {
        let clamped = max(0, min(1, u))
        let shoulder = smoothstep(0.0, 0.045, clamped) * smoothstep(1.0, 0.955, clamped)
        let lip = 1.9 + sin(clamped * .pi * 9.0 + 0.7) * 0.42 + cos(clamped * .pi * 17.0) * 0.22
        return lip * shoulder
    }
}

/// Pre-seeded particle descriptor for deterministic, zero-allocation Canvas motion.
struct ChatSeasonalParticle: Sendable {
    var xSeed: Double          // 0...1 normalized horizontal origin
    var ySeed: Double          // 0...1 normalized vertical phase
    var speed: Double          // points per second
    var size: CGFloat          // base visual radius / scale in points
    var swayAmplitude: Double  // horizontal sway in points
    var swayFrequency: Double  // radians per second
    var phase: Double          // initial trigonometric phase
    var opacity: Double        // peak opacity
    var spinSpeed: Double      // radians per second (for petals/leaves/crystals)
    var depthLayer: Int        // 0 = far, 1 = mid, 2 = near
    var variant: Int           // palette / shape variant
}

enum ChatSeasonalParticles {
    static let winter: [ChatSeasonalParticle] = makeWinter()
    static let spring: [ChatSeasonalParticle] = makeSpring()
    static let summer: [ChatSeasonalParticle] = makeSummer()
    static let autumn: [ChatSeasonalParticle] = makeAutumn()

    static func particles(for season: ChatSeason) -> [ChatSeasonalParticle] {
        switch season {
        case .winter: winter
        case .spring: spring
        case .summer: summer
        case .autumn: autumn
        }
    }

    /// Deterministic particle position and edge-fade envelope at elapsed time `t`.
    static func position(of particle: ChatSeasonalParticle, at t: Double, in size: CGSize,
                         season: ChatSeason) -> (x: CGFloat, y: CGFloat, alphaEnvelope: Double) {
        let w = max(Double(size.width), 1)
        let h = max(Double(size.height), 1)
        let span = h + 28.0
        let rawProgress: Double
        if season == .summer {
            // Fireflies drift gently upward.
            let travel = particle.ySeed - (particle.speed * t) / span
            rawProgress = travel - floor(travel)
        } else {
            let travel = particle.ySeed + (particle.speed * t) / span
            rawProgress = travel - floor(travel)
        }
        let y = rawProgress * span - 14.0

        // Gentle shared seasonal breeze plus per-particle sinusoidal flutter.
        let breeze: Double
        switch season {
        case .winter:
            breeze = sin(t * 0.16 + Double(particle.depthLayer) * 0.6) * (8.0 + Double(particle.depthLayer) * 4.0)
        case .spring:
            breeze = t * 9.0 + sin(t * 0.32) * 18.0
        case .autumn:
            breeze = t * 6.5 + sin(t * 0.24) * 22.0
        case .summer:
            breeze = cos(t * 0.22 + particle.phase) * 14.0
        }
        let sway = sin(t * particle.swayFrequency + particle.phase) * particle.swayAmplitude
        var x = (particle.xSeed * w + breeze + sway).truncatingRemainder(dividingBy: w + 28.0)
        if x < -14.0 { x += w + 28.0 }
        if x > w + 14.0 { x -= w + 28.0 }

        // Smooth entry/exit fade so particles never pop at any pane border:
        // vertical fades mask the top/bottom wrap, a side fade the left/right one.
        let topFade = min(1.0, max(0.0, (y + 10.0) / 38.0))
        let bottomFade = min(1.0, max(0.0, (h - y + 6.0) / 48.0))
        let sideFade = min(1.0, max(0.0, (x + 14.0) / 30.0)) * min(1.0, max(0.0, (w + 14.0 - x) / 30.0))
        let edgeFade = topFade * bottomFade * sideFade
        let envelope: Double
        if season == .summer {
            let pulse = 0.28 + 0.72 * pow(0.5 + 0.5 * sin(t * particle.spinSpeed + particle.phase), 1.8)
            envelope = edgeFade * pulse
        } else {
            envelope = edgeFade
        }
        return (CGFloat(x), CGFloat(y), envelope)
    }

    private static func makeWinter() -> [ChatSeasonalParticle] {
        var rng = ChatSeasonalRNG(seed: 0x2026_1206_5749_4E54)
        var out: [ChatSeasonalParticle] = []
        // 22 far flakes, 20 mid flakes, 10 near soft-halo flakes (52 total).
        let specs: [(count: Int, layer: Int, size: (CGFloat, CGFloat), speed: (Double, Double), sway: (Double, Double), alpha: (Double, Double))] = [
            (22, 0, (1.0, 1.7), (12, 20), (4, 10), (0.20, 0.42)),
            (20, 1, (1.8, 2.9), (22, 34), (8, 17), (0.42, 0.72)),
            (10, 2, (3.1, 4.4), (34, 48), (12, 24), (0.52, 0.84)),
        ]
        for spec in specs {
            for i in 0..<spec.count {
                out.append(ChatSeasonalParticle(
                    xSeed: rng.unit(),
                    ySeed: rng.unit(),
                    speed: rng.range(spec.speed.0, spec.speed.1),
                    size: rng.cgRange(spec.size.0, spec.size.1),
                    swayAmplitude: rng.range(spec.sway.0, spec.sway.1),
                    swayFrequency: rng.range(0.42, 1.05),
                    phase: rng.range(0, .pi * 2),
                    opacity: rng.range(spec.alpha.0, spec.alpha.1),
                    spinSpeed: rng.range(-0.6, 0.6),
                    depthLayer: spec.layer,
                    variant: i % 4
                ))
            }
        }
        return out
    }

    private static func makeSpring() -> [ChatSeasonalParticle] {
        var rng = ChatSeasonalRNG(seed: 0x2026_0401_5350_5247)
        return (0..<26).map { i in
            let layer = i < 10 ? 0 : (i < 20 ? 1 : 2)
            return ChatSeasonalParticle(
                xSeed: rng.unit(), ySeed: rng.unit(),
                speed: rng.range(16 + Double(layer) * 7, 26 + Double(layer) * 10),
                size: rng.cgRange(3.2 + CGFloat(layer) * 1.1, 4.8 + CGFloat(layer) * 1.5),
                swayAmplitude: rng.range(12, 28),
                swayFrequency: rng.range(0.6, 1.3),
                phase: rng.range(0, .pi * 2),
                opacity: rng.range(0.32 + Double(layer) * 0.12, 0.56 + Double(layer) * 0.14),
                spinSpeed: rng.range(-1.3, 1.3),
                depthLayer: layer,
                variant: i % 3
            )
        }
    }

    private static func makeSummer() -> [ChatSeasonalParticle] {
        var rng = ChatSeasonalRNG(seed: 0x2026_0715_5355_4D4D)
        return (0..<24).map { i in
            let layer = i < 9 ? 0 : (i < 18 ? 1 : 2)
            return ChatSeasonalParticle(
                xSeed: rng.unit(), ySeed: rng.unit(),
                speed: rng.range(6 + Double(layer) * 3, 13 + Double(layer) * 5),
                size: rng.cgRange(2.2 + CGFloat(layer) * 0.8, 3.6 + CGFloat(layer) * 1.1),
                swayAmplitude: rng.range(14, 34),
                swayFrequency: rng.range(0.35, 0.85),
                phase: rng.range(0, .pi * 2),
                opacity: rng.range(0.38 + Double(layer) * 0.12, 0.68 + Double(layer) * 0.12),
                spinSpeed: rng.range(1.1, 2.4),
                depthLayer: layer,
                variant: i % 3
            )
        }
    }

    private static func makeAutumn() -> [ChatSeasonalParticle] {
        var rng = ChatSeasonalRNG(seed: 0x2026_1015_4155_544D)
        return (0..<22).map { i in
            let layer = i < 8 ? 0 : (i < 16 ? 1 : 2)
            return ChatSeasonalParticle(
                xSeed: rng.unit(), ySeed: rng.unit(),
                speed: rng.range(18 + Double(layer) * 8, 28 + Double(layer) * 11),
                size: rng.cgRange(4.0 + CGFloat(layer) * 1.2, 5.6 + CGFloat(layer) * 1.6),
                swayAmplitude: rng.range(16, 36),
                swayFrequency: rng.range(0.55, 1.15),
                phase: rng.range(0, .pi * 2),
                opacity: rng.range(0.34 + Double(layer) * 0.12, 0.60 + Double(layer) * 0.14),
                spinSpeed: rng.range(-1.4, 1.4),
                depthLayer: layer,
                variant: i % 4
            )
        }
    }
}
