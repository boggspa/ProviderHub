#!/usr/bin/env python3
"""Executable form of the rules AGENTS.md used to state in prose.

Run:  .venv/bin/python scripts/test_agent_docs.py   (uv run python ... also works)

If a rule can be checked here, it must not also live in an instruction file.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import work_claim  # noqa: E402
import work_guard  # noqa: E402

# Instruction files an agent is told to read. Budgets are ceilings, not targets.
BUDGETS = {"AGENTS.md": 600, "CLAUDE.md": 120}
INSTRUCTION_DOCS = ["AGENTS.md", "CLAUDE.md", "CONTRIBUTING.md"]
LINK_RE = re.compile(r"\]\(([^)#\s]+)(?:#[^)]*)?\)")
PATH_RE = re.compile(r"`((?:Source|scripts|docs|\.githooks|\.github|Packages|mac-remote)/[A-Za-z0-9_./-]+\.[a-z]+)`")


def git(*args: str, cwd: Path = ROOT, env: dict | None = None, check: bool = True) -> str:
    r = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True,
                       env={**os.environ, **(env or {})})
    if check and r.returncode != 0:
        raise AssertionError(f"git {' '.join(args)}: {r.stderr}")
    return r.stdout


class DocContracts(unittest.TestCase):
    def test_lease_ceiling_matches_hook(self):
        hook = (ROOT / ".githooks/pre-commit").read_text()
        seconds = int(re.search(r"^MAX_LEASE_SECONDS=(\d+)", hook, re.M).group(1))
        self.assertEqual(seconds * 1000, work_guard.MAX_LEASE_MS)

    def test_scratch_and_markers_are_gitignored(self):
        for p in (".local-only/x.txt", ".WORK-IN-PROGRESS-a.md", "SHIP-HOLD-a.md", ".work-guard/heartbeat.json"):
            self.assertEqual(subprocess.run(["git", "check-ignore", "-q", p], cwd=ROOT).returncode, 0, p)
        self.assertNotEqual(subprocess.run(["git", "check-ignore", "-q", ".local-only/README.md"], cwd=ROOT).returncode, 0)

    def test_instruction_files_stay_within_budget(self):
        for name, cap in BUDGETS.items():
            self.assertLessEqual((ROOT / name).stat().st_size, cap, f"{name} grew past {cap} bytes; move rules into code")

    def test_claude_md_is_only_a_router(self):
        self.assertNotRegex((ROOT / "CLAUDE.md").read_text(), r"(?m)^##")

    def test_no_duplicate_work_claim_prose_doc_or_stale_links(self):
        self.assertFalse((ROOT / "docs/agent-doctrine/WORK_CLAIM_LIFECYCLE.md").exists())
        tracked_md = [p for p in git("ls-files").splitlines() if p.endswith(".md")]
        for rel in tracked_md:
            path = ROOT / rel
            if not path.exists():
                continue
            text = path.read_text(errors="ignore")
            self.assertNotIn("WORK_CLAIM_LIFECYCLE.md", text, f"{rel} links deleted WORK_CLAIM_LIFECYCLE.md")

    def test_hook_has_no_stale_agents_md_section_references(self):
        hook = (ROOT / ".githooks/pre-commit").read_text()
        self.assertNotIn("AGENTS.md:", hook)

    def test_instruction_links_and_paths_exist(self):
        for doc in INSTRUCTION_DOCS:
            text = (ROOT / doc).read_text()
            for target in LINK_RE.findall(text):
                if "://" in target:
                    continue
                self.assertTrue((ROOT / doc).parent.joinpath(target).exists(), f"{doc}: dead link {target}")
            for target in PATH_RE.findall(text):
                self.assertTrue((ROOT / target).exists(), f"{doc}: names missing path {target}")

    def test_ci_runs_every_guard_suite(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        for needle in ("scripts/test_work_guard.py", "scripts/test_agent_docs.py", ".githooks/pre-commit.test.sh"):
            self.assertIn(needle, ci)

    def test_work_guard_is_not_in_ci_but_its_tests_are(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        self.assertNotRegex(ci, r"scripts/work_guard\.py\s+(status|check|tick)")


class Sandbox(unittest.TestCase):
    """A throwaway repo with the real scripts copied in."""

    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.r = Path(self._t.name)
        git("init", "-q", "-b", "main", cwd=self.r)
        git("config", "user.email", "t@t", cwd=self.r)
        git("config", "user.name", "t", cwd=self.r)
        git("config", "commit.gpgsign", "false", cwd=self.r)
        for f in ("a.py", "b.py", "peer.py"):
            (self.r / f).write_text("x = 0\n")
        (self.r / ".gitignore").write_text(".WORK-IN-PROGRESS-*.md\n")
        git("add", "-A", cwd=self.r)
        git("commit", "-qm", "base", cwd=self.r)
        self.tool = ROOT / "scripts/commit_paths.sh"

    def tearDown(self):
        self._t.cleanup()

    def commit(self, *paths, msg="m"):
        return subprocess.run(["bash", str(self.tool), "-m", msg, "--", *paths], cwd=self.r, capture_output=True, text=True)


class CommitPaths(Sandbox):
    def test_commits_only_named_path_and_preserves_peer_staging(self):
        (self.r / "a.py").write_text("x = 1\n")
        (self.r / "peer.py").write_text("x = 99\n")
        git("add", "peer.py", cwd=self.r)  # a peer staged its file in the shared index
        res = self.commit("a.py")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(git("show", "--name-only", "--format=", "HEAD", cwd=self.r).split(), ["a.py"])
        self.assertEqual(git("diff", "--cached", "--name-only", cwd=self.r).split(), ["peer.py"])
        self.assertEqual((self.r / "peer.py").read_text(), "x = 99\n")
        self.assertEqual(git("status", "--porcelain", cwd=self.r).strip(), "M  peer.py")

    def test_new_file_and_deletion(self):
        (self.r / "new.py").write_text("y = 1\n")
        (self.r / "b.py").unlink()
        res = self.commit("new.py", "b.py")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(sorted(git("show", "--name-status", "--format=", "HEAD", cwd=self.r).split()),
                         sorted(["A", "new.py", "D", "b.py"]))
        self.assertEqual(git("status", "--porcelain", cwd=self.r).strip(), "")

    def test_refuses_broad_or_unclean_requests(self):
        (self.r / "a.py").write_text("x = 2\n")
        for bad in (".", "*.py", "../x", "-A"):
            res = self.commit(bad)
            self.assertNotEqual(res.returncode, 0, bad)
        (self.r / "d").mkdir()
        (self.r / "d/f.py").write_text("1\n")
        self.assertNotEqual(self.commit("d").returncode, 0)
        self.assertNotEqual(self.commit("b.py").returncode, 0)  # nothing to commit
        self.assertEqual(git("rev-list", "--count", "HEAD", cwd=self.r).strip(), "1")

    def test_hook_sees_private_index_only(self):
        hooks = self.r / "hooks"
        hooks.mkdir()
        (hooks / "pre-commit").write_text('#!/bin/sh\ngit diff --cached --name-only > "$0.seen"\n')
        (hooks / "pre-commit").chmod(0o755)
        git("config", "core.hooksPath", str(hooks), cwd=self.r)
        (self.r / "a.py").write_text("x = 3\n")
        (self.r / "peer.py").write_text("x = 4\n")
        git("add", "peer.py", cwd=self.r)
        self.assertEqual(self.commit("a.py").returncode, 0)
        self.assertEqual((hooks / "pre-commit.seen").read_text().split(), ["a.py"])


class WorkClaim(Sandbox):
    def run_tool(self, *args, env=None):
        e = {**os.environ}
        e.pop("TASKWRAITH_LOCK_OWNER_ID", None)
        e.update(env or {})
        return subprocess.run([sys.executable, str(ROOT / "scripts/work_claim.py"), *args], cwd=self.r,
                              capture_output=True, text=True, env=e)

    def test_claim_is_parsed_live_and_capped_at_ceiling(self):
        res = self.run_tool("claim", "--slug", "t1", "--pid", str(os.getpid()), "--", "a.py")
        self.assertEqual(res.returncode, 0, res.stderr)
        m = work_guard.parse_marker(str(self.r), ".WORK-IN-PROGRESS-t1.md")
        self.assertEqual(m["paths"], ["a.py"])
        self.assertEqual(m["pid"], os.getpid())
        started = work_guard.parse_iso_ms(m["started"])
        self.assertEqual(m["expiresMs"] - started, work_guard.MAX_LEASE_MS)
        self.assertTrue(work_guard.is_human_claim_marker_name(m["file"]))

    def test_renew_restamps_and_release_removes(self):
        self.run_tool("claim", "--slug", "t1", "--pid", str(os.getpid()), "--", "a.py")
        p = self.r / ".WORK-IN-PROGRESS-t1.md"
        p.write_text(p.read_text().replace("started:", "started: 2000-01-01T00:00:00Z #"))
        self.assertNotEqual(self.run_tool("claim", "--slug", "t1", "--pid", str(os.getpid()), "--", "a.py").returncode, 0)
        self.assertEqual(self.run_tool("claim", "--slug", "t1", "--renew").returncode, 0)
        m = work_guard.parse_marker(str(self.r), p.name)
        self.assertGreater(work_guard.parse_iso_ms(m["started"]), time.time() * 1000 - 60_000)
        self.assertEqual(self.run_tool("release", "--slug", "t1").returncode, 0)
        self.assertFalse(p.exists())

    def test_refuses_identityless_dead_pid_broad_and_reserved(self):
        for args in (["claim", "--slug", "a", "--", "a.py"],
                     ["claim", "--slug", "a", "--pid", "99999999", "--", "a.py"],
                     ["claim", "--slug", "a", "--pid", str(os.getpid()), "--", "."],
                     ["claim", "--slug", "a", "--pid", str(os.getpid())],
                     ["claim", "--slug", "taskwraith-runtime-x", "--pid", str(os.getpid()), "--", "a.py"]):
            self.assertNotEqual(self.run_tool(*args).returncode, 0, args)

    def test_owner_id_claim_reads_env_never_invents(self):
        res = self.run_tool("claim", "--slug", "s", "--", "a.py", env={"TASKWRAITH_LOCK_OWNER_ID": "opaque-123"})
        self.assertEqual(res.returncode, 0, res.stderr)
        m = work_guard.parse_marker(str(self.r), ".WORK-IN-PROGRESS-s.md")
        self.assertEqual(m["lockOwnerId"], "opaque-123")

    def test_claim_timestamps_are_strict_utc_and_hook_parseable(self):
        res = self.run_tool("claim", "--slug", "utc", "--pid", str(os.getpid()), "--", "a.py")
        self.assertEqual(res.returncode, 0, res.stderr)
        m = work_guard.parse_marker(str(self.r), ".WORK-IN-PROGRESS-utc.md")
        hook_src = (ROOT / ".githooks/pre-commit").read_text()
        fn = re.search(r"(?ms)^to_epoch\(\) \{.*?^\}", hook_src).group(0)
        for field in ("started", "expires"):
            self.assertRegex(m[field], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$", field)
            hook_out = subprocess.run(
                ["bash", "-c", f'{fn}\nto_epoch "{m[field]}"'],
                capture_output=True, text=True, check=True,
            ).stdout.strip()
            self.assertTrue(hook_out.isdigit(), f"hook to_epoch failed on {m[field]}: {hook_out!r}")


if __name__ == "__main__":
    unittest.main()
