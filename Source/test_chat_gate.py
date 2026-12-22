"""The workspace write gate: who skips it, who holds it, and for how long."""
import subprocess
import threading
import time
import unittest
from unittest.mock import patch

import chat_team
import chat_tools
from chat_tools import ChatToolRunner, _is_readonly_shell_command, shell_lease
from test_chat_agents import call
from test_chat_runtime import response
import test_chat_concurrency as hosts
import test_chat_team as fixtures

DONE = {"content": [{"type": "text", "text": "ok"}], "is_error": False, "summary": "Tool", "changed_files": []}
PATCH = "*** Begin Patch\n*** Add File: {}.txt\n+saved\n*** End Patch"


class ClassifierTests(unittest.TestCase):
    def test_new_read_only_forms_are_accepted(self):
        for command in (
            "cd Source && git status", "cd '/tmp/my dir' && ls -la", "cd /tmp/my\\ dir; ls", "cd Source; rg foo; pwd",
            "sleep 5", "sleep 290; git status --porcelain Sources | wc -l", "sleep 0.5 && tail -n 5 build.log", "sleep 2m",
            "sed -n '10,40p' file.py", "sed -n '$p' file.py", "sed -n 5p a b", "sed -n '1,5p;10p' f", "sed -n '/def x/,/return/p' f",
            "sed -n '/a[;w]b/p' f", "sed -n -e 1p -e '3,+2p' f", "sed -nE '/a|b/p' f", "sed -ne '1,40p;40q' f", "sed -n '/a\\/b/=' f",
            "ls 2>/dev/null", "ls missing 2> /dev/null | wc -l", "grep x f >/dev/null && echo yes", "ls >>/dev/null 2>&1",
            "git log 2>&1 | head", "ls &>/dev/null; pwd", "echo oops >&2", "cd x 2>/dev/null && uniq in 2>/dev/null",
            "rg 'a|b;c>d' Source", "rg \"a && b\" Source", "grep -E 'a{1,3}' f", "git show HEAD@{1}", "echo a#b", "ls # a note",
            "date", "date -u +%s", "date -r file '+%H:%M'", "date -j -f %s 0 +%Y", "test -f a && echo yes", "[ -d a ] || echo no",
            "command -v rg", "ps aux | grep swift", "pgrep -fl swift", "git worktree list", "git remote -v", "sort -k2 f", "rg --pretty x",
        ):
            with self.subTest(command=command): self.assertTrue(_is_readonly_shell_command(command))

    def test_near_misses_stay_gated(self):
        for command in (
            "cd x && rm y", "cd x; rm y", "cd", "cd -", "cd a b", "cd $HOME && ls", "cd x && ", "ls; rm y; pwd", "; ls", "ls;", "ls;; pwd",
            "sleep", "sleep 5 &", "sleep $(rm x)", "sleep x", "sleep 1 && make",
            "sed -i 's/a/b/' f", "sed -n -i 1p f", "sed -n 1p f -i", "sed -n 1p -i.bak f", "sed -n --in-place 1p f", "sed -ni 1p f",
            "sed 1p f", "sed -n", "sed -n -e", "sed -n 'w out' f", "sed -n '1w out' f", "sed -n '1p;w out' f", "sed -n 's/a/b/w out' f",
            "sed -n '1e rm x' f", "sed -n 1e f", "sed -n '/a/w out' f", "sed -n '/[/]/w x/p' f", "sed -n -f script f", "sed -n -e 1p -e 'w x' f",
            "ls > file", "ls >file", "ls 2>file", "ls >> file", "ls &> file", "ls >| file", "ls > /dev/null.txt", "ls > /dev/nullx",
            "ls >/dev/null/../../tmp/x", "ls >/dev/null\"x\"", "ls >/dev/null >file", "ls 2>&1 >file", "ls >&file", "ls 2>&1file", "ls >&12",
            "ls < file", "cat <<EOF", "ls >/dev/null&", "ls 2>/dev/null; rm x", "ls &>>/dev/null",
            "sort -o out in", "sort --output=out in", "sort --outp=out in", "sort --compress-program=evil in", "sort in -oout",
            "rg --pre evil x", "rg --pre=evil x", "rg --hostname-bin=evil x", "ag --pager evil x", "tree -R -L 1", "tree --out=x",
            "echo $(rm x)", "echo `rm x`", "echo \"$(rm x)\"", "echo \"$X\"", "echo 'a", "echo \"a", "ls \\",
            # Read as harmless before because of how the command was split.
            "ls a#b && rm y", "ls a#b; rm y", "sort '|' true -o out", "sort ';' true -o out", "sort \\; true -o out", "sort '&&' true -o out",
            "sort {-o,out} in", "sort {-o' x',in}", "git remote -v add x url", "git branch -r -qd origin/x",
            "uniq in -oout", "uniq in -i", "uniq *", "uniq i?",
            "date 010112002030", "date -s now", "date -f %s 0", "date -r", "command rm x", "command -p rm x", "worktree list", "git worktree add x",
            "awk 1 f", "xargs rm", "env rm x", "tee out", "python3 -c 1", "pkill swift", "! ls", "if ls; then rm x; fi", "(ls)", "{ ls; }",
            "ls\nrm x", "X=1 ls",
        ):
            with self.subTest(command=command): self.assertFalse(_is_readonly_shell_command(command))

    def test_harmless_words_match_what_sh_does(self):
        # The stream digit belongs to the redirection only at a word's start.
        out = subprocess.run(["/bin/sh", "-c", "echo a2>/dev/null; echo b 2>/dev/null; echo c#d; echo e>&1"], capture_output=True, text=True)
        self.assertEqual(out.stdout, "b\nc#d\ne\n")

    def test_lease_is_for_foreground_commands_that_do_not_name_git(self):
        for command in ("swift build", "sleep 290; make", "echo digit legit .github gitignore", "python3 x.py > out"):
            self.assertEqual(shell_lease({"command": command}), chat_tools.GATE_LEASE_SECONDS, command)
        for command in ("git commit -m x", "cd x && git add .", "/usr/bin/git push", "gh pr create", "bash scripts/commit_paths.sh -m x",
                        "./git_sync.sh", "sh -c 'git stash'", "git-lfs pull"):
            self.assertIsNone(shell_lease({"command": command}), command)
        self.assertIsNone(shell_lease({"command": "swift build", "background": True}))
        self.assertIsNone(shell_lease({}))
        with patch.object(chat_tools, "GATE_LEASE_SECONDS", None): self.assertIsNone(shell_lease({"command": "swift build"}))

    def test_label_names_the_holder_and_what_it_runs(self):
        class Service: role = "parent"; chat = {"title": "Fix login"}
        def label(name="run_shell", **arguments): return chat_team.gate_label(Service, name, arguments)
        self.assertEqual(label(command="cd '/a b' && FOO=secret swift build"), "Fix login: swift build")
        self.assertEqual(label("apply_patch", patch="x"), "Fix login: patch")
        self.assertLessEqual(len(label(command="x" * 500)), 60)
        # Only the program and a plain subcommand: never an argument, a path or a value.
        self.assertEqual(label(command="curl -H 'Authorization: Bearer abc' https://example.test"), "Fix login: curl")
        self.assertEqual(label(command="/usr/bin/python3 -m unittest test_x"), "Fix login: python3")
        self.assertEqual(label(command="deploy s3cr3t-Token --force"), "Fix login: deploy")
        self.assertEqual(label(command='"$HOME/bin/tool" run'), "Fix login: command")
        Service.chat = {}
        self.assertEqual(label(command="make"), "another chat: make")


