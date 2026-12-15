from pathlib import Path
import os
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import chat_inspector
from chat_git import git_status


class ChatGitTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"; self.repo.mkdir()
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.repo), *args], stderr=subprocess.DEVNULL, text=True)
    def commit(self, text="one\ntwo\n"):
        (self.repo / "file.txt").write_text(text)
        self.git("add", "--", "file.txt"); self.git("commit", "-qm", "fixture")

    def test_changes_include_index_worktree_and_untracked_without_double_counting(self):
        self.commit()
        (self.repo / "file.txt").write_text("one\nnew\nthree\n")
        self.git("add", "--", "file.txt")
        (self.repo / "file.txt").write_text("one\nnew\nthree\nfour\n")
        (self.repo / "new.txt").write_text("untracked\n")
        result = git_status(self.repo)
        self.assertEqual((result["files"], result["added"], result["deleted"]), (2, 3, 1))
        self.assertEqual(result["ahead"], 1)
        self.assertIsNone(result["behind"]); self.assertIsNone(result["upstream"])

    def test_unborn_repo_rename_binary_and_non_repo(self):
        self.assertEqual(git_status(self.repo)["ahead"], 0)
        self.assertIsNone(git_status(self.root))
        self.commit()
        self.git("mv", "file.txt", "renamed.txt")
        (self.repo / "binary").write_bytes(b"\x00\xff")
        result = git_status(self.repo)
        self.assertEqual(result["files"], 2)
        self.assertEqual((result["added"], result["deleted"]), (0, 0))

    def test_ahead_behind_compare_cached_upstream_without_network(self):
        self.commit()
        self.git("branch", "upstream")
        self.git("branch", "--set-upstream-to=upstream", "main")
        self.commit("local\n")
        result = git_status(self.repo)
        self.assertEqual((result["ahead"], result["behind"]), (1, 0))
        self.git("switch", "upstream"); self.commit("remote\n"); self.git("switch", "main")
        result = git_status(self.repo)
        self.assertEqual((result["ahead"], result["behind"]), (1, 1))

    def test_git_status_does_not_run_external_diff(self):
        self.commit(); (self.repo / "file.txt").write_text("changed\n")
        script = self.root / "untrusted-diff"; marker = self.root / "executed"
        script.write_text(f"#!/bin/sh\ntouch '{marker}'\n"); script.chmod(0o700)
        self.git("config", "diff.external", str(script))
        self.assertIsNotNone(git_status(self.repo))
        self.assertFalse(marker.exists())

    def test_large_untracked_folder_keeps_tracked_totals_and_marks_lower_bound(self):
        self.commit()
        (self.repo / "file.txt").write_text("replacement\n")
        folder = self.repo / "assets"; folder.mkdir()
        for i in range(101):
            (folder / str(i)).touch()
        with patch("chat_inspector._git", wraps=chat_inspector._git) as calls:
            status = git_status(folder)
        self.assertEqual((status["branch"], status["files"], status["added"], status["deleted"]), ("main", 2, 1, 2))
        self.assertTrue(status["filesPartial"])
        self.assertEqual(len(calls.call_args_list), 1)
        self.assertIn("--directory", calls.call_args.args)
        for i in range(2, 101):
            (folder / str(i)).unlink()
        small = git_status(self.repo)
        self.assertEqual(small["files"], 3)
        self.assertFalse(small.get("filesPartial"))

    def test_header_preserves_independent_results_when_status_or_diff_fails(self):
        self.commit()
        (self.repo / "file.txt").write_text("one\n")
        def limited(root, *args, **kwargs):
            if args[0] == failing:
                return b"partial", True, -9
            return chat_inspector._git(root, *args, **kwargs)
        with patch("chat_git._git", side_effect=limited):
            failing = "status"
            result = git_status(self.repo)
            self.assertEqual((result["files"], result["added"], result["deleted"]), (1, 0, 1))
            self.assertTrue(result["filesPartial"])
            failing = "diff"
            result = git_status(self.repo)
            self.assertEqual((result["branch"], result["files"], result["ahead"]), ("main", 1, 1))
            self.assertTrue(result["statsUnavailable"])


if __name__ == "__main__": unittest.main()
