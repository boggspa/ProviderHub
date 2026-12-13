"""Exercise the desktop evidence reader and SwiftUI pane with local fixtures."""
import json
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

SOURCE = Path(__file__).resolve().parent


def png(width, height):
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    pixels = (b"\0" + b"\x78\x45\xf0" * width) * height
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


def fixtures(root):
    problem = {"code": "TOPO_OPEN", "subject": "outer shell", "severity": "WARN",
               "message": "An unexpected opening", "fix": "Review boundary edges"}
    summary = {"verdict": "WARN", "fail": 0, "warn": 1, "info": 0, "incomplete": True}
    report = {"tool": "visual-verify", "command": "check", "version": "0.3.0",
              "asset": {"name": "Test shell"}, "mesh": {"triangles": 120, "materials": 1},
              "summary": summary, "findings": [problem], "workflow": {"stage": "repair"},
              "tool_state": {"versioned": True, "modified": True, "commit": "amended"},
              "incomplete": [{"what": "Missing pose", "stage": "poses"}],
              "baseline": {"new": [problem], "fixed": [], "remaining": 0,
                           "not_rechecked": [problem], "not_in_baseline": [problem]},
              "files": {"sheets": ["sheet.png", "sheet.png"], "topology_sheets": ["topology_form.png"],
                        "texture_sheets": ["textures.png"], "gallery": "../../never-open.html"}}

    def write(name, payload):
        folder = root / name
        folder.mkdir()
        (folder / "report.json").write_text(json.dumps(payload))

    write("after run", report)
    clear = {"verdict": "CLEAN", "fail": 0, "warn": 0, "info": 0}
    write("textures", {"tool": "visual-verify", "command": "textures", "version": "0.1.0",
                       "summary": clear, "findings": [], "files": {"texture_sheets": ["textures.png"]}})
    write("missing", {**report, "findings": [], "summary": clear, "files": {}})
    stack_name = "sheets/Cube_step02/topology_form.png"
    write("stack", {**report, "command": "stack", "files": {"sheets": [stack_name]}})
    (root / "stack" / stack_name).parent.mkdir(parents=True)
    (root / "stack" / stack_name).write_bytes(png(30, 60))
    edits = {"tool": "visual-verify", "command": "edits", "version": "0.4.0",
             "asset": {"name": "after.obj", "before": "before.obj"}, "summary": {**clear, "info": 1},
             "findings": [{"severity": "INFO", "code": "EDITS_MOVED", "subject": "Shell", "message": "1 vertex moved"}]}
    write("edits", {**edits, "totals": {"moved_vertices": 1}, "files": {"sheets": ["edits.png"]}})
    (root / "edits/edits.png").write_bytes(png(90, 30))
    write("no-sheets", {**edits, "files": {"sheets": []}})
    fields = {"tool": "visual-verify", "command": "fields", "version": "0.4.0",
              "asset": str(root / "effect.json"), "summary": {**clear, "warn": 1, "verdict": "WARN"},
              "findings": [{"severity": "WARN", "code": "FIELD_RANGE", "subject": "density",
                            "message": "Value outside the expected range"}], "incomplete": []}
    write("fields", {**fields, "files": {"sheets": ["fields.png"]}})
    (root / "fields/fields.png").write_bytes(png(80, 40))
    write("fields-no-sheets", {**fields, "files": {"sheets": []}, "incomplete": [{"what": "Preview skipped"}]})
    write("relative-asset", {**fields, "asset": "effect.json"})
    write("edits-path", {**edits, "asset": fields["asset"]})
    write("unknown-command", {**edits, "command": "unsupported"})
    write("foreign", {**report, "tool": "other"})
    write("contradictory", {**report, "summary": clear})
    write("invalid", {})
    write("oversize", {})
    (root / "invalid/report.json").write_text("{")
    (root / "oversize/report.json").write_bytes(b" " * (8 * 1024**2 + 1))
    (root / "redirect").symlink_to(root / "after run", target_is_directory=True)
    folder = root / "after run"
    (folder / "sheet.png").write_bytes(png(60, 45))
    (folder / "truncated.png").write_bytes(png(60, 45)[:-8])
    (folder / "wide.png").write_bytes(png(8193, 1))
    (folder / "bad.png").write_text("<html>")
    (folder / "alias.png").symlink_to(folder / "sheet.png")
    (folder / "sheets").mkdir()
    (folder / "sheets/redirect").symlink_to(root, target_is_directory=True)
    (root / "outside.png").write_bytes(png(10, 10))


