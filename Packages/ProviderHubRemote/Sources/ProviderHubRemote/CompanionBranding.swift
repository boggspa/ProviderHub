import os
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct CompanionPresentation: Equatable {
    var provider: String
    var label: String
    var shortCode: String
    var accentHex: String
    var logo: RemoteValue
    var accent: Color { CompanionTheme.accent(accentHex) }

    init(_ value: RemoteValue, fallback: String = "Assistant") {
        provider = value["displayProvider"].text
        label = value["modelLabel"].text.isEmpty ? fallback : value["modelLabel"].text
        shortCode = value["shortCode"].text.isEmpty ? "" : value["shortCode"].text
        accentHex = value["accent"].text
        logo = value["logo"]
    }
}

enum CompanionBranding {
    #if SWIFT_PACKAGE
    static let bundle = Bundle.module
    #else
    static let bundle = Bundle.main
    #endif
    static let catalogue: RemoteValue = {
        guard let url = bundle.url(forResource: "provider_branding", withExtension: "json"),
              let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(RemoteValue.self, from: data) else { return .null }
        return value
    }()

    /// What has been looked up in one catalogue. The transcript asks for each
    /// row it draws, and a catalogue can hold hundreds of models.
    private struct Lookups {
        var models: [RemoteValue] = []
        var rows: [String: RemoteValue] = [:]
        var found: [String: CompanionPresentation] = [:]
    }
    /// The Mac's catalogue, and the bundled one for a caller that has none.
    /// Locked because the model asks too, from outside any view.
    private static let lookups = OSAllocatedUnfairLock(uncheckedState: (sent: Lookups(), bundled: Lookups()))

    static func presentation(route: String, label: String = "Assistant", models: [RemoteValue] = []) -> CompanionPresentation {
        lookups.withLockUnchecked { lookups in
            if models.isEmpty { return find(route, label, in: &lookups.bundled) }
            // The same array shares its storage, so this rarely compares any row.
            if lookups.sent.models != models {
                lookups.sent = Lookups(models: models, rows: Dictionary(models.map { ($0["route"].text, $0) }, uniquingKeysWith: { first, _ in first }))
            }
            return find(route, label, in: &lookups.sent)
        }
    }

    private static func find(_ route: String, _ label: String, in lookups: inout Lookups) -> CompanionPresentation {
        let key = route + "\u{1F}" + label
        if let found = lookups.found[key] { return found }
        let made = make(route, label, row: lookups.rows[route])
        if lookups.found.count >= 512 { lookups.found.removeAll() }
        lookups.found[key] = made
        return made
    }

    private static func make(_ route: String, _ label: String, row: RemoteValue?) -> CompanionPresentation {
        if let row, row["presentation"] != .null {
            return CompanionPresentation(row["presentation"], fallback: row["label"].text)
        }
        let provider = String(route.split(separator: "/").first ?? "")
        let model = route.split(separator: "/", maxSplits: 1).dropFirst().first.map(String.init) ?? route
        var key = provider
        for rule in catalogue["modelBrandOverrides"].rows where rule["runtimeProvider"].text == provider {
            if rule["needles"].rows.contains(where: { model.lowercased().contains($0.text.lowercased()) }) {
                key = rule["providerClass"].text; break
            }
        }
        var value = catalogue["providers"][key].object
        let hue = value["hueKey"]?.text ?? key
        let canonical = catalogue["accentAliases"][hue].text
        value["accent"] = catalogue["accents"][canonical.isEmpty ? hue : canonical]
        value["modelLabel"] = .string(label)
        return CompanionPresentation(.object(value), fallback: label)
    }

    /// A provider's picture and its width over its height.
    typealias Artwork = (image: Image, ratio: CGFloat)
    /// The app's own files, each read and decoded once. A picture read again
    /// for every row that shows it is also decoded and kept again for each.
    @MainActor private static var pictures: [String: Artwork?] = [:]

    @MainActor static func artwork(_ file: String) -> Artwork? {
        if let known = pictures[file] { return known }
        let picture = load(file)
        pictures[file] = .some(picture)
        return picture
    }

    private static func load(_ file: String) -> Artwork? {
        guard file.hasPrefix("provider-logos/provider-logo-"), !file.contains(".."), file.hasSuffix(".png"),
              let url = bundle.resourceURL?.appendingPathComponent(file) else { return nil }
        #if os(iOS)
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        return (Image(uiImage: image), image.size.width / max(1, image.size.height))
        #else
        guard let image = NSImage(contentsOf: url) else { return nil }
        return (Image(nsImage: image), image.size.width / max(1, image.size.height))
        #endif
    }
}