class TeamGateTests(unittest.TestCase):
    """Two members through ChatService.run. The first call to reach the runner
    holds until it is released; `order` records entries and exits."""
    setUp = fixtures.TeamTests.setUp
    service = fixtures.TeamTests.service
    configure = fixtures.TeamTests.configure
    send = fixtures.TeamTests.send
    finish = fixtures.TeamTests.finish
    wait_for = fixtures.TeamTests.wait_for

    def start(self, first, second, lease=None):
        """`second` is requested once `first` is executing."""
        self.entered, self.release, self.order = threading.Event(), threading.Event(), []
        self.addCleanup(self.release.set)
        order, entered, release, guard = self.order, self.entered, self.release, threading.Lock()
        def key(name, args): return args.get("command") or "patch"
        class Runner(ChatToolRunner):
            def execute(inner, name, args):
                with guard: order.append("+" + key(name, args)); leads = not entered.is_set(); entered.set()
                if leads: release.wait(5)
                with guard: order.append("-" + key(name, args))
                return dict(DONE)
        def follow(payload, cancel, delta):
            entered.wait(3)
            return call(*second)
        patcher = patch.object(chat_tools, "GATE_LEASE_SECONDS", lease)
        patcher.start(); self.addCleanup(patcher.stop)
        parent = self.service([[call(*first), response("A done")], [follow, response("B done")]])
        parent.runner_type = Runner
        parent.chat["approvalMode"] = "yolo"
        self.members = self.configure(parent)
        self.send(parent)
        self.assertTrue(entered.wait(3))
        return parent

    def end(self, parent):
        self.release.set(); self.finish(parent)
        self.assertEqual(parent.chat["team"]["status"], "done")
        gate = chat_team._WORKSPACE_GATES.get(str(self.root.resolve()))
        self.assertFalse(gate and gate.queue)
        self.assertFalse([m for m in self.members if m.get("waitReason")])

    def rows(self, parent): return [e for e in parent.chat["entries"] if e["kind"] == "tool"]

    def assert_waits(self, first, second, names, lease=None):
        parent = self.start(first, second, lease)
        gate = chat_team._WORKSPACE_GATES[str(self.root.resolve())]
        self.wait_for(lambda: len(gate.queue) == 2)
        time.sleep(.3)
        self.assertEqual(self.order, ["+" + names[0]])
        self.end(parent)
        self.assertEqual(self.order, ["+" + names[0], "-" + names[0], "+" + names[1], "-" + names[1]])
        return parent

    def test_read_only_shell_completes_while_a_peer_holds_the_gate(self):
        parent = self.start(("run_shell", {"command": "make"}), ("run_shell", {"command": "cd . && git status 2>/dev/null"}))
        self.wait_for(lambda: len(self.order) == 3)
        self.assertEqual(self.order[0], "+make"); self.assertNotIn("-make", self.order)
        self.end(parent)
        rows = {row["memberName"]: row for row in self.rows(parent)}
        self.assertIn("gateWaitMs", rows["Member 1"]); self.assertNotIn("gateWaitMs", rows["Member 2"])
        self.assertGreater(rows["Member 1"]["durationMs"], 0)
        self.assertIsInstance(rows["Member 2"]["durationMs"], int)

    def test_mutating_shell_still_waits_and_short_writers_never_overlap(self):
        self.assert_waits(("run_shell", {"command": "make"}), ("run_shell", {"command": "touch x"}), ("make", "touch x"), lease=10)

    def test_no_lease_holds_for_the_whole_run(self):
        self.assert_waits(("run_shell", {"command": "make"}), ("apply_patch", {"patch": PATCH.format("a")}), ("make", "patch"))

    def test_leased_shell_stops_blocking_a_queued_peer_while_it_runs(self):
        parent = self.start(("run_shell", {"command": "make"}), ("apply_patch", {"patch": PATCH.format("a")}), .2)
        self.wait_for(lambda: len(self.order) == 3)
        self.assertEqual(self.order, ["+make", "+patch", "-patch"])
        self.assertTrue(parent.busy)
        self.end(parent)

    def test_git_command_keeps_the_gate(self):
        self.assert_waits(("run_shell", {"command": "git commit -m x"}), ("run_shell", {"command": "make"}), ("git commit -m x", "make"), .05)

    def test_patch_keeps_the_gate(self):
        self.assert_waits(("apply_patch", {"patch": PATCH.format("a")}), ("run_shell", {"command": "make"}), ("patch", "make"), .05)

    def test_background_shell_is_still_gated(self):
        self.assert_waits(("run_shell", {"command": "make"}), ("run_shell", {"command": "sleep 5", "background": True}), ("make", "sleep 5"))

    def test_lease_clock_does_not_run_during_an_approval(self):
        together = threading.Barrier(2)
        def ask(command):
            def request(payload, cancel, delta):
                together.wait(3); return call("run_shell", {"command": command})
            return request
        parent = self.service([[ask("touch a"), response("A")], [ask("touch b"), response("B")]])
        self.configure(parent)
        with patch.object(chat_tools, "GATE_LEASE_SECONDS", .05):
            self.send(parent)
            self.wait_for(lambda: parent.approval is not None)
            gate = chat_team._WORKSPACE_GATES[str(self.root.resolve())]
            self.wait_for(lambda: len(gate.queue) == 2)
            time.sleep(.3)
            self.assertEqual(len(gate.queue), 2)
            for _ in range(2):
                self.wait_for(lambda: parent.approval is not None)
                current = parent.approval["id"]
                parent.handle({"command": "approve", "id": current, "allow": True})
                self.wait_for(lambda: not parent.approval or parent.approval["id"] != current)
            self.finish(parent)
        self.assertTrue((self.root / "a").exists() and (self.root / "b").exists())

    def test_queue_is_published_for_the_member_and_then_cleared(self):
        with patch.object(chat_team, "QUEUE_NOTICE_SECONDS", .1):
            parent = self.start(("run_shell", {"command": "cd . && make all"}), ("apply_patch", {"patch": PATCH.format("a")}))
            text = "Queued for the workspace · behind Member 1: make all"
            self.wait_for(lambda: self.members[1].get("waitReason") == text)
            self.end(parent)
        published = [e["team"]["members"][1]["waitReason"] for e in self.events if e.get("event") == "team"]
        self.assertIn(text, published); self.assertFalse(published[-1])
        self.assertIn("Member 2 · " + text, [e.get("status") for e in self.events if e.get("event") == "state"])
        waited = next(row for row in self.rows(parent) if row["memberName"] == "Member 2")
        self.assertGreaterEqual(waited["gateWaitMs"], 100); self.assertLess(waited["durationMs"], waited["gateWaitMs"])
        self.assertFalse([row for row in self.rows(parent) if "Queued" in row["detail"] + row["summary"]])

    def test_stop_while_queued_clears_the_text(self):
        with patch.object(chat_team, "QUEUE_NOTICE_SECONDS", .1):
            parent = self.start(("run_shell", {"command": "make"}), ("run_shell", {"command": "touch x"}))
            self.wait_for(lambda: self.members[1].get("waitReason"))
            parent.handle({"command": "stop", "id": parent.chat["id"]})
            self.wait_for(lambda: not self.members[1].get("waitReason"))
            self.release.set(); self.finish(parent)
        self.assertNotIn("+touch x", self.order)

    def test_another_reason_is_left_alone(self):
        parent = self.service([]); members = self.configure(parent)
        class Child: role = "team"; team_parent = parent; team_member = members[0]; cancel = threading.Event(); emit = staticmethod(self.events.append)
        notice = chat_team.QueueNotice(Child)
        notice.show("Sol: make")
        members[0]["waitReason"] = "Called by Luna"
        notice.clear()
        self.assertEqual(members[0]["waitReason"], "Called by Luna")

    def test_early_release_is_idempotent_and_keeps_the_next_owner(self):
        gate, cancel = chat_team.FifoGate(), threading.Event()
        with gate.enter(cancel) as first:
            first.lease(None); self.assertEqual(len(gate.queue), 1)
            first.release()
            with gate.enter(cancel) as second:
                first.release()
                self.assertEqual(list(gate.queue), [second])
        self.assertEqual(list(gate.queue), [])


