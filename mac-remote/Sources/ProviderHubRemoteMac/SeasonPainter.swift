import AppKit

// The Mac app's seasonal touches (Source/ChatSeasonal.swift) drawn with Core
// Graphics: the drifting particles on the reading pane, the frost inside the
// composer, the settled snow (or petals, glow, leaves) along its top edge and
// the little fir. Shapes, colours and timings are the Mac's; contexts here run
// y down, as a flipped NSView gives them.

enum SeasonPainter {
    // MARK: Particles

    static func particles(_ context: CGContext, size: CGSize, season: ChatSeason, elapsed: Double, dark: Bool) {
        guard size.width > 40, size.height > 40 else { return }
        for item in ChatSeasonalParticles.particles(for: season) {
            let position = ChatSeasonalParticles.position(of: item, at: elapsed, in: size, season: season)
            let alpha = item.opacity * position.alphaEnvelope
            guard alpha > 0.01 else { continue }
            let center = CGPoint(x: position.x, y: position.y)
            switch season {
            case .winter: snowflake(context, center, item, elapsed, alpha, dark)
            case .spring: petal(context, center, item, elapsed, alpha, dark)
            case .summer: firefly(context, center, item, alpha, dark)
            case .autumn: leaf(context, center, item, elapsed, alpha, dark)
            }
        }
    }

    private static func snowflake(_ context: CGContext, _ center: CGPoint, _ item: ChatSeasonalParticle, _ elapsed: Double,
                                  _ alpha: Double, _ dark: Bool) {
        let r = item.size
        if item.depthLayer >= 1 || !dark {
            let halo = dark ? FXGradients.pair("halo-dark", fxColor(0.86, 0.93, 1.0), fxColor(0.86, 0.93, 1.0, 0))
                            : FXGradients.pair("halo-light", fxColor(0.48, 0.68, 0.88), fxColor(0.48, 0.68, 0.88, 0))
            FX.radial(context, halo, center: center, radius: r * (dark ? 2.3 : 2.1), alpha: alpha * (dark ? 0.42 : 0.48))
        }
        if item.depthLayer == 2 && item.variant == 0 {
            // A delicate six-ray crystal on the larger near flakes.
            let angle = elapsed * item.spinSpeed + item.phase
            let star = CGMutablePath()
            let arm = r * 1.15
            for k in 0..<3 {
                let theta = angle + Double(k) * (.pi / 3)
                let dx = CGFloat(cos(theta)) * arm, dy = CGFloat(sin(theta)) * arm
                star.move(to: CGPoint(x: center.x - dx, y: center.y - dy))
                star.addLine(to: CGPoint(x: center.x + dx, y: center.y + dy))
            }
            FX.stroke(context, star, dark ? fxColor(0.94, 0.97, 1.0, alpha * 0.85) : fxColor(0.42, 0.62, 0.84, alpha * 0.72), width: 0.8)
        } else {
            let core = dark ? (item.variant == 1 ? fxColor(0.86, 0.94, 1.0, alpha) : fxColor(1, 1, 1, alpha))
                            : (item.variant == 1 ? fxColor(0.54, 0.72, 0.90, alpha) : fxColor(0.66, 0.80, 0.94, alpha))
            FX.fill(context, FX.ellipse(center, r * 0.55), core)
        }
    }

    private static func petal(_ context: CGContext, _ center: CGPoint, _ item: ChatSeasonalParticle, _ elapsed: Double,
                              _ alpha: Double, _ dark: Bool) {
        let palette = dark ? [fxColor(1.0, 0.76, 0.84, alpha * 0.82), fxColor(1.0, 0.86, 0.91, alpha * 0.82), fxColor(0.96, 0.64, 0.76, alpha * 0.82)]
                           : [fxColor(0.93, 0.54, 0.68, alpha * 0.82), fxColor(0.96, 0.67, 0.77, alpha * 0.82), fxColor(0.87, 0.45, 0.60, alpha * 0.82)]
        context.saveGState()
        context.translateBy(x: center.x, y: center.y)
        context.rotate(by: CGFloat(elapsed * item.spinSpeed + item.phase))
        context.scaleBy(x: 1, y: CGFloat(0.55 + 0.45 * abs(cos(elapsed * 0.9 + item.phase))))
        FX.fill(context, petalPath(item.size, sx: 0.95, sy: 0.45, cx: 0.7, cy: 0.55), palette[item.variant % palette.count])
        context.restoreGState()
    }

