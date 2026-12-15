"""Exercise the composer's production context arithmetic with mixed member windows."""
from pathlib import Path
import shutil
import subprocess
import sys
import unittest


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Requires Swift on macOS")
class ComposerContextTests(unittest.TestCase):
    def test_reported_usage_and_capacity_follow_each_seat(self):
        source = Path(__file__).with_name("ChatStateAccents.swift").read_text()
        usage = "struct ChatContextUsage {" + source.split("struct ChatContextUsage {", 1)[1].split("\n}", 1)[0] + "\n}"
        cases = """
        let full = ChatContextUsage(used: 300_000, limit: 650_000)
        let idle = ChatContextUsage(used: nil, limit: 650_000)
        let small = ChatContextUsage(used: 25_000, limit: 128_000)
        let team = ChatContextUsage.total([full, idle, full, idle])
        precondition(team.used == 600_000 && team.limit == 2_600_000)
        let resized = ChatContextUsage.total([full, small])
        precondition(resized.used == 325_000 && resized.limit == 778_000)
        let solo = ChatContextUsage.total([small])
        precondition(solo.used == small.used && solo.limit == small.limit)
        let pending = ChatContextUsage.total([idle])
        precondition(pending.used == nil && pending.limit == 650_000)
        let unknown = ChatContextUsage.total([full, .init(used: 0, limit: nil)])
        precondition(unknown.used == 300_000 && unknown.limit == nil)
        let warning = ChatContextUsage(used: 80, limit: 100)
        let critical = ChatContextUsage(used: 95, limit: 100)
        let missing = ChatContextUsage(used: 500, limit: nil)
        precondition(ChatContextUsage.pressuredSeat([idle, full, missing, .init(used: 90, limit: 0)]) == nil)
        precondition(ChatContextUsage.pressuredSeat([.init(used: 79, limit: 100)]) == nil)
        precondition(ChatContextUsage.pressuredSeat([idle, warning, missing]) == 1)
        precondition(ChatContextUsage.pressuredSeat([warning, full, critical, small]) == 2)
        precondition(warning.pressureDescription.contains("High"))
        precondition(critical.pressureDescription.contains("Critical"))
        """
        result = subprocess.run(["xcrun", "swift", "-"], input="import Foundation\n" + usage + "\n" + cases,
                                text=True, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
