import AppKit

// The Mac app's living sky (Source/ChatSky.swift, ChatSkyPainter) drawn with
// Core Graphics, since Big Sur has no SwiftUI Canvas. Same layers, sizes and
// falloffs; the one change is how a soft shape's strength is applied: each
// gradient is built at full strength once and cached, and the context's
// alpha scales it, so a frame allocates nothing on an old Mac.

/// sRGB colour from 0...1 components.
func fxColor(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(max(0, min(1, a))))
}

/// Gradients built once and kept, keyed by their shape and colour.
enum FXGradients {
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static var cache: [String: CGGradient] = [:]

    static func make(_ key: String, _ stops: () -> [(CGFloat, CGColor)]) -> CGGradient {
        if let gradient = cache[key] { return gradient }
        let list = stops()
        let gradient = CGGradient(colorsSpace: space, colors: list.map(\.1) as CFArray, locations: list.map(\.0))!
        if cache.count > 600 { cache.removeAll() }
        cache[key] = gradient
        return gradient
    }

    private static func key(_ kind: String, _ rgb: ChatSkyRGB, _ values: Double...) -> String {
        kind + "|\(Int(rgb.r)),\(Int(rgb.g)),\(Int(rgb.b))|" + values.map { String(format: "%.3f", $0) }.joined(separator: ",")
    }

    /// A gaussian fade at full strength that reaches exactly zero at the rim.
    static func gaussian(_ rgb: ChatSkyRGB, sharpness k: Double = 2.4, samples: Int = 14) -> CGGradient {
        make(key("g", rgb, k, Double(samples))) {
            let floor = exp(-k * k)
            return (0...samples).map { i in
                let t = Double(i) / Double(samples)
                return (CGFloat(t), rgb.cg(max(0, (exp(-pow(t * k, 2)) - floor) / (1 - floor))))
            }
        }
    }

    /// Light bloom: a bright knee with a long tail, windowed to zero at the rim.
    static func bloom(_ rgb: ChatSkyRGB, knee: Double = 5, samples: Int = 18) -> CGGradient {
        make(key("b", rgb, knee, Double(samples))) {
            (0...samples).map { i in
                let t = Double(i) / Double(samples)
                return (CGFloat(t), rgb.cg((1 / (1 + pow(t * knee, 2))) * pow(1 - t * t, 2)))
            }
        }
    }

    /// A soft-edged solid disc: flat to `inner`, then a smoothstep to zero.
    static func softDisc(_ rgb: ChatSkyRGB, inner: Double = 0.38, samples: Int = 10) -> CGGradient {
        make(key("d", rgb, inner, Double(samples))) {
            (0...samples).map { i in
                let t = Double(i) / Double(samples)
                let u = max(0, min(1, (t - inner) / (1 - inner)))
                return (CGFloat(t), rgb.cg(1 - u * u * (3 - 2 * u)))
            }
        }
    }

    /// Two colours, centre to rim.
    static func pair(_ key: String, _ inner: CGColor, _ outer: CGColor) -> CGGradient {
        make("p|" + key) { [(0, inner), (1, outer)] }
    }
}

enum FX {
    /// Fills a circle (or a rotated ellipse) with a radial gradient centred
    /// on it, at `alpha` of the gradient's own strength.
    static func radial(_ context: CGContext, _ gradient: CGGradient, center: CGPoint, radius: CGFloat, alpha: Double = 1,
                       scaleY: CGFloat = 1, angle: Double = 0) {
        guard radius > 0.2, alpha > 0.002 else { return }
        context.saveGState()
        context.setAlpha(CGFloat(min(1, alpha)))
        context.translateBy(x: center.x, y: center.y)
        if angle != 0 { context.rotate(by: CGFloat(angle)) }
        if scaleY != 1 { context.scaleBy(x: 1, y: scaleY) }
        context.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: radius, options: [])
        context.restoreGState()
    }

    /// Fills `path` with a linear gradient from `start` to `end`.
    static func linear(_ context: CGContext, _ path: CGPath, _ gradient: CGGradient, from start: CGPoint, to end: CGPoint, alpha: Double = 1) {
        context.saveGState()
        context.setAlpha(CGFloat(min(1, alpha)))
        context.addPath(path)
        context.clip()
        context.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }

    static func fill(_ context: CGContext, _ path: CGPath, _ color: CGColor) {
        context.addPath(path)
        context.setFillColor(color)
        context.fillPath()
    }

    static func stroke(_ context: CGContext, _ path: CGPath, _ color: CGColor, width: CGFloat, round: Bool = true) {
        context.saveGState()
        context.addPath(path)
        context.setStrokeColor(color)
        context.setLineWidth(width)
        if round { context.setLineCap(.round); context.setLineJoin(.round) }
        context.strokePath()
        context.restoreGState()
    }

    static func ellipse(_ center: CGPoint, _ radius: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2), transform: nil)
    }
}