CASES = r'''
@main struct Cases {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func report(_ folder: String) -> URL { root.appendingPathComponent(folder + "/report.json") }
        let reader = ChatEvidenceReader.shared
        let selected = report("after run")
        let output = "FILES in \(root.path)\n  report         \(selected.path)\nVERDICT WARN"
        let candidates = ChatVisualEvidence.suggestions(in: [output, output,
            "report \(root.path)-other/report.json\nreport \(root.path)/../report.json\nreport https://example.com/report.json"],
            workspace: root.path)
        precondition(candidates == [selected], "incorrect report suggestions \(candidates)")
        let many = ChatVisualEvidence.suggestions(in: (0..<64).map { "report \(root.path)/\($0)/report.json" }, workspace: root.path)
        precondition(many.count == 6)
        let run = try await reader.report(at: selected)
        precondition(run.summary.warn == 1 && run.verdict == "WARN" && run.partial)
        precondition(run.incomplete?.first?.what == "Missing pose" && run.toolState?.modified == true)
        precondition(run.baseline?.notRechecked?.count == 1 && run.baseline?.fixed.isEmpty == true)
        precondition(run.baseline?.notInBaseline?.first?.code == "TOPO_OPEN")
        precondition(run.sheets.map(\.name) == ["sheet.png", "topology_form.png", "textures.png"])
        let image = try await reader.image(run.sheets[0].name, beside: selected)
        precondition(image.width == 60 && image.height == 45)
        let textures = try await reader.report(at: report("textures"))
        precondition(textures.verdict == "CLEAN" && textures.sheets.count == 1)
        let missing = try await reader.report(at: report("missing"))
        precondition(missing.verdict == "INCOMPLETE" && missing.sheets.isEmpty)
        let stack = try await reader.report(at: report("stack"))
        let step = try await reader.image(stack.sheets[0].name, beside: report("stack"))
        precondition(stack.sheets[0].kind == "Stack" && step.width == 30 && step.height == 60)
        let edits = try await reader.report(at: report("edits"))
        precondition(edits.sheets.map(\.kind) == ["Edits"] && edits.findings.first?.code == "EDITS_MOVED")
        let overlay = try await reader.image(edits.sheets[0].name, beside: report("edits"))
        precondition(overlay.width == 90 && overlay.height == 30)
        let noSheets = try await reader.report(at: report("no-sheets"))
        precondition(noSheets.sheets.isEmpty && noSheets.summary.info == 1)
        let fields = try await reader.report(at: report("fields"))
        precondition(fields.asset?.name == "effect.json" && fields.verdict == "WARN" && !fields.partial)
        precondition(fields.sheets.map(\.kind) == ["Fields"] && fields.sheets[0].name == "fields.png")
        let preview = try await reader.image(fields.sheets[0].name, beside: report("fields"))
        precondition(preview.width == 80 && preview.height == 40)
        let noPreview = try await reader.report(at: report("fields-no-sheets"))
        precondition(noPreview.sheets.isEmpty && noPreview.partial && noPreview.findings.first?.code == "FIELD_RANGE")
        for folder in ["foreign", "unknown-command", "relative-asset", "edits-path", "contradictory",
                       "redirect", "oversize", "invalid", "absent"] {
            let rejected = try? await reader.report(at: report(folder))
            precondition(rejected == nil, "accepted \(folder)")
        }
        for name in ["../outside.png", "sheets/../sheet.png", "sheets/redirect/outside.png", "truncated.png",
                     "bad.png", "wide.png", "alias.png", "topology_form.png", "file:///outside.png"] {
            let rejected = try? await reader.image(name, beside: selected)
            precondition(rejected == nil, "accepted \(name)")
        }

        _ = NSApplication.shared
        for width: CGFloat in [260, 500] {
            let view = VStack(spacing: 0) {
                ChatSharedInspectorTabs(items: ChatInspectorTab.allCases.map {
                    .init(id: $0.rawValue, label: $0.label, title: $0.title, icon: $0.icon, count: $0 == .processes ? 12 : 0)
                }, selected: "evidence", accent: .blue) { _ in }
                ChatVisualEvidencePane(workspace: root.path, latestEntry: nil, selection: .constant(selected)) { [output] }
            }
            let hosting = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: 640),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 150_000_000)
            hosting.layoutSubtreeIfNeeded()
            precondition(hosting.frame.width <= width, "overflow at \(width) pt")
            window.contentView = nil
        }
        print("Evidence checks passed")
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Needs SwiftUI and ImageIO")
class VisualEvidenceTests(unittest.TestCase):
    def test_reader_and_inspector(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            fixtures(root)
            shared = (SOURCE / "ChatSharedInspector.swift").read_text()
            tabs = (SOURCE / "ChatInspectorModel.swift").read_text()
            harness = "import SwiftUI\nimport AppKit\n"
            for text, name in [(tabs, "enum ChatInspectorTab:"), (shared, "struct ChatSharedInspectorTabs:")]:
                start = text.index(name)
                harness += text[start:text.index("\n}\n", start) + 3]
            (root / "Cases.swift").write_text(harness + CASES)
            binary = root / "test-evidence"
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                                       "-target", platform.machine() + "-apple-macosx14.0",
                                       "-module-cache-path", str(root / "cache"), str(root / "Cases.swift"),
                                       str(SOURCE / "ChatVisualEvidence.swift"), str(SOURCE / "ChatVisualEvidencePane.swift"),
                                       str(SOURCE / "ChatImageViewer.swift"), "-o", str(binary)],
                                      capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary), str(root)], capture_output=True, text=True, timeout=30)
            self.assertEqual(ran.returncode, 0, ran.stderr + ran.stdout)
            self.assertIn("Evidence checks passed", ran.stdout)
