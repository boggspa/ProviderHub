import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ChatVisualEvidence: Decodable {
    struct Summary: Decodable {
        let verdict: String
        let fail, warn, info: Int
        let incomplete: Bool?
    }
    struct Finding: Decodable {
        let severity, code, subject, message: String
        let fix: String?

        enum Filter {
            case subject(String), code(String)
            var value: String {
                switch self { case .subject(let value), .code(let value): value }
            }
            func matches(_ finding: Finding) -> Bool {
                switch self {
                case .subject(let subject): finding.subject == subject
                case .code(let code): finding.code == code
                }
            }
        }
    }
    struct Delta: Decodable {
        struct Problem: Decodable { let code, subject: String }
        let new, fixed: [Problem]
        let remaining: Int
        let worse, notRechecked, notInBaseline: [Problem]?
    }
    struct Asset: Decodable { let name: String }
    struct Mesh: Decodable { let triangles, materials: Int? }
    struct Workflow: Decodable { let stage: String?; let profiles: [String]? }
    struct Inputs: Decodable { let fingerprint: String }
    struct ToolState: Decodable { let versioned, modified: Bool?; let commit: String? }
    struct Gap: Decodable { let what: String }
    struct Files: Decodable { let sheets, topologySheets, textureSheets: [String]? }
    struct Sheet: Identifiable {
        let kind, name: String
        var id: String { name }
    }

    let tool, command, version: String
    let asset: Asset?
    let mesh: Mesh?
    let workflow: Workflow?
    let inputs: Inputs?
    let toolState: ToolState?
    let madeAt: String?
    let summary: Summary
    let findings: [Finding]
    let incomplete: [Gap]?
    let baseline: Delta?
    private let files: Files?

    var partial: Bool {
        summary.verdict == "INCOMPLETE" || summary.incomplete == true || incomplete?.isEmpty == false
    }
    var verdict: String { partial && summary.verdict == "CLEAN" ? "INCOMPLETE" : summary.verdict }

    /// Keep qualifications beside the verdict even when the source details are closed.
    var toolWarnings: [String] {
        var warnings: [String] = []
        if toolState?.modified == true { warnings.append("Verification tool modified") }
        if toolState?.versioned != true || toolState?.commit?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            warnings.append("No versioned tool recorded")
        }
        return warnings
    }

    var isRigExport: Bool {
        guard command == "rig", let name = asset?.name else { return false }
        return ["glb", "gltf", "fbx"].contains((name as NSString).pathExtension.lowercased())
    }

    var sheetKind: String? {
        switch command {
        case "check": "Views"
        case "textures": "Textures"
        case "stack": "Stack"
        case "edits": "Edits"
        case "fields": "Fields"
        case "rig": "Rig"
        default: nil
        }
    }

    var sheets: [Sheet] {
        guard let kind = sheetKind else { return [] }
        let groups = [(kind, files?.sheets), ("Topology", files?.topologySheets), ("Textures", files?.textureSheets)]
        var seen = Set<String>()
        return groups.flatMap { kind, names in
            (names ?? []).prefix(64).compactMap { name -> Sheet? in
                guard seen.insert(name).inserted else { return nil }
                return Sheet(kind: kind, name: name)
            }
        }
    }

    static func suggestions<S: Sequence>(in outputs: S, workspace: String) -> [URL] where S.Element == String {
        guard workspace.hasPrefix("/") else { return [] }
        let root = workspace.hasSuffix("/") ? workspace : workspace + "/"
        var urls: [URL] = []
        for output in outputs.prefix(32) {
            let tail = String(decoding: output.utf8.suffix(8192), as: UTF8.self)
            for line in tail.split(whereSeparator: \.isNewline).reversed() {
                let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                guard fields.count == 2, fields[0] == "report" else { continue }
                let path = fields[1].trimmingCharacters(in: .whitespaces)
                guard path.hasPrefix(root), path.hasSuffix("/report.json"), !path.contains("/../"),
                      path.utf8.count <= 1024, path.rangeOfCharacter(from: .controlCharacters) == nil else { continue }
                let url = URL(fileURLWithPath: path, isDirectory: false)
                if !urls.contains(url) { urls.append(url) }
                if urls.count == 6 { return urls }
            }
        }
        return urls
    }
}