/// Draws one frame of the sky into a context whose y runs down, as an
/// NSView that is flipped gives it. Pure: the scene and the clock come in.
enum SkyPainter {
    static let dust = ChatSkyStarfield.make()

    static let starTints: [ChatSkyRGB] = {
        let rand = ChatSkyStarfield.mulberry32(0x5eb1)
        return dust.map { _ in
            let roll = rand()
            if roll < 0.22 { return ChatSkyRGB(r: 255, g: 228, b: 196) }
            if roll < 0.50 { return ChatSkyRGB(r: 202, g: 220, b: 255) }
            return ChatSkyRGB(r: 240, g: 246, b: 255)
        }
    }()

    struct Puff { var x, y, r: Double }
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
    ]

    static func skyHeight(for size: CGSize) -> CGFloat { min(size.height * 0.80, 760) }
    static let verticalScale = 0.80
    static let fadeStart = 0.64

    /// Opaque to `fadeStart`, then a smootherstep to clear: a mask for the sky layer.
    static let fadeMask: CGGradient = {
        var stops: [(CGFloat, CGColor)] = [(0, fxColor(0, 0, 0, 1)), (CGFloat(fadeStart), fxColor(0, 0, 0, 1))]
        for i in 1...16 {
            let t = Double(i) / 16
            let eased = t * t * t * (t * (t * 6 - 15) + 10)
            stops.append((CGFloat(fadeStart + (1 - fadeStart) * t), fxColor(0, 0, 0, 1 - eased)))
        }
        return CGGradient(colorsSpace: FXGradients.space, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
    }()

    static func paint(_ context: CGContext, size: CGSize, scene: ChatSkyScene, elapsed: Double) {
        let w = size.width
        let skyH = skyHeight(for: size)
        guard w > 40, skyH > 40 else { return }
        context.saveGState()
        context.setAlpha(0.95)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        drawGradient(context, width: w, skyH: skyH, scene: scene)
        drawGlow(context, width: w, skyH: skyH, scene: scene)
        if scene.starOpacity > 0.01 { drawStars(context, width: w, skyH: skyH, scene: scene, elapsed: elapsed) }
        if scene.moonVisible && scene.moonBright > 0.01 { drawMoon(context, width: w, skyH: skyH, scene: scene) }
        if scene.sunOpacity > 0.01 { drawSun(context, width: w, skyH: skyH, scene: scene, elapsed: elapsed) }
        drawClouds(context, width: w, skyH: skyH, scene: scene, elapsed: elapsed)
        // Everything eases out together into the pane below.
        context.setBlendMode(.destinationIn)
        context.drawLinearGradient(fadeMask, start: CGPoint(x: w / 2, y: 0), end: CGPoint(x: w / 2, y: skyH),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(hi, max(lo, v)) }
    private static func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let t = clamp((x - e0) / (e1 - e0), 0, 1)
        return t * t * (3 - 2 * t)
    }
    private static func mix(_ a: ChatSkyRGB, _ b: ChatSkyRGB, _ t: Double) -> ChatSkyRGB {
        ChatSkyRGB(r: a.r + (b.r - a.r) * t, g: a.g + (b.g - a.g) * t, b: a.b + (b.b - a.b) * t)
    }

    private static func drawGradient(_ context: CGContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) {
        let stops: [(CGFloat, ChatSkyRGB)] = [
            (0, scene.top), (0.16, mix(scene.top, scene.upper, 0.55)), (0.30, scene.upper),
            (0.42, mix(scene.upper, scene.mid, 0.5)), (0.54, scene.mid), (0.63, mix(scene.mid, scene.horizon, 0.55)),
            (0.70, scene.horizon), (0.84, mix(scene.horizon, scene.mid, 0.35)), (1, mix(scene.mid, scene.upper, 0.45)),
        ]
        let gradient = CGGradient(colorsSpace: FXGradients.space, colors: stops.map { $0.1.cg() } as CFArray, locations: stops.map(\.0))!
        context.saveGState()
        context.clip(to: CGRect(x: 0, y: 0, width: width, height: skyH))
        context.drawLinearGradient(gradient, start: CGPoint(x: width / 2, y: 0), end: CGPoint(x: width / 2, y: skyH), options: [])
        context.restoreGState()
    }

    private static func drawGlow(_ context: CGContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) {
        guard scene.glowOpacity > 0.01 else { return }
        context.saveGState()
        context.setBlendMode(.screen)
        let gx = width * CGFloat(scene.glowX) / 100
        FX.radial(context, FXGradients.bloom(scene.glowColor, knee: 2.6), center: CGPoint(x: gx, y: skyH * 0.71), radius: width * 0.42,
                  alpha: scene.glowOpacity * 0.55, scaleY: 0.30)
        FX.radial(context, FXGradients.gaussian(scene.glowColor, sharpness: 2.0), center: CGPoint(x: gx, y: skyH * 0.66), radius: width * 0.75,
                  alpha: scene.glowOpacity * 0.26, scaleY: 0.48)
        context.restoreGState()
    }

    private static func drawStars(_ context: CGContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene, elapsed: Double) {
        context.saveGState()
        context.setBlendMode(.plusLighter)
        if scene.moonVisible && scene.moonBright > 0.01 {
            // The moon's disc hides the stars behind it.
            context.addRect(CGRect(x: -10, y: -10, width: width + 20, height: skyH + 20))
            context.addEllipse(in: moonDisc(width: width, skyH: skyH, scene: scene))
            context.clip(using: .evenOdd)
        }
        let white = ChatSkyRGB(r: 255, g: 255, b: 255)
        for (index, star) in dust.enumerated() {
            let frac = ((elapsed + star.delaySec) / star.durationSec).truncatingRemainder(dividingBy: 1)
            let v = 0.5 - 0.5 * cos(2 * .pi * frac)
            let haze = 1 - smoothstep(0.50, 0.90, star.y / 100)
            let alpha = scene.starOpacity * (0.55 + 0.45 * v) * haze
            guard alpha > 0.015 else { continue }
            let tint = starTints[index]
            let center = CGPoint(x: width * CGFloat(star.x) / 100, y: skyH * CGFloat(star.y / 100 * verticalScale))
            let core = CGFloat(star.size) * 0.42
            FX.radial(context, FXGradients.gaussian(tint, sharpness: 2.2, samples: 8), center: center, radius: core * 2.6, alpha: alpha * 0.9)
            FX.radial(context, FXGradients.gaussian(white, sharpness: 1.6, samples: 6), center: center, radius: core * 0.9, alpha: alpha)
            if star.soft {
                FX.radial(context, FXGradients.gaussian(tint, samples: 8), center: center, radius: core * 7, alpha: alpha * 0.16)
            }
            if star.size >= 3.5 {
                let length = core * CGFloat(5 + 4 * v)
                for angle in [0.0, .pi / 2] {
                    FX.radial(context, FXGradients.gaussian(tint, sharpness: 2.0, samples: 8), center: center, radius: length,
                              alpha: alpha * 0.45 * v, scaleY: 0.07, angle: angle)
                }
            }
        }
        context.restoreGState()
    }

    private static func drawSun(_ context: CGContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene, elapsed: Double) {
        let center = CGPoint(x: width * CGFloat(scene.sunX) / 100, y: skyH * CGFloat(scene.sunY / 100 * verticalScale))
        let o = scene.sunOpacity
        let r = CGFloat(21 * scene.sunScale)
        let low = clamp((5 - scene.elevationDeg) / 6, 0, 1)
        let squash = CGFloat(1 - 0.09 * low)
        let core = mix(scene.sunCore, scene.sunMid, 0.45 * low)
        let mid = mix(scene.sunMid, scene.sunEdge, 0.35 * low)

        context.saveGState()
        context.setBlendMode(scene.elevationDeg < 8 ? .screen : .plusLighter)
        FX.radial(context, FXGradients.bloom(mid, knee: 4.5), center: center, radius: max(width * 0.40, r * 12), alpha: (0.20 + 0.14 * low) * o)
        FX.radial(context, FXGradients.bloom(mid, knee: 3.6 - 1.0 * low), center: center, radius: r * 5.2, alpha: (0.42 + 0.08 * low) * o)
        FX.radial(context, FXGradients.gaussian(core, sharpness: 2.1 + 0.2 * low), center: center, radius: r * CGFloat(2.0 + 0.5 * low),
                  alpha: (0.50 + 0.32 * low) * o)
        if scene.sunRayOpacity > 0.04 {
            let turn = elapsed / 240 * 2 * .pi
            for k in 0..<6 {
                let phase = Double(k) * 1.7
                let long = k % 2 == 0
                let length = r * (long ? 3.9 : 2.7) * CGFloat(1 + 0.12 * sin(elapsed * 0.23 + phase))
                FX.radial(context, FXGradients.gaussian(scene.sunMid, sharpness: 2.0, samples: 10), center: center, radius: length,
                          alpha: 0.20 * scene.sunRayOpacity * o, scaleY: long ? 0.075 : 0.055, angle: turn + Double(k) * .pi / 6)
            }
        }
        context.restoreGState()

        // The disc: white-hot core, limb darkening, a crisp edge.
        let disc = CGRect(x: center.x - r, y: center.y - r * squash, width: 2 * r, height: 2 * r * squash)
        let gradient = CGGradient(colorsSpace: FXGradients.space,
                                  colors: [core.cg(), core.cg(), mix(core, mid, 0.45).cg(), mix(core, mid, 0.75).cg(), mix(core, mid, 0.9).cg()] as CFArray,
                                  locations: [0, 0.55, 0.80, 0.94, 1])!
        context.saveGState()
        context.setAlpha(CGFloat(o))
        context.addEllipse(in: disc)
        context.clip()
        context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: r, options: [.drawsAfterEndLocation])
        context.restoreGState()
        context.saveGState()
        context.setBlendMode(scene.elevationDeg < 8 ? .screen : .plusLighter)
        FX.radial(context, FXGradients.gaussian(core, sharpness: 1.7), center: center, radius: r * 1.5, alpha: 0.42 * o, scaleY: squash)
        context.restoreGState()
    }

    static let moonRadius: CGFloat = 20

    static func moonDisc(width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) -> CGRect {
        let center = CGPoint(x: width * CGFloat(scene.moonX) / 100, y: skyH * CGFloat(scene.moonY / 100 * verticalScale))
        return CGRect(x: center.x - moonRadius, y: center.y - moonRadius, width: 2 * moonRadius, height: 2 * moonRadius)
    }

    private static func drawMoon(_ context: CGContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene) {
        let discRect = moonDisc(width: width, skyH: skyH, scene: scene)
        let center = CGPoint(x: discRect.midX, y: discRect.midY)
        let discR = discRect.width / 2
        let bright = scene.moonBright
        let surface01 = min(1, bright * 1.8)
        let lit = pow(scene.moonIllumination, 0.8)

        context.saveGState()
        context.setBlendMode(.plusLighter)
        FX.radial(context, FXGradients.bloom(ChatSkyRGB(r: 196, g: 218, b: 255), knee: 4.5), center: center, radius: discR * 10, alpha: 0.26 * bright * lit)
        FX.radial(context, FXGradients.gaussian(ChatSkyRGB(r: 226, g: 236, b: 255), sharpness: 2.2), center: center, radius: discR * 2.3,
                  alpha: 0.40 * bright * lit)
        context.restoreGState()

        // Earthshine: the dark side at a whisper.
        context.saveGState()
        context.addEllipse(in: discRect)
        context.clip()
        let earthshine = CGGradient(colorsSpace: FXGradients.space,
                                    colors: [ChatSkyRGB(r: 150, g: 166, b: 196).cg(0.08 * surface01), ChatSkyRGB(r: 120, g: 136, b: 170).cg(0.05 * surface01)] as CFArray,
                                    locations: [0, 1])!
        context.drawRadialGradient(earthshine, startCenter: center, startRadius: 0, endCenter: center, endRadius: discR, options: [.drawsAfterEndLocation])
        context.restoreGState()

        guard let shape = ChatSkyMoon.litPath(phase: scene.moonPhase) else { return }
        let scale = discR / 44
        var transform = CGAffineTransform(translationX: center.x - 48 * scale, y: center.y - 48 * scale).scaledBy(x: scale, y: scale)
        guard let litPath = shape.copy(using: &transform) else { return }
        let litOnRight = scene.moonPhase < 0.5
        let highlightX: CGFloat = litOnRight ? 0.66 : 0.34
        context.saveGState()
        context.addPath(litPath)
        context.clip()
        let surface = CGGradient(colorsSpace: FXGradients.space,
                                 colors: [fxColor(1, 1, 0.99, surface01), fxColor(0.93, 0.94, 0.96, surface01),
                                          fxColor(0.80, 0.84, 0.90, surface01), fxColor(0.70, 0.76, 0.85, surface01)] as CFArray,
                                 locations: [0, 0.5, 0.85, 1])!
        let highlight = CGPoint(x: center.x + (highlightX - 0.5) * 2 * discR, y: center.y - 0.2 * discR)
        context.drawRadialGradient(surface, startCenter: highlight, startRadius: 0, endCenter: highlight, endRadius: discR * 1.7,
                                   options: [.drawsAfterEndLocation])
        let maria: [(x: CGFloat, y: CGFloat, r: CGFloat, a: Double)] = [
            (36, 37, 12, 0.30), (57, 30, 8, 0.24), (55, 55, 13, 0.28), (35, 61, 7, 0.22), (67, 64, 5, 0.18), (46, 47, 6, 0.16),
        ]
        let mare = FXGradients.softDisc(ChatSkyRGB(r: 92, g: 108, b: 138), inner: 0.25)
        for spot in maria {
            FX.radial(context, mare, center: CGPoint(x: center.x + (spot.x - 48) * scale, y: center.y + (spot.y - 48) * scale),
                      radius: spot.r * scale, alpha: spot.a * surface01)
        }
        context.setBlendMode(.plusLighter)
        for crater in [(x: CGFloat(44), y: CGFloat(76), r: CGFloat(3.2)), (x: 70, y: 44, r: 2.4)] {
            FX.radial(context, FXGradients.gaussian(ChatSkyRGB(r: 255, g: 255, b: 255)),
                      center: CGPoint(x: center.x + (crater.x - 48) * scale, y: center.y + (crater.y - 48) * scale),
                      radius: crater.r * scale * 1.6, alpha: 0.28 * surface01)
        }
        context.restoreGState()
    }

    private static func drawClouds(_ context: CGContext, width: CGFloat, skyH: CGFloat, scene: ChatSkyScene, elapsed: Double) {
        for cloud in clouds where cloud.visible {
            let alpha = 0.85 * cloud.selfAlpha * scene.cloudOpacity
            guard alpha > 0.01 else { continue }
            let progress = ((elapsed - cloud.delay) / cloud.duration).truncatingRemainder(dividingBy: 1)
            let boxW = width * CGFloat(cloud.widthFrac * cloud.scaleX)
            let boxH = skyH * CGFloat(cloud.heightFrac)
            let originX = width * CGFloat(cloud.leftFrac + (-0.08 + 1.2 * progress))
            let originY = skyH * CGFloat(cloud.topFrac)
            FX.radial(context, FXGradients.softDisc(scene.cloudShade, inner: 0.3), center: CGPoint(x: originX + boxW * 0.5, y: originY + boxH * 0.74),
                      radius: boxW * 0.50, alpha: alpha * 0.34, scaleY: 0.22)
            for puff in cloud.puffs {
                let shade = clamp((puff.y - 0.34) / 0.42, 0, 1)
                // Shades step in tenths so a drifting cloud reuses its gradients.
                let tint = mix(scene.cloudLit, scene.cloudShade, (shade * 0.8 * 10).rounded() / 10)
                FX.radial(context, FXGradients.softDisc(tint, inner: 0.42),
                          center: CGPoint(x: originX + boxW * CGFloat(puff.x), y: originY + boxH * CGFloat(puff.y)),
                          radius: boxH * CGFloat(puff.r) * 1.5, alpha: alpha * 0.34)
            }
        }
    }
}