/// Uses the desktop's exact PNGs, variant selection, crop and template rules.
struct CompanionProviderMark: View {
    @Environment(\.colorScheme) private var colorScheme
    let presentation: CompanionPresentation
    var size: CGFloat = 15
    var body: some View {
        Group {
            if let image = artwork {
                let ratio = presentation.logo["leadingMarkAspectRatio"].number ?? presentation.logo["trailingMarkAspectRatio"].number
                let scale = presentation.logo["scale"].number ?? 1
                Group {
                    if let ratio {
                        let height = size / max(ratio, 1)
                        image.image.resizable().renderingMode(presentation.logo["template"].flag ? .template : .original)
                            .frame(width: height * image.ratio, height: height)
                            .frame(width: height * ratio, height: height, alignment: presentation.logo["leadingMarkAspectRatio"] != .null ? .leading : .trailing)
                            .clipped()
                    } else {
                        image.image.resizable().renderingMode(presentation.logo["template"].flag ? .template : .original).scaledToFit()
                    }
                }
                .foregroundStyle(presentation.logo["tint"].text == "accent" ? presentation.accent : CompanionTheme.ink)
                .scaleEffect(scale)
            } else {
                if presentation.shortCode.isEmpty {
                    Image(systemName: "sparkle").font(.system(size: max(9, size - 2))).foregroundStyle(CompanionTheme.secondary)
                } else {
                    Text(presentation.shortCode).font(.system(size: size * 0.4, weight: .bold, design: .rounded)).foregroundStyle(presentation.accent)
                }
            }
        }.frame(width: size, height: size).accessibilityLabel(presentation.provider)
    }
    @MainActor private var artwork: CompanionBranding.Artwork? {
        let logo = presentation.logo
        return CompanionBranding.artwork(colorScheme == .dark && !logo["dark"].text.isEmpty ? logo["dark"].text : logo["light"].text)
    }
}

/// Provider Hub's own mark: the app icon's ghost and fan-out glyph on its
/// tile, drawn from the icon's vector paths (Source/AppIcon.svg, in the
/// tile's 848-unit space) so it is sharp at any size.
struct CompanionBrandMark: View {
    var size: CGFloat = 72

    private static let ghost = ChatToolGlyph.svg(["M56 30H80L92 36L98 48V84H92L86 90L80 84L74 96L68 84L56 96L50 84H38V48L44 36Z",
        "M50 84V104", "M68 84V104", "M86 90V104", "M51 54H61V68H51Z", "M75 54H85V68H75Z"])
        .applying(CGAffineTransform(a: 7.45, b: 0, c: 0, d: 7.45, tx: -106, ty: -96))
    private static let hub = CGAffineTransform(a: 0.5833, b: 0, c: 0, d: 0.5833, tx: 463, ty: 453)
    private static let spokes = ChatToolGlyph.svg(["M300 246V138M346 272l94-54M346 328l94 54M300 354v108M254 328l-94 54M254 272l-94-54"],
        circles: [(300, 300, 54)]).applying(hub)
    private static let nodes = ChatToolGlyph.svg(["M214 214c48-48 124-48 172 0"],
        circles: [(300, 104, 34), (476, 198, 34), (476, 402, 34), (300, 496, 34), (124, 402, 34), (124, 198, 34)]).applying(hub)

    var body: some View {
        Canvas { context, canvas in
            context.scaleBy(x: canvas.width / 848, y: canvas.height / 848)
            let shades = ["#30333B", "#20232A", "#14171E", "#493323", "#20232B"].map(CompanionTheme.accent)
            let accent = CompanionTheme.accent("#FFB276"), badge = CGRect(x: 480, y: 470, width: 316, height: 316)
            context.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: 848, height: 848), cornerRadius: 198, style: .continuous),
                with: .linearGradient(Gradient(stops: [.init(color: shades[0], location: 0), .init(color: shades[1], location: 0.54), .init(color: shades[2], location: 1)]),
                                      startPoint: .zero, endPoint: CGPoint(x: 721, y: 848)))
            context.stroke(Path(roundedRect: CGRect(x: 2, y: 2, width: 844, height: 844), cornerRadius: 196, style: .continuous),
                with: .color(.white.opacity(0.14)), lineWidth: 3)
            // The ghost keeps clear of the badge that overlaps its corner.
            var behind = context
            behind.clip(to: Path(ellipseIn: badge.insetBy(dx: -11, dy: -11)), options: .inverse)
            behind.stroke(Self.ghost, with: .color(CompanionTheme.accent("#EDF3FA")), style: StrokeStyle(lineWidth: 24.2, lineCap: .round, lineJoin: .round))
            context.fill(Path(ellipseIn: badge), with: .linearGradient(Gradient(colors: [shades[3], shades[4]]),
                startPoint: badge.origin, endPoint: CGPoint(x: badge.minX + 253, y: badge.maxY)))
            context.stroke(Path(ellipseIn: badge.insetBy(dx: 1.5, dy: 1.5)), with: .color(accent.opacity(0.28)), lineWidth: 2)
            context.stroke(Self.spokes, with: .color(accent), style: StrokeStyle(lineWidth: 16.9, lineCap: .round, lineJoin: .round))
            context.stroke(Self.nodes, with: .color(accent), style: StrokeStyle(lineWidth: 14, lineCap: .round, lineJoin: .round))
        }.frame(width: size, height: size)
            .accessibilityElement().accessibilityLabel("Provider Hub").accessibilityAddTraits(.isImage)
    }
}

extension RemoteValue {
    var number: Double? { if case .number(let value) = self { return value }; return nil }
}