/// What a check came to, as its row says it.
enum ChatCheckResult: Equatable {
    case report(verdict: String, fail: Int, warn: Int)
    /// No report, or only one from before this run.
    case missing
    case unreadable

    var text: String? {
        switch self {
        case .report("FAIL", let fail, _): fail == 1 ? "1 problem" : "\(fail) problems"
        case .report("WARN", _, let warn): warn == 1 ? "1 warning" : "\(warn) warnings"
        case .report(let verdict, _, _): verdict.capitalized
        case .unreadable: "Can’t read report"
        case .missing: nil
        }
    }
}

actor ChatEvidenceReader {
    static let shared = ChatEvidenceReader()
    private var results: [URL: (changed: Date, result: ChatCheckResult)] = [:]

    /// The verdict in a run's report. A report older than the run belongs to an
    /// earlier one, so it says nothing about this run.
    func result(at url: URL, since start: Double? = nil) -> ChatCheckResult {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { results[url] = nil; return .missing }
        let changed = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        if let start, changed.timeIntervalSince1970 < start - 1 { return .missing }
        if let known = results[url], known.changed == changed { return known.result }
        let result: ChatCheckResult
        if let report = try? report(at: url) {
            result = .report(verdict: report.verdict, fail: report.summary.fail, warn: report.summary.warn)
        } else { result = .unreadable }
        results[url] = (changed, result)
        return result
    }

    enum Failure: LocalizedError {
        case unreadable, tooLarge, invalidReport, invalidSheet
        var errorDescription: String? {
            switch self {
            case .unreadable: "Can’t read this local file. Check that it exists and isn’t a symlink."
            case .tooLarge: "File exceeds the preview limit (8 MiB per report, 20 MiB per sheet)."
            case .invalidReport: "Choose a visual-verify report.json or its output folder. The report may be incomplete or unsupported."
            case .invalidSheet: "Can’t preview this sheet. Expected a PNG in the report folder, up to 16 megapixels and 8,192 pixels per side."
            }
        }
    }

    func report(at url: URL) throws -> ChatVisualEvidence {
        guard url.lastPathComponent == "report.json" else { throw Failure.invalidReport }
        let data = try read(url, limit: 8 << 20)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let report = try? decoder.decode(ChatVisualEvidence.self, from: data),
              report.tool == "visual-verify", report.sheetKind != nil,
              report.summary.fail == report.findings.filter({ $0.severity == "FAIL" }).count,
              report.summary.warn == report.findings.filter({ $0.severity == "WARN" }).count,
              report.summary.info == report.findings.filter({ $0.severity == "INFO" }).count,
              report.findings.allSatisfy({ ["FAIL", "WARN", "INFO", "PASS"].contains($0.severity) }) else { throw Failure.invalidReport }
        let expected = report.summary.fail > 0 ? "FAIL" : report.summary.warn > 0 ? "WARN" : report.partial ? "INCOMPLETE" : "CLEAN"
        guard report.verdict == expected else { throw Failure.invalidReport }
        return report
    }

    func image(_ name: String, beside report: URL) throws -> CGImage {
        guard name.utf8.count <= 512, name.hasSuffix(".png"), !name.contains("\\"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw Failure.invalidSheet }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || (parts.count == 3 && parts.first == "sheets"),
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }) else {
            throw Failure.invalidSheet
        }
        let data = try read(report.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false), limit: 20 << 20)
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              data.suffix(8).elementsEqual([73, 69, 78, 68, 174, 66, 96, 130]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_000_000,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw Failure.invalidSheet }
        return image
    }

    private func read(_ url: URL, limit: Int) throws -> Data {
        try Task.checkCancellation()
        guard url.isFileURL, (url.host ?? "").isEmpty, !url.path.utf8.contains(0) else { throw Failure.unreadable }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw Failure.unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { throw Failure.unreadable }
        guard metadata.st_size <= limit else { throw Failure.tooLarge }
        guard let bytes = try file.read(upToCount: limit + 1), bytes.count == metadata.st_size else { throw Failure.unreadable }
        return bytes
    }
}
