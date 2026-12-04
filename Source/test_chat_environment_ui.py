"""Native picker placement and a GitHub checkout using a local Git fixture."""
import os
import platform
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == "darwin", "macOS picker")
class WorkspacePickerUITests(unittest.TestCase):
    def test_branch_placement_and_github_checkout(self):
        source = Path(__file__).resolve().parent
        with tempfile.TemporaryDirectory() as td:
            root = Path(td).resolve()
            swift = (source / "ChatEnvironmentPicker.swift").read_text()
            (root / "Clone.swift").write_text("import Foundation\n" + swift[swift.index("enum GitHubWorkspace {"):swift.index("private enum AddWorkspaceEnvironment")])
            (root / "Cases.swift").write_text(r'''
import AppKit
import SwiftUI
@main struct Test {
    static func main() throws {
        let screen = NSRect(x: 0, y: 0, width: 1200, height: 800)
        func below(_ y: Int, fresh: Bool) -> Bool {
            ChatPickerPlacement.below(anchor: NSRect(x: 320, y: y, width: 90, height: 24), screen: screen, height: 360, fresh: fresh)
        }
        precondition(below(550, fresh: false))
        precondition(!below(24, fresh: false))
        precondition(below(240, fresh: true) && !below(240, fresh: false))
        let repo = try GitHubWorkspace.repository(" https://github.com/example/project.git ")
        precondition(repo == "example/project")
        for bad in ["https://github.com.example/owner/p", "owner/..", "-option/path", "owner/p?secret=1"] {
            precondition((try? GitHubWorkspace.repository(bad)) == nil)
        }
        let parent = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let clone = try GitHubWorkspace.clone(repo, in: parent)
        let content = try String(contentsOf: clone.appendingPathComponent("readme.txt"), encoding: .utf8)
        precondition(content == "original\n")
        precondition((try? GitHubWorkspace.clone(repo, in: parent)) == nil)
        let job = GitHubWorkspace.CloneOperation(); job.cancel()
        precondition((try? GitHubWorkspace.clone("example/cancelled", in: parent, operation: job)) == nil)
        precondition(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("cancelled").path))
        print("PLACEMENT_AND_CLONE_OK")
    }
}
''')
            fixture = root / "fixture"; fixture.mkdir()
            subprocess.run(["git", "init", "-q", str(fixture)], check=True)
            (fixture / "readme.txt").write_text("original\n")
            subprocess.run(["git", "-C", str(fixture), "add", "--", "readme.txt"], check=True)
            subprocess.run(["git", "-C", str(fixture), "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                            "-c", "commit.gpgsign=false", "commit", "-qm", "Fixture"], check=True)
            config = root / "gitconfig"
            subprocess.run(["git", "config", "--file", str(config), "url." + fixture.as_uri() + ".insteadOf",
                            "https://github.com/example/project.git"], check=True)
            binary = root / "check"
            subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-target", platform.machine() + "-apple-macosx14.0", "-parse-as-library", source / "ChatFolderPicker.swift",
                            root / "Clone.swift", root / "Cases.swift", "-o", binary], check=True, capture_output=True, text=True, timeout=120)
            result = subprocess.run([binary, root], check=True, capture_output=True, text=True, timeout=20,
                                    env={**os.environ, "GIT_CONFIG_GLOBAL": str(config), "GIT_CONFIG_NOSYSTEM": "1"})
            self.assertIn("PLACEMENT_AND_CLONE_OK", result.stdout)
            self.assertEqual(list(root.glob(".providerhub-*")), [])
