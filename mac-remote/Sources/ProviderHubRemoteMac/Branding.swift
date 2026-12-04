import AppKit
import ProviderHubRemoteCore

/// The Mac app's own logos and branding catalogue. build.sh puts them in the
/// bundle from Source/ (the logos as an asset catalogue, the catalogue as its
/// JSON file), so the repository holds one copy of each.
enum Resources {
    /// The app bundle's Resources, when this is running from the built app.
    static let bundled: URL? = {
        guard let url = Bundle.main.resourceURL else { return nil }
        return [url, url.appendingPathComponent("worker")].first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("provider_branding.json").path)
        }
    }()

    /// The repository's Source folder, for a binary run straight from
    /// `swift build` output and for the tests, which have no bundle. It is
    /// found by walking up from where the binary sits, then from the working
    /// directory, for a build kept outside the repository (CI's scratch path),
    /// so no build machine's path is compiled into the app.
    static let source: URL? = {
        guard bundled == nil else { return nil }
        let starts = [Bundle(for: InlineGlyph.self).bundleURL, URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)]
        return starts.lazy.compactMap(sourceFolder(above:)).first
    }()

    /// The nearest Source folder holding the branding catalogue, from `start` up.
    static func sourceFolder(above start: URL) -> URL? {
        var url = start.standardizedFileURL
        for _ in 0..<12 {
            let candidate = url.appendingPathComponent("Source")
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("provider_branding.json").path) { return candidate }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }
        return nil
    }

    static var branding: URL? { (bundled ?? source)?.appendingPathComponent("provider_branding.json") }

    /// The app's own icon, for the pairing view.
    static var appIcon: NSImage? {
        (bundled ?? source).flatMap { NSImage(contentsOf: $0.appendingPathComponent("AppIcon.icns")) }
    }
}

extension RemoteValue {
    var number: Double? { if case .number(let value) = self { return value }; return nil }
}

/// How one route looks: its provider, label, accent and logo rules.
struct Presentation: Equatable {
    var provider: String
    var label: String
    var shortCode: String
    var accentHex: String
    var logo: RemoteValue
    var accent: NSColor { Theme.accent(accentHex) }

    init(_ value: RemoteValue, fallback: String = "Assistant") {
        provider = value["displayProvider"].text
        label = value["modelLabel"].text.isEmpty ? fallback : value["modelLabel"].text
        shortCode = value["shortCode"].text
        accentHex = value["accent"].text
        logo = value["logo"]
    }

    /// Everything that changes how the mark draws, for caching.
    var markKey: String {
        [logo["light"].text, logo["dark"].text, shortCode, accentHex, logo["template"].flag ? "t" : "", logo["tint"].text,
         String(logo["scale"].number ?? 1), String(logo["leadingMarkAspectRatio"].number ?? 0),
         String(logo["trailingMarkAspectRatio"].number ?? 0)].joined(separator: "|")
    }
}

/// Route to provider label, accent and logo, resolved exactly as the iOS
/// companion's CompanionBranding does: the host's own presentation for a
/// catalogued model first, then the bundled catalogue by runtime provider,
/// with its model overrides (an Ollama route running Qwen wears Alibaba's mark).
enum Branding {
    static let catalogue: RemoteValue = {
        guard let url = Resources.branding, let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(RemoteValue.self, from: data) else { return .null }
        return value
    }()

    static func presentation(route: String, label: String = "Assistant", models: [RemoteValue] = []) -> Presentation {
        guard let row = models.first(where: { $0["route"].text == route }), row["presentation"] != .null else {
            return catalogued(route: route, label: label)
        }
        return checked(Presentation(row["presentation"], fallback: row["label"].text), route: route, label: label)
    }

    /// A connection's mark, for a picker's provider rail: the host's own look
    /// for the connection, or the catalogue's for its runtime provider.
    static func connection(_ value: RemoteValue, id: String, label: String) -> Presentation {
        value == .null ? catalogued(route: id + "/", label: label) : checked(Presentation(value, fallback: label), route: id + "/", label: label)
    }

    /// A host on an older catalogue may name artwork that has since been
    /// retired. This app draws only what its own catalogue names, so such a
    /// route wears this app's mark for its provider instead.
    private static func checked(_ sent: Presentation, route: String, label: String) -> Presentation {
        var sent = sent
        let files = [sent.logo["light"].text, sent.logo["dark"].text].filter { !$0.isEmpty }
        if !files.allSatisfy({ logoFiles.contains($0) }) { sent.logo = catalogued(route: route, label: label).logo }
        return sent
    }

    /// The bundled catalogue's look for a route, by its runtime provider.
    private static func catalogued(route: String, label: String) -> Presentation {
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
        return Presentation(.object(value), fallback: label)
    }

    /// "provider/model|account" is a picker choice; its route is the first part.
    static func route(ofChoice choice: String) -> String { String(choice.split(separator: "|").first ?? "") }