class HostGateTests(unittest.TestCase):
    """The Host's own writer lock, below the Team's gate."""
    setUp = hosts.ConcurrentChatTests.setUp
    create = hosts.ConcurrentChatTests.create
    send = hosts.ConcurrentChatTests.send
    wait = hosts.ConcurrentChatTests.wait

    def writers(self, command, lease, **first):
        """A held command and a patch behind it, on two runners of one checkout."""
        entered, release, patched = threading.Event(), threading.Event(), threading.Event()
        self.addCleanup(release.set)
        class Runner:
            def __init__(self, workspace, cancel_event): pass
            def execute(self, name, args):
                if name == "apply_patch" and not args.get("held"): patched.set()
                else: entered.set(); release.wait(5)
                return dict(DONE)
        self.host.runner_type = Runner
        patcher = patch.object(chat_tools, "GATE_LEASE_SECONDS", lease)
        patcher.start(); self.addCleanup(patcher.stop)
        (self.root / "repo").mkdir(exist_ok=True)
        a, b = (self.host.runner(str(self.root / "repo"), cancel_event=threading.Event()) for _ in range(2))
        name = "run_shell" if command else "apply_patch"
        threads = [threading.Thread(target=a.execute, args=(name, {"command": command} if command else {"held": True})),
                   threading.Thread(target=b.execute, args=("apply_patch", {"patch": "x"}))]
        threads[0].start(); self.assertTrue(entered.wait(2)); threads[1].start()
        def finish():
            release.set()
            for thread in threads: thread.join(3); self.assertFalse(thread.is_alive())
            self.assertTrue(patched.is_set())
            self.assertEqual({gate.active for gate in self.host._writers.values()}, {0})
            self.assertEqual(self.host._mutating, [])
        return patched, finish

    def test_leased_shell_releases_the_writer_lock_once(self):
        patched, finish = self.writers("make", .1)
        self.assertTrue(patched.wait(2))
        finish()

    def test_git_patches_and_no_lease_keep_the_writer_lock(self):
        for command, lease in (("git commit -m x", .05), (None, .05), ("make", None)):
            with self.subTest(command=command, lease=lease):
                patched, finish = self.writers(command, lease)
                self.assertFalse(patched.wait(.3))
                finish()

    def test_leased_command_keeps_the_checkout_busy_for_branch_work(self):
        patched, finish = self.writers("make", .1)
        self.assertTrue(patched.wait(2))
        self.wait(lambda: not any(gate.active for gate in self.host._writers.values()))
        # No chat is active here, as after its folder was detached mid-command.
        repo = str(self.root / "repo")
        self.assertTrue(self.host.workspace_busy(repo))
        self.assertFalse(self.host.workspace_busy(repo, branch_only=True))
        finish()
        self.assertFalse(self.host.workspace_busy(repo))

    def test_branch_switch_is_refused_while_a_peer_chat_runs_a_leased_command(self):
        a, b = self.create("repo"), self.create("repo/nested")
        subprocess.run(["git", "init", "-q", str(self.root / "repo")], check=True)
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        class Runner(ChatToolRunner):
            def execute(inner, name, args): entered.set(); release.wait(5); return dict(DONE)
        self.host.runner_type = Runner
        self.host.handle({"command": "configure", "chat": b, "approvalMode": "yolo"})
        with patch.object(chat_tools, "GATE_LEASE_SECONDS", .05):
            service = self.send(b, [call("run_shell", {"command": "make"}), response("Done")])
            self.assertTrue(entered.wait(3))
            self.wait(lambda: not any(gate.active for gate in self.host._writers.values()))
            with patch("chat_inspector.switch_branch") as switch:
                self.host.handle({"command": "branch_action", "chat": a, "request": "r", "action": "switch", "branch": "next"})
                switch.assert_not_called()
            self.assertIn("other chats", next(e for e in reversed(self.events) if e["event"] == "branch_state")["notice"])
            release.set(); self.wait(lambda: not service.busy)


if __name__ == "__main__": unittest.main()