    /// The petal both the falling and the settled ones use, centred on the origin.
    static func petalPath(_ s: CGFloat, sx: CGFloat, sy: CGFloat, cx: CGFloat, cy: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: -s))
        path.addCurve(to: CGPoint(x: 0, y: s * 0.85), control1: CGPoint(x: s * sx, y: -s * sy), control2: CGPoint(x: s * cx, y: s * cy))
        path.addCurve(to: CGPoint(x: 0, y: -s), control1: CGPoint(x: -s * cx, y: s * cy), control2: CGPoint(x: -s * sx, y: -s * sy))
        path.closeSubpath()
        return path
    }

    static func leafPath(_ s: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: -s))
        path.addQuadCurve(to: CGPoint(x: 0, y: s), control: CGPoint(x: s * 0.95, y: 0))
        path.addQuadCurve(to: CGPoint(x: 0, y: -s), control: CGPoint(x: -s * 0.95, y: 0))
        path.closeSubpath()
        return path
    }

    private static func firefly(_ context: CGContext, _ center: CGPoint, _ item: ChatSeasonalParticle, _ alpha: Double, _ dark: Bool) {
        let warm: (Double, Double, Double) = dark ? [(1.0, 0.89, 0.48), (1.0, 0.75, 0.34), (0.98, 0.95, 0.66)][item.variant % 3]
                                                  : [(0.90, 0.66, 0.14), (0.88, 0.55, 0.12), (0.84, 0.68, 0.22)][item.variant % 3]
        let halo = FXGradients.pair("firefly|\(dark)|\(item.variant % 3)", fxColor(warm.0, warm.1, warm.2), fxColor(warm.0, warm.1, warm.2, 0))
        FX.radial(context, halo, center: center, radius: item.size * 3.4, alpha: alpha * (dark ? 0.55 : 0.42))
        FX.fill(context, FX.ellipse(center, item.size * 0.48), dark ? fxColor(1.0, 0.98, 0.84, alpha) : fxColor(warm.0, warm.1, warm.2, alpha))
    }

    private static func leaf(_ context: CGContext, _ center: CGPoint, _ item: ChatSeasonalParticle, _ elapsed: Double,
                             _ alpha: Double, _ dark: Bool) {
        let palette: [(Double, Double, Double)] = dark
            ? [(0.92, 0.47, 0.22), (0.94, 0.69, 0.24), (0.84, 0.32, 0.24), (0.87, 0.55, 0.24)]
            : [(0.80, 0.36, 0.14), (0.82, 0.56, 0.12), (0.72, 0.22, 0.18), (0.76, 0.44, 0.16)]
        let tone = palette[item.variant % palette.count]
        context.saveGState()
        context.translateBy(x: center.x, y: center.y)
        context.rotate(by: CGFloat(elapsed * item.spinSpeed + item.phase))
        context.scaleBy(x: 1, y: CGFloat(0.48 + 0.52 * abs(sin(elapsed * 0.8 + item.phase))))
        FX.fill(context, leafPath(item.size), fxColor(tone.0, tone.1, tone.2, alpha * 0.86))
        context.restoreGState()
    }

    // MARK: Composer frost

    /// Frost and corner tints inside the composer, as one picture of the
    /// shell's size; the composer draws it clipped to its rounded card.
    static func frost(size: CGSize, season: ChatSeason, dark: Bool, radius: CGFloat, scale: CGFloat) -> CGImage? {
        guard size.width > 60, size.height > 30 else { return nil }
        let pixels = (width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)))
        guard let context = CGContext(data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: FXGradients.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Y down, in points.
        context.translateBy(x: 0, y: CGFloat(pixels.height))
        context.scaleBy(x: scale, y: -scale)
        switch season {
        case .winter: winterFrost(context, size: size, dark: dark, radius: radius)
        case .spring:
            let blush = dark ? (1.0, 0.72, 0.82) : (0.94, 0.56, 0.70)
            corners(context, size: size, tint: blush, peaks: dark ? (0.14, 0.10) : (0.15, 0.11), reach: (0.24, 140, 0.14, 84))
        case .summer: summerGlow(context, size: size, dark: dark, radius: radius)
        case .autumn:
            let amber = dark ? (0.94, 0.56, 0.24) : (0.86, 0.45, 0.16)
            corners(context, size: size, tint: amber, peaks: dark ? (0.15, 0.11) : (0.14, 0.11), reach: (0.25, 148, 0.14, 86))
        }
        return context.makeImage()
    }

    private static func corners(_ context: CGContext, size: CGSize, tint: (Double, Double, Double), peaks: (Double, Double),
                                reach: (CGFloat, CGFloat, CGFloat, CGFloat)) {
        let w = size.width, h = size.height
        let glow = FXGradients.pair("corner|\(tint)", fxColor(tint.0, tint.1, tint.2), fxColor(tint.0, tint.1, tint.2, 0))
        FX.radial(context, glow, center: CGPoint(x: w - 8, y: 8), radius: min(w * reach.0, reach.1), alpha: peaks.0)
        FX.radial(context, glow, center: CGPoint(x: 10, y: h - 6), radius: min(w * reach.2, reach.3), alpha: peaks.1)
    }

    private static func summerGlow(_ context: CGContext, size: CGSize, dark: Bool, radius: CGFloat) {
        let w = size.width, h = size.height
        let gold = dark ? (1.0, 0.84, 0.46) : (0.95, 0.72, 0.22)
        let glow = FXGradients.pair("summer|\(dark)", fxColor(gold.0, gold.1, gold.2), fxColor(gold.0, gold.1, gold.2, 0))
        FX.radial(context, glow, center: CGPoint(x: w - 18, y: 4), radius: min(w * 0.32, 190), alpha: dark ? 0.14 : 0.15)
        let rim = CGPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 0.75),
                         cornerWidth: max(radius - 0.75, 4), cornerHeight: max(radius - 0.75, 4), transform: nil)
        context.saveGState()
        context.addPath(rim)
        context.setLineWidth(0.9)
        context.replacePathWithStrokedPath()
        context.clip()
        let edge = CGGradient(colorsSpace: FXGradients.space, colors: [fxColor(gold.0, gold.1, gold.2, 0.02), fxColor(gold.0, gold.1, gold.2, dark ? 0.22 : 0.28)] as CFArray,
                              locations: [0, 1])!
        context.drawLinearGradient(edge, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
        context.restoreGState()
    }

    private static func winterFrost(_ context: CGContext, size: CGSize, dark: Bool, radius: CGFloat) {
        let w = size.width, h = size.height
        let frost = dark ? (0.82, 0.91, 1.0) : (0.46, 0.70, 0.94)
        let crystal = dark ? fxColor(0.90, 0.96, 1.0) : fxColor(0.34, 0.58, 0.86)

        // 1. Window-sill frost: a hazy band up from the bottom edge, higher at
        // the corners and in two loose tongues. The Mac blurs it by 9 points;
        // here it is drawn small and scaled up, which softens it the same way.
        let sillSteps = max(40, min(160, Int(w / 7)))
        let sill = CGMutablePath()
        sill.move(to: CGPoint(x: -12, y: h + 12))
        sill.addLine(to: CGPoint(x: -12, y: h * 0.35))
        for i in 0...sillSteps {
            let u = CGFloat(i) / CGFloat(sillSteps)
            let corners = pow(1 - u, 6) * 0.48 + pow(u, 5) * 0.40
            let tongues = exp(-pow((u - 0.27) / 0.05, 2)) * 0.16 + exp(-pow((u - 0.71) / 0.07, 2)) * 0.12
            let ripple = sin(u * .pi * 11.0 + 0.8) * 0.035 + sin(u * .pi * 23.0 + 2.2) * 0.02
            let reach = min(h * 0.92, h * (0.20 + corners + tongues + ripple))
            sill.addLine(to: CGPoint(x: u * w, y: h - max(4, reach)))
        }
        sill.addLine(to: CGPoint(x: w + 12, y: h * 0.42))
        sill.addLine(to: CGPoint(x: w + 12, y: h + 12))
        sill.closeSubpath()
        let shrink: CGFloat = 6
        if let small = CGContext(data: nil, width: max(1, Int(w / shrink)), height: max(1, Int(h / shrink)), bitsPerComponent: 8, bytesPerRow: 0,
                                 space: FXGradients.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            small.translateBy(x: 0, y: CGFloat(small.height))
            small.scaleBy(x: 1 / shrink, y: -1 / shrink)
            let band = CGGradient(colorsSpace: FXGradients.space,
                                  colors: [fxColor(frost.0, frost.1, frost.2, dark ? 0.16 : 0.22), fxColor(frost.0, frost.1, frost.2, dark ? 0.06 : 0.09),
                                           fxColor(frost.0, frost.1, frost.2, 0)] as CFArray, locations: [0, 0.5, 1])!
            FX.linear(small, sill, band, from: CGPoint(x: w / 2, y: h), to: CGPoint(x: w / 2, y: max(0, h - h * 0.9)))
            if let image = small.makeImage() {
                context.saveGState()
                context.interpolationQuality = .high
                // The image's rows run up; the context runs down.
                context.translateBy(x: 0, y: h)
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                context.restoreGState()
            }
        }

        // A lighter breath of frost under the fir at the top right.
        let breath = FXGradients.pair("breath|\(dark)", fxColor(frost.0, frost.1, frost.2), fxColor(frost.0, frost.1, frost.2, 0))
        FX.radial(context, breath, center: CGPoint(x: w - 58, y: 0), radius: min(w * 0.17, 96), alpha: dark ? 0.10 : 0.15)

        // 2. Curling feather fronds off the sill and in from the sides.
        var rng = ChatSeasonalRNG(seed: 0xC0_11ED_F205_7EA7)
        let fronds: [(origin: CGPoint, angle: CGFloat, length: CGFloat, curl: CGFloat, alpha: Double)] = [
            (CGPoint(x: 4, y: h), -.pi * 0.36, min(h * 0.78, 58), 0.95, 0.38),
            (CGPoint(x: 26, y: h), -.pi * 0.47, min(h * 0.54, 40), -0.70, 0.28),
            (CGPoint(x: 0, y: max(h - 22, 16)), -.pi * 0.10, min(w * 0.09, 44), 0.80, 0.26),
            (CGPoint(x: w * 0.27, y: h), -.pi * 0.55, min(h * 0.34, 24), -0.85, 0.17),
            (CGPoint(x: w * 0.30, y: h), -.pi * 0.42, min(h * 0.24, 17), 0.70, 0.13),
            (CGPoint(x: w * 0.71, y: h), -.pi * 0.50, min(h * 0.30, 21), 0.90, 0.15),
            (CGPoint(x: w - 6, y: h), -.pi * 0.66, min(h * 0.68, 50), -0.90, 0.34),
            (CGPoint(x: w - 32, y: h), -.pi * 0.54, min(h * 0.42, 30), 0.75, 0.22),
            (CGPoint(x: w, y: max(h - 20, 16)), -.pi * 0.90, min(w * 0.08, 38), -0.70, 0.24),
            (CGPoint(x: w - 30, y: 0), .pi * 0.62, min(h * 0.48, 34), 0.80, 0.22),
        ]
        for f in fronds {
            frond(context, origin: f.origin, angle: f.angle, length: f.length, curl: f.curl,
                  alpha: f.alpha * (dark ? 1.0 : 0.92), color: crystal, rng: &rng)
        }

        // 3. A few tiny six-armed crystals stuck to the glass.
        let crystals: [(x: CGFloat, y: CGFloat, r: CGFloat, turn: CGFloat, alpha: Double)] = [
            (w * 0.115, h * 0.70, 3.4, 0.20, 0.30), (w * 0.41, h * 0.86, 2.4, 0.55, 0.20), (w * 0.58, h * 0.80, 2.9, 0.05, 0.22),
            (w * 0.83, h * 0.66, 3.2, 0.40, 0.26), (w - 70, h * 0.22, 2.6, 0.30, 0.20),
        ]
        for c in crystals {
            iceCrystal(context, center: CGPoint(x: c.x, y: c.y), radius: c.r, turn: c.turn, alpha: c.alpha * (dark ? 1.0 : 0.9), color: crystal)
        }

        // 4. Rime dust scattered along the sill.
        var rime = ChatSeasonalRNG(seed: 0x5249_4D45_5349_4C4C)
        let sparkle = dark ? (0.94, 0.98, 1.0) : (0.42, 0.66, 0.90)
        for _ in 0..<Int(min(140, w / 6)) {
            let u = CGFloat(rime.unit())
            let lift = CGFloat(pow(rime.unit(), 2.2))
            let corners = pow(1 - u, 6) * 0.48 + pow(u, 5) * 0.40
            let reach = h * (0.18 + corners)
            let radius = rime.cgRange(0.4, 1.1)
            let dotAlpha = rime.range(0.12, 0.48) * Double(1 - lift * 0.8)
            guard dotAlpha > 0.03 else { continue }
            FX.fill(context, FX.ellipse(CGPoint(x: u * w, y: h - 1 - lift * reach), radius), fxColor(sparkle.0, sparkle.1, sparkle.2, dotAlpha))
        }

        // 5. A frosted inner rim, brightest along the bottom.
        let rim = CGPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 0.75),
                         cornerWidth: max(radius - 0.75, 4), cornerHeight: max(radius - 0.75, 4), transform: nil)
        context.saveGState()
        context.addPath(rim)
        context.setLineWidth(1)
        context.replacePathWithStrokedPath()
        context.clip()
        let edge = CGGradient(colorsSpace: FXGradients.space,
                              colors: [fxColor(frost.0, frost.1, frost.2, dark ? 0.10 : 0.14), fxColor(frost.0, frost.1, frost.2, dark ? 0.04 : 0.06),
                                       fxColor(frost.0, frost.1, frost.2, dark ? 0.26 : 0.32)] as CFArray, locations: [0, 0.5, 1])!
        context.drawLinearGradient(edge, start: CGPoint(x: w * 0.4, y: 0), end: CGPoint(x: w * 0.6, y: h), options: [])
        context.restoreGState()
    }

    private static func frond(_ context: CGContext, origin: CGPoint, angle: CGFloat, length: CGFloat, curl: CGFloat, alpha: Double,
                              color: CGColor, rng: inout ChatSeasonalRNG) {
        let segments = 12
        let step = length / CGFloat(segments)
        var points = [origin], headings = [angle]
        var heading = angle, point = origin
        for i in 1...segments {
            let f = CGFloat(i) / CGFloat(segments)
            heading += curl / CGFloat(segments) * (0.4 + 1.2 * f)
            point = CGPoint(x: point.x + cos(heading) * step, y: point.y + sin(heading) * step)
            points.append(point)
            headings.append(heading)
        }
        let spine = CGMutablePath()
        spine.addLines(between: points)
        FX.stroke(context, spine, color.copy(alpha: CGFloat(alpha)) ?? color, width: 0.8)
        let curlSign: CGFloat = curl >= 0 ? 1 : -1
        for i in 2..<segments {
            let f = CGFloat(i) / CGFloat(segments)
            let taper = 1.0 - f * 0.72
            let base = points[i]
            for side in [-1.0 as CGFloat, 1.0] {
                let outside = side != curlSign
                let needle = length * (outside ? 0.27 : 0.15) * taper * rng.cgRange(0.80, 1.18)
                guard needle > 1.2 else { continue }
                let needleAngle = headings[i] + side * (.pi / 3.3 + rng.cgRange(-0.12, 0.12))
                let end = CGPoint(x: base.x + cos(needleAngle) * needle, y: base.y + sin(needleAngle) * needle)
                let mid = CGPoint(x: (base.x + end.x) / 2 + cos(headings[i]) * needle * 0.22, y: (base.y + end.y) / 2 + sin(headings[i]) * needle * 0.22)
                let path = CGMutablePath()
                path.move(to: base)
                path.addQuadCurve(to: end, control: mid)
                FX.stroke(context, path, color.copy(alpha: CGFloat(alpha * Double(0.70 * taper))) ?? color, width: 0.5)
            }
        }
    }

    private static func iceCrystal(_ context: CGContext, center: CGPoint, radius: CGFloat, turn: CGFloat, alpha: Double, color: CGColor) {
        let path = CGMutablePath()
        for arm in 0..<6 {
            let a = turn + CGFloat(arm) * .pi / 3
            path.move(to: center)
            path.addLine(to: CGPoint(x: center.x + cos(a) * radius, y: center.y + sin(a) * radius))
            let barb = CGPoint(x: center.x + cos(a) * radius * 0.58, y: center.y + sin(a) * radius * 0.58)
            for side in [-1.0 as CGFloat, 1.0] {
                let b = a + side * .pi / 4
                path.move(to: barb)
                path.addLine(to: CGPoint(x: barb.x + cos(b) * radius * 0.34, y: barb.y + sin(b) * radius * 0.34))
            }
        }
        let tinted = color.copy(alpha: CGFloat(alpha)) ?? color
        FX.stroke(context, path, tinted, width: 0.55)
        FX.fill(context, FX.ellipse(center, 0.6), tinted)
    }

    // MARK: Along the composer's top edge

    /// The settled trim's band: it starts `rimY` above the composer's top edge.
    static let capHeight: CGFloat = 25, rimY: CGFloat = 11

    /// Settled snow (or petals, a sunlit rim, leaves) along the composer's
    /// top, in a band `capHeight` tall whose y = `rimY` is the composer's edge.
    static func cap(_ context: CGContext, width: CGFloat, season: ChatSeason, t: Double, dark: Bool, radius: CGFloat) {
        guard width > 48 else { return }
        switch season {
        case .winter: snowBed(context, width: width, t: t, dark: dark, radius: radius)
        case .spring:
            let palette = dark ? [(1.0, 0.76, 0.84), (1.0, 0.87, 0.92), (0.96, 0.64, 0.76)] : [(0.94, 0.54, 0.68), (0.97, 0.69, 0.79), (0.88, 0.44, 0.60)]
            let spots: [(u: CGFloat, angle: Double, scale: CGFloat, tone: Int)] = [
                (0.08, -0.35, 4.4, 0), (0.12, 0.42, 3.6, 1), (0.36, -0.18, 4.0, 2), (0.64, 0.28, 4.3, 0),
                (0.84, -0.45, 4.6, 1), (0.89, 0.32, 3.9, 2), (0.93, -0.12, 3.4, 0),
            ]
            for spot in spots {
                let tone = palette[spot.tone]
                context.saveGState()
                context.translateBy(x: 14 + spot.u * max(width - 28, 1), y: rimY - 1.2)
                context.rotate(by: CGFloat(spot.angle))
                context.scaleBy(x: 1.15, y: 0.58)
                FX.fill(context, petalPath(spot.scale, sx: 0.9, sy: 0.4, cx: 0.65, cy: 0.5), fxColor(tone.0, tone.1, tone.2, 0.92))
                context.restoreGState()
            }
        case .summer:
            let gold = dark ? (1.0, 0.88, 0.54) : (0.94, 0.72, 0.22)
            let line = CGMutablePath()
            line.move(to: CGPoint(x: 18, y: rimY))
            line.addLine(to: CGPoint(x: max(width - 18, 19), y: rimY))
            context.saveGState()
            context.addPath(line)
            context.setLineWidth(2)
            context.setLineCap(.round)
            context.replacePathWithStrokedPath()
            context.clip()
            let edge = CGGradient(colorsSpace: FXGradients.space,
                                  colors: [fxColor(gold.0, gold.1, gold.2, 0), fxColor(gold.0, gold.1, gold.2, dark ? 0.55 : 0.62),
                                           fxColor(gold.0, gold.1, gold.2, dark ? 0.72 : 0.75), fxColor(gold.0, gold.1, gold.2, 0)] as CFArray,
                                  locations: [0, 0.55, 0.82, 1])!
            context.drawLinearGradient(edge, start: CGPoint(x: 18, y: rimY), end: CGPoint(x: width - 18, y: rimY), options: [])
            context.restoreGState()
        case .autumn:
            let palette = dark ? [(0.92, 0.47, 0.22), (0.95, 0.71, 0.24), (0.85, 0.32, 0.24), (0.88, 0.56, 0.24)]
                               : [(0.82, 0.36, 0.14), (0.84, 0.58, 0.14), (0.74, 0.24, 0.18), (0.78, 0.46, 0.16)]
            let spots: [(u: CGFloat, angle: Double, scale: CGFloat, tone: Int)] = [
                (0.07, -0.32, 5.2, 0), (0.11, 0.36, 4.3, 1), (0.48, -0.22, 4.6, 2), (0.83, 0.26, 5.0, 3), (0.88, -0.40, 4.8, 0), (0.93, 0.18, 4.0, 1),
            ]
            for spot in spots {
                let tone = palette[spot.tone]
                context.saveGState()
                context.translateBy(x: 14 + spot.u * max(width - 28, 1), y: rimY - 1.4)
                context.rotate(by: CGFloat(spot.angle))
                context.scaleBy(x: 1.25, y: 0.56)
                FX.fill(context, leafPath(spot.scale), fxColor(tone.0, tone.1, tone.2, 0.92))
                context.restoreGState()
            }
        }
    }

    private static func snowBed(_ context: CGContext, width w: CGFloat, t: Double, dark: Bool, radius: CGFloat) {
        let inset: CGFloat = min(8.0, w * 0.06)
        let span = max(w - inset * 2, 1)
        let steps = max(48, min(140, Int(span / 6)))
        func drop(_ x: CGFloat) -> CGFloat { ChatSeasonalSnowGeometry.cornerDrop(x: x, width: w, radius: radius) }
        typealias G = ChatSeasonalSnowGeometry

        // 1. The rear drift ridge.
        let back = CGMutablePath()
        let backStart = inset + span * 0.02
        back.move(to: CGPoint(x: backStart, y: rimY + drop(backStart) + 1))
        for i in 0...steps {
            let u = CGFloat(i) / CGFloat(steps), x = inset + u * span
            back.addLine(to: CGPoint(x: x, y: rimY + drop(x) - G.backCrestHeight(u: u)))
        }
        let backEnd = inset + span * 0.98
        back.addLine(to: CGPoint(x: backEnd, y: rimY + drop(backEnd) + 1))
        back.closeSubpath()
        let backFill = dark
            ? CGGradient(colorsSpace: FXGradients.space, colors: [fxColor(0.84, 0.91, 0.99, 0.68), fxColor(0.66, 0.78, 0.94, 0.45)] as CFArray, locations: [0, 1])!
            : CGGradient(colorsSpace: FXGradients.space, colors: [fxColor(0.86, 0.92, 0.99, 0.85), fxColor(0.72, 0.83, 0.95, 0.68)] as CFArray, locations: [0, 1])!
        FX.linear(context, back, backFill, from: CGPoint(x: w / 2, y: 2), to: CGPoint(x: w / 2, y: rimY + 2))

        // 2. The soft shadow the bed casts on the rim.
        let shadow = CGMutablePath()
        for i in 0...steps {
            let u = CGFloat(i) / CGFloat(steps), x = inset + u * span
            let point = CGPoint(x: x, y: rimY + drop(x) + G.rimOverlap(u: u) - 0.5)
            if i == 0 { shadow.move(to: point) } else { shadow.addLine(to: point) }
        }
        for i in stride(from: steps, through: 0, by: -1) {
            let u = CGFloat(i) / CGFloat(steps), x = inset + u * span
            let taper = G.smoothstep(0.0, 0.06, u) * G.smoothstep(1.0, 0.94, u)
            shadow.addLine(to: CGPoint(x: x, y: rimY + drop(x) + G.rimOverlap(u: u) + 3.8 * taper))
        }
        shadow.closeSubpath()
        let shade = dark ? fxColor(0.0, 0.04, 0.14, 0.42) : fxColor(0.24, 0.40, 0.64, 0.18)
        FX.linear(context, shadow, CGGradient(colorsSpace: FXGradients.space, colors: [shade, shade.copy(alpha: 0)!] as CFArray, locations: [0, 1])!,
                  from: CGPoint(x: w / 2, y: rimY + 1), to: CGPoint(x: w / 2, y: rimY + 6.5))

        // 3. The plush bed and its bright crest.
        let snow = CGMutablePath(), crest = CGMutablePath()
        for i in 0...steps {
            let u = CGFloat(i) / CGFloat(steps), x = inset + u * span
            let d = drop(x)
            let point = CGPoint(x: x, y: rimY + d - G.frontCrestHeight(u: u))
            if i == 0 {
                snow.move(to: CGPoint(x: x, y: rimY + d + 0.4))
                snow.addLine(to: point)
                crest.move(to: point)
            } else {
                snow.addLine(to: point)
                crest.addLine(to: point)
            }
        }
        for i in stride(from: steps, through: 0, by: -1) {
            let u = CGFloat(i) / CGFloat(steps), x = inset + u * span
            snow.addLine(to: CGPoint(x: x, y: rimY + drop(x) + G.rimOverlap(u: u)))
        }
        snow.closeSubpath()
        let bed = dark
            ? CGGradient(colorsSpace: FXGradients.space, colors: [fxColor(1, 1, 1), fxColor(0.94, 0.97, 1.0), fxColor(0.82, 0.89, 0.98), fxColor(0.70, 0.81, 0.95)] as CFArray,
                         locations: [0, 0.46, 0.82, 1])!
            : CGGradient(colorsSpace: FXGradients.space, colors: [fxColor(1, 1, 1), fxColor(0.95, 0.98, 1.0), fxColor(0.83, 0.90, 0.98), fxColor(0.72, 0.83, 0.95)] as CFArray,
                         locations: [0, 0.48, 0.84, 1])!
        FX.linear(context, snow, bed, from: CGPoint(x: w / 2, y: 3), to: CGPoint(x: w / 2, y: rimY + 3.2))
        if !dark { FX.stroke(context, snow, fxColor(0.54, 0.70, 0.88, 0.48), width: 0.65, round: false) }
        FX.stroke(context, crest, fxColor(1, 1, 1, dark ? 0.88 : 0.95), width: 0.8)

        // 4. Icicles off the lip, clustered, each with a slow drip of light.
        let icicles: [(u: CGFloat, length: CGFloat, width: CGFloat, lean: CGFloat)] = [
            (0.305, 10.0, 4.2, 0.5), (0.319, 5.4, 3.0, -0.2), (0.333, 7.6, 3.5, 0.3), (0.555, 6.2, 3.2, -0.4),
            (0.742, 11.0, 4.4, 0.4), (0.758, 6.6, 3.1, 0.6), (0.771, 4.0, 2.4, 0.1),
        ]
        let ice = dark
            ? CGGradient(colorsSpace: FXGradients.space, colors: [fxColor(1, 1, 1, 0.92), fxColor(0.74, 0.86, 1.0, 0.55)] as CFArray, locations: [0, 1])!
            : CGGradient(colorsSpace: FXGradients.space, colors: [fxColor(1, 1, 1), fxColor(0.66, 0.82, 0.97, 0.85)] as CFArray, locations: [0, 1])!
        for (index, icicle) in icicles.enumerated() {
            let x = inset + icicle.u * span
            let top = rimY + drop(x) + G.rimOverlap(u: icicle.u) - 0.6
            let tip = CGPoint(x: x + icicle.lean, y: min(capHeight - 0.5, top + icicle.length))
            let spike = CGMutablePath()
            spike.move(to: CGPoint(x: x - icicle.width / 2, y: top))
            spike.addQuadCurve(to: tip, control: CGPoint(x: x - icicle.width * 0.28, y: top + icicle.length * 0.55))
            spike.addQuadCurve(to: CGPoint(x: x + icicle.width / 2, y: top), control: CGPoint(x: x + icicle.width * 0.30, y: top + icicle.length * 0.5))
            spike.closeSubpath()
            FX.linear(context, spike, ice, from: CGPoint(x: x, y: top), to: tip)
            if !dark { FX.stroke(context, spike, fxColor(0.54, 0.70, 0.88, 0.45), width: 0.5, round: false) }
            let drip = pow(0.5 + 0.5 * sin(t * (0.7 + Double(index) * 0.19) + Double(index) * 2.3), 6)
            FX.fill(context, FX.ellipse(CGPoint(x: tip.x, y: tip.y - 0.4), 0.8), fxColor(1, 1, 1, 0.15 + 0.6 * drip))
        }

        // 5. Glints twinkling along the ridge.
        for (index, u) in ([0.09, 0.18, 0.40, 0.61, 0.70, 0.86] as [CGFloat]).enumerated() {
            let pulse = 0.25 + 0.75 * pow(0.5 + 0.5 * sin(t * (1.1 + Double(index) * 0.27) + Double(index) * 1.9), 2.4)
            let gx = inset + u * span
            let gy = rimY + drop(gx) - G.frontCrestHeight(u: u) + 1.6
            FX.fill(context, FX.ellipse(CGPoint(x: gx, y: gy), 1.15),
                    dark ? fxColor(1, 1, 1, pulse * 0.75) : fxColor(0.46, 0.72, 0.96, pulse * 0.55))
        }
    }

    // MARK: The fir

    /// The fir's box, and how it stands on the composer: its foot `sink`
    /// below the top edge, `trailingInset` from the right.
    static let firSize = CGSize(width: 50, height: 55), firSink: CGFloat = 2, firTrailingInset: CGFloat = 24
    private static let firGrid = CGSize(width: 44, height: 48)

    /// A little cartoon fir in a box of `firSize`, y down.
    static func fir(_ context: CGContext, dark: Bool) {
        context.saveGState()
        context.scaleBy(x: firSize.width / firGrid.width, y: firSize.height / firGrid.height)
        let cx = firGrid.width / 2, base = firGrid.height
        context.translateBy(x: cx, y: base)
        context.rotate(by: -0.05)
        context.translateBy(x: -cx, y: -base)

        let outline = dark ? fxColor(0.05, 0.17, 0.12) : fxColor(0.09, 0.27, 0.18)
        let needles = dark ? [fxColor(0.30, 0.66, 0.45), fxColor(0.18, 0.50, 0.34), fxColor(0.11, 0.36, 0.25)]
                           : [fxColor(0.28, 0.62, 0.40), fxColor(0.17, 0.48, 0.31), fxColor(0.11, 0.36, 0.23)]
        let snowEdge = dark ? fxColor(0.70, 0.80, 0.94, 0.9) : fxColor(0.58, 0.72, 0.88, 0.9)

        let trunk = CGPath(roundedRect: CGRect(x: cx - 2.4, y: base - 8, width: 4.8, height: 8), cornerWidth: 1.2, cornerHeight: 1.2, transform: nil)
        FX.fill(context, trunk, dark ? fxColor(0.44, 0.29, 0.19) : fxColor(0.48, 0.31, 0.19))
        FX.stroke(context, trunk, outline, width: 0.9, round: false)

        func tier(top: CGFloat, bottom: CGFloat, halfWidth: CGFloat, scallops: Int) -> CGPath {
            let p = CGMutablePath()
            let shelf = bottom - 1.5
            p.move(to: CGPoint(x: cx, y: top))
            p.addQuadCurve(to: CGPoint(x: cx + halfWidth, y: shelf), control: CGPoint(x: cx + halfWidth * 0.36, y: top + (bottom - top) * 0.64))
            let step = 2 * halfWidth / CGFloat(scallops)
            for i in 0..<scallops {
                let x0 = cx + halfWidth - CGFloat(i) * step, x1 = x0 - step
                p.addQuadCurve(to: CGPoint(x: x1, y: shelf), control: CGPoint(x: (x0 + x1) / 2, y: bottom + 2.2))
            }
            p.addQuadCurve(to: CGPoint(x: cx, y: top), control: CGPoint(x: cx - halfWidth * 0.36, y: top + (bottom - top) * 0.64))
            p.closeSubpath()
            return p
        }
        func drape(top: CGFloat, drapeY: CGFloat, halfWidth: CGFloat) -> CGPath {
            let p = CGMutablePath()
            let left = cx - halfWidth - 2, right = cx + halfWidth + 2
            p.move(to: CGPoint(x: left, y: top - 3))
            p.addLine(to: CGPoint(x: right, y: top - 3))
            p.addLine(to: CGPoint(x: right, y: drapeY - 0.8))
            let drips = 5
            let step = (right - left) / CGFloat(drips)
            for i in 0..<drips {
                let x0 = right - CGFloat(i) * step, x1 = x0 - step
                p.addQuadCurve(to: CGPoint(x: x1, y: drapeY - 0.8), control: CGPoint(x: (x0 + x1) / 2, y: drapeY + (i % 2 == 0 ? 2.6 : 1.4)))
            }
            p.closeSubpath()
            return p
        }
        let tiers: [(top: CGFloat, bottom: CGFloat, halfWidth: CGFloat, scallops: Int, drapeY: CGFloat)] = [
            (21, base - 6, 15.5, 4, 37.2), (12, 34, 12.0, 3, 27.2), (4, 24, 8.5, 3, 13.0),
        ]
        let green = CGGradient(colorsSpace: FXGradients.space, colors: needles as CFArray, locations: [0, 0.5, 1])!
        let snowFill = CGGradient(colorsSpace: FXGradients.space,
                                  colors: [fxColor(1, 1, 1), dark ? fxColor(0.86, 0.92, 1.0) : fxColor(0.90, 0.95, 1.0)] as CFArray, locations: [0, 1])!
        for t in tiers {
            let body = tier(top: t.top, bottom: t.bottom, halfWidth: t.halfWidth, scallops: t.scallops)
            FX.linear(context, body, green, from: CGPoint(x: cx - t.halfWidth, y: t.top), to: CGPoint(x: cx + t.halfWidth, y: t.bottom))
            context.saveGState()
            context.addPath(body)
            context.clip()
            let snow = drape(top: t.top, drapeY: t.drapeY, halfWidth: t.halfWidth)
            FX.linear(context, snow, snowFill, from: CGPoint(x: cx, y: t.top), to: CGPoint(x: cx, y: t.drapeY + 2))
            FX.stroke(context, snow, snowEdge, width: 0.7, round: false)
            context.restoreGState()
            FX.stroke(context, body, outline, width: 1.0)
        }

        let mound = CGMutablePath()
        mound.move(to: CGPoint(x: cx - 21, y: base + 1))
        mound.addCurve(to: CGPoint(x: cx + 2, y: base - 10), control1: CGPoint(x: cx - 14, y: base - 4), control2: CGPoint(x: cx - 9, y: base - 10))
        mound.addCurve(to: CGPoint(x: cx + 21, y: base + 1), control1: CGPoint(x: cx + 10, y: base - 10), control2: CGPoint(x: cx + 15, y: base - 4))
        mound.closeSubpath()
        let moundFill = CGGradient(colorsSpace: FXGradients.space,
                                   colors: [fxColor(1, 1, 1), dark ? fxColor(0.82, 0.89, 0.98) : fxColor(0.86, 0.92, 0.99)] as CFArray, locations: [0, 1])!
        FX.linear(context, mound, moundFill, from: CGPoint(x: cx, y: base - 10), to: CGPoint(x: cx, y: base))
        if !dark { FX.stroke(context, mound, fxColor(0.54, 0.70, 0.88, 0.48), width: 0.65, round: false) }

        let puff = CGPath(ellipseIn: CGRect(x: cx - 2.6, y: 2.4, width: 5.2, height: 4.2), transform: nil)
        FX.fill(context, puff, fxColor(1, 1, 1))
        FX.stroke(context, puff, outline.copy(alpha: 0.85) ?? outline, width: 0.8, round: false)
        FX.fill(context, CGPath(ellipseIn: CGRect(x: cx - 5.2, y: 16.2, width: 1.6, height: 1.6), transform: nil), fxColor(1, 1, 1, 0.95))
        context.restoreGState()
    }
}