    /// Every logo file the catalogue names, light and on-dark variants alike.
    /// These are the only artwork the app bundles and the only artwork it draws.
    static let logoFiles: Set<String> = {
        var files = Set<String>()
        for provider in catalogue["providers"].object.values {
            for variant in ["light", "dark"] where !provider["logo"][variant].text.isEmpty { files.insert(provider["logo"][variant].text) }
        }
        return files
    }()
}

/// The provider mark, drawn with the desktop's rules: the on-dark variant in a
/// dark window, a wordmark cropped to its leading or trailing mark, a template
/// tinted with the ink or the accent, and the short code when there is no art.
enum ProviderMark {
    private static var images: [String: NSImage] = [:]
    private static var tinted: [String: NSImage] = [:]

    /// The asset a branding path names: "provider-logos/provider-logo-x.png" is "provider-logo-x".
    static func assetName(_ file: String) -> String? {
        guard file.hasPrefix("provider-logos/provider-logo-"), !file.contains(".."), file.hasSuffix(".png") else { return nil }
        return ((file as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    /// The bundle carries the logos in its asset catalogue. A binary run from
    /// `swift build` output has no catalogue and reads the repository's PNG.
    static func artwork(_ file: String) -> NSImage? {
        guard Branding.logoFiles.contains(file), let name = assetName(file) else { return nil }
        if let known = images[file] { return known }
        guard let image = NSImage(named: name) ?? (Resources.bundled ?? Resources.source).flatMap({ NSImage(contentsOf: $0.appendingPathComponent(file)) }) else { return nil }
        images[file] = image
        return image
    }

    private static func template(_ image: NSImage, file: String, color: NSColor) -> NSImage {
        let resolved = color.usingColorSpace(.sRGB) ?? color
        let key = file + String(format: "|%.3f|%.3f|%.3f", resolved.redComponent, resolved.greenComponent, resolved.blueComponent)
        if let known = tinted[key] { return known }
        let result = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            resolved.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        tinted[key] = result
        return result
    }

    static func draw(_ presentation: Presentation, in rect: NSRect) {
        let logo = presentation.logo
        let file = Theme.isDark && !logo["dark"].text.isEmpty ? logo["dark"].text : logo["light"].text
        guard var image = artwork(file) else { return drawCode(presentation, in: rect) }
        if logo["template"].flag {
            image = template(image, file: file, color: logo["tint"].text == "accent" ? presentation.accent : Theme.ink)
        }
        let size = min(rect.width, rect.height)
        let ratio = image.size.width / max(1, image.size.height)
        var target: NSRect, clip: NSRect
        if let crop = logo["leadingMarkAspectRatio"].number ?? logo["trailingMarkAspectRatio"].number {
            let height = size / CGFloat(max(crop, 1)), width = height * CGFloat(crop)
            clip = NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
            let full = height * ratio
            target = NSRect(x: logo["leadingMarkAspectRatio"] != .null ? clip.minX : clip.maxX - full, y: clip.minY, width: full, height: height)
        } else {
            let fitted = ratio >= 1 ? NSSize(width: size, height: size / ratio) : NSSize(width: size * ratio, height: size)
            target = NSRect(x: rect.midX - fitted.width / 2, y: rect.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
            clip = target
        }
        let scale = CGFloat(logo["scale"].number ?? 1)
        func scaled(_ value: NSRect) -> NSRect {
            NSRect(x: rect.midX + (value.minX - rect.midX) * scale, y: rect.midY + (value.minY - rect.midY) * scale,
                   width: value.width * scale, height: value.height * scale)
        }
        target = scaled(target); clip = scaled(clip)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: clip).addClip()
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                   hints: [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)])
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func drawCode(_ presentation: Presentation, in rect: NSRect) {
        let size = min(rect.width, rect.height)
        guard !presentation.shortCode.isEmpty else {
            let symbol = Symbols.tinted("sparkles", size: max(9, size - 3), color: Theme.secondaryInk)
            let fitted = NSRect(x: rect.midX - symbol.size.width / 2, y: rect.midY - symbol.size.height / 2,
                                width: symbol.size.width, height: symbol.size.height)
            symbol.draw(in: fitted, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        let base = NSFont.systemFont(ofSize: max(6, size * 0.42), weight: .bold)
        let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: base.pointSize) } ?? base
        let text = NSAttributedString(string: presentation.shortCode, attributes: [.font: font, .foregroundColor: presentation.accent])
        let bounds = text.size()
        text.draw(at: NSPoint(x: rect.midX - bounds.width / 2, y: rect.midY - bounds.height / 2))
    }

    /// The mark as an image, for menu items and buttons.
    static func image(_ presentation: Presentation, size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            draw(presentation, in: rect)
            return true
        }
    }
}

extension RemoteChat {
    var displayModel: String { modelLabel.flatMap { $0.isEmpty ? nil : $0 } ?? "Assistant" }
    var providerAccent: NSColor { Theme.accent(accent ?? "") }
}
