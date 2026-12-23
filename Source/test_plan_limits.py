"""Plan limits asked of the vendors' own clients (reply shapes recorded 23 Dec 2026)."""
import itertools
import json
from pathlib import Path
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import claude_cli_agent
import codex_cli_agent
import plan_limits
import vibe_cli_agent

NOW = 1_798_000_000.0


class Client:
    """A child that answers from ``replies``: by method, or by Claude's control request."""

    def __init__(self, replies):
        self.replies, self.sent, self.closed = replies, [], False

    def __call__(self, argv, **options):
        self.argv, self.options = argv, options
        return self

    def __enter__(self): return self
    def __exit__(self, *_): self.close()
    def close(self): self.closed = True
    def notify(self, method, params): self.sent.append(method)
    def send(self, data): self.sent.append(json.loads(data))

    def request(self, method, params, timeout=None):
        self.sent.append(method)
        return self.replies.get(method) or {"result": {}}

    def events(self, timeout):
        yield {"type": "system", "subtype": "init"}
        for item in self.sent:
            if (reply := self.replies.get(item["request"]["subtype"])) is not None:
                yield {"type": "control_response", "response": {
                    "subtype": "success", "request_id": item["request_id"], "response": reply}}


class ReaderTests(unittest.TestCase):
    def claude(self, limits, account={"subscriptionType": "Claude Ultra"}):
        client = Client({"get_usage": {"subscription_type": "max", "rate_limits": limits}, "initialize": {"account": account}})
        with patch.object(claude_cli_agent, "StdioSession", client), \
                patch.object(claude_cli_agent, "_resolve_binary", return_value="/bin/claude"):
            self.plan, rows = claude_cli_agent.plan_limits(config_dir="/accounts/work")
        return plan_limits._windows(rows), client

    def test_claude_names_the_plans_windows_and_each_models_own(self):
        week = {"utilization": 68, "resets_at": "2026-12-29T07:00:00+00:00"}
        limits = [{"kind": "weekly_all", "percent": 68, "resets_at": week["resets_at"], "scope": None},
                  {"kind": "weekly_scoped", "percent": 100, "resets_at": week["resets_at"],
                   "scope": {"model": {"id": None, "display_name": "Fable"}}}]
        rows, client = self.claude({"five_hour": None, "seven_day": week, "limits": limits})
        self.assertEqual([(row["id"], row["label"], row["used"], row["resets_at"]) for row in rows], [
            # Between two 5-hour windows nothing is used, and the next starts with a message.
            ("300m", "5-hour", 0, None), ("10080m", "Weekly", 68, 1798527600), ("10080m/Fable", "Fable", 100, 1798527600)])
        self.assertEqual(self.plan, "Ultra")
        self.assertEqual(client.options["env"]["CLAUDE_CONFIG_DIR"], "/accounts/work")
        self.assertEqual([item["request"] for item in client.sent],  # no prompt
                         [{"subtype": "initialize"}, {"subtype": "get_usage", "skip_behaviors": True}])
        self.assertIn("--no-session-persistence", client.argv)
        self.assertTrue(client.closed)

    def test_claude_without_a_plan_has_no_windows(self):
        self.assertEqual(self.claude({"five_hour": None, "seven_day": None})[0], [])
        self.assertEqual((self.claude(None, account={"tokenSource": "none"})[0], self.plan), ([], None))
        with patch.object(claude_cli_agent, "_resolve_binary", return_value=None):
            self.assertEqual(claude_cli_agent.plan_limits(), (None, []))

    def test_codex_windows_are_named_by_their_length(self):
        # "primary" is the weekly window on a plan without a 5-hour one.
        for limits, expected in (
                ({"primary": {"usedPercent": 100, "windowDurationMins": 10080, "resetsAt": 1798323423}, "secondary": None},
                 [("Weekly", 100, 1798323423)]),
                ({"primary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1798038000},
                  "secondary": {"usedPercent": 40, "windowDurationMins": 10080, "resetsAt": 1798323423}},
                 [("5-hour", 12, 1798038000), ("Weekly", 40, 1798323423)])):
            client = Client({"account/rateLimits/read": {"result": {"rateLimits": {**limits, "planType": "prolite"}}}})
            with self.subTest(expected=expected), patch.object(codex_cli_agent, "StdioSession", client), \
                    patch.object(codex_cli_agent, "_app_server_argv", return_value=["codex", "app-server"]):
                plan, rows = codex_cli_agent.plan_limits(config_dir="/accounts/work")
                self.assertEqual((plan, [(row["label"], row["used"], row["resets_at"]) for row in plan_limits._windows(rows)]),
                                 ("Pro Lite", expected))
                self.assertEqual(client.options["env"]["CODEX_HOME"], "/accounts/work")
                self.assertTrue(client.closed)
                self.assertFalse(any("turn" in str(item) for item in client.sent))

    def test_codex_plans_read_as_their_names(self):
        self.assertEqual([codex_cli_agent._plan_name(kind) for kind in (
            "plus", "prolite", "edu_plus", "self_serve_business_usage_based", "enterprise_cbp_automation", "ent26", "unknown", None)],
            ["Plus", "Pro Lite", "Edu Plus", "Business", "Enterprise", "Enterprise", None, None])

    def test_vibe_reports_the_month_and_the_newer_ones_week(self):
        from test_vibe_cli_agent import opened
        budget = {"usagePercentage": 20.5, "resetAt": "2027-01-01T00:00:00Z", "paygEnabled": False}
        client = Client({"session/new": {"result": opened()}, "_account/read": {"result": {
            "budget": budget, "plan": {"kind": "chat", "name": "MAX", "title": None}}}})
        client._ids = itertools.count(1)
        with tempfile.TemporaryDirectory() as home, patch.object(vibe_cli_agent, "StdioSession", client), \
                patch.object(vibe_cli_agent, "_binary", return_value="/bin/vibe-acp"), \
                patch.object(vibe_cli_agent, "cleanup_after_exit", side_effect=lambda session, clean: clean()), \
                patch.dict("os.environ", {"VIBE_HOME": home}):
            for windows, expected in (([], [("Vibe Monthly", 20.5)]),
                                      ([{"name": "week", "usagePercentage": 90, "resetsAt": None}], [("Vibe Monthly", 20.5), ("Vibe Weekly", 90)])):
                budget["windows"] = windows
                plan, rows = vibe_cli_agent.plan_limits()
                self.assertEqual((plan, [(row["label"], row["used"]) for row in plan_limits._windows(rows, "mistral")]), ("Max", expected))
            client.replies["_account/read"] = {"error": {"code": -32601}}
            plan, rows = vibe_cli_agent.plan_limits()
            self.assertEqual((plan, plan_limits._windows(rows)), (None, []))
        self.assertNotIn("session/prompt", client.sent)

    def test_windows_are_named_by_length(self):
        self.assertEqual([plan_limits.window_label(minutes) for minutes in (300, 1440, 4320, 10080, 43200, 44640, 90)],
                         ["5-hour", "Daily", "3-day", "Weekly", "Monthly", "Monthly", "90-minute"])

    def test_a_reading_that_makes_no_sense_is_left_out(self):
        rows = [(300, None, None, None), (300, True, None, None), (300, float("nan"), None, None), (None, 5, None, None),
                (300, -1, None, None), (300, 5, "soon", None)]
        self.assertEqual([(row["used"], row["resets_at"]) for row in plan_limits._windows(rows)], [(5, None)])


class RefreshTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.asked, self.answers = [], {}
        adapter = lambda provider: SimpleNamespace(plan_limits=lambda *, config_dir, timeout: self.answer(provider, config_dir))
        self.enterContext(patch("cli_routes.adapter_for", adapter))
        work = [{"id": "work", "label": "Work", "config_dir": "/accounts/work"}]
        self.settings = {"providers": {
            "claude": {"credential_mode": "cli", "cli_account": "work", "cli_accounts": work},
            "codex": {"credential_mode": "cli"}, "mistral": {"credential_mode": "vibe", "cli_accounts": work}}}

    def answer(self, provider, folder):
        self.asked.append((provider, folder))
        answer = self.answers.get(provider, ("Pro", [(10080, 40, None, None)]))
        if isinstance(answer, Exception):
            raise answer
        return answer() if callable(answer) else answer

    def ask(self, after=0, **options):
        self.asked.clear()
        readings = plan_limits.refresh(self.root, self.settings, now=NOW + after, **options)["readings"]
        return sorted(self.asked, key=str), readings

    def test_the_login_in_use_is_asked_and_the_others_only_when_wanted(self):
        asked, readings = self.ask()
        self.assertEqual(asked, [("claude", "/accounts/work"), ("codex", None), ("mistral", None)])
        # Every login is listed, for the user to choose from, asked or not.
        self.assertEqual([(row["provider"], row["account"], row["label"], row["active"], row["plan"], len(row["windows"])) for row in readings], [
            ("claude", "default", "Default", False, None, 0), ("claude", "work", "Work", True, "Pro", 1), ("codex", "default", "Default", True, "Pro", 1),
            ("mistral", "default", "Default", True, "Pro", 1), ("mistral", "work", "Work", False, None, 0)])
        # The user's own choice of logins, then a provider's every login.
        self.assertEqual(self.ask(after=1, chosen={"mistral/work": True, "claude/default": False})[0], [("mistral", "/accounts/work")])
        self.assertEqual(self.ask(after=2, every=["claude"])[0], [("claude", None)])
        self.assertEqual(self.ask(after=900, chosen={"claude/work": False, "codex/default": False})[0], [("mistral", None)])
        saved = json.loads((self.root / plan_limits.FILE).read_text())
        self.assertEqual(len(saved["readings"]), 5)
        self.assertNotIn("/accounts/work", json.dumps(saved))
        self.assertEqual((self.root / plan_limits.FILE).stat().st_mode & 0o777, 0o600)

    def test_an_answer_lasts_ten_minutes_and_silence_an_hour(self):
        self.answers["mistral"] = RuntimeError("signed out")
        self.assertEqual(len(self.ask()[0]), 3)
        self.assertEqual(self.ask(after=599)[0], [])
        self.assertEqual([provider for provider, _ in self.ask(after=601)[0]], ["claude", "codex"])
        self.assertEqual(self.ask(after=3601)[0][-1][0], "mistral")
        # A clock set back must not silence every login until it catches up.
        self.assertEqual(len(self.ask(after=-5000)[0]), 3)

    def test_a_missed_answer_keeps_the_last_one_with_its_own_time(self):
        self.ask()
        self.answers["claude"] = (None, [])
        row = self.ask(after=700)[1][1]
        self.assertEqual((row["plan"], row["windows"][0]["used"], row["read_at"], row["tried_at"]), ("Pro", 40, NOW, NOW + 700))

    def test_a_login_with_no_time_to_answer_is_asked_again_next_time(self):
        self.ask()
        self.answers["claude"] = TimeoutError("no answer")
        with patch.object(plan_limits, "_ASK_SECONDS", 0):
            row = self.ask(after=700)[1][1]
        self.assertEqual((row["windows"][0]["used"], row["read_at"], row["tried_at"]), (40, NOW, NOW))
        self.assertEqual(self.ask(after=760)[0], [("claude", "/accounts/work")])
        self.assertEqual(self.ask(after=1500)[0], [("codex", None), ("mistral", None)])  # it did answer, with nothing

    def test_each_answer_is_saved_as_it_comes(self):
        def after_claudes():
            for _ in range(500):
                if (self.root / plan_limits.FILE).exists():
                    return "Plus", [(10080, len(json.loads((self.root / plan_limits.FILE).read_text())["readings"][1]["windows"]), None, None)]
                time.sleep(0.01)

        self.answers["codex"] = self.answers["mistral"] = after_claudes
        self.assertEqual([row["windows"][0]["used"] for row in self.ask()[1] if row["windows"]], [40, 1, 1])

    def test_a_models_share_left_out_of_an_answer_stays_until_its_reset(self):
        def shares(after):
            row = self.ask(after=after)[1][1]
            return [(window["label"], window["used"]) for window in row["windows"]]

        week, fable = (10080, 70, NOW + 9000, None), (10080, 100, NOW + 9000, "Fable")
        self.answers["claude"] = ("Pro", [week, fable])
        self.assertEqual(shares(0), [("Weekly", 70), ("Fable", 100)])
        self.answers["claude"] = ("Pro", [week])
        self.assertEqual(shares(700), [("Weekly", 70), ("Fable", 100)])
        self.assertEqual(shares(9100), [("Weekly", 70)])
        self.answers["claude"] = ("Pro", [(10080, 0, NOW + 99_000, None), (10080, 5, NOW + 99_000, "Fable")])
        self.assertEqual(shares(9800), [("Weekly", 0), ("Fable", 5)])
        self.answers["claude"] = ("Ultra", [(10080, 0, NOW + 99_000, None)])  # another plan, other shares
        self.assertEqual(shares(10_500), [("Weekly", 0)])

    def test_only_a_provider_that_runs_on_its_login_is_asked(self):
        self.settings["providers"]["claude"].update(credential_mode="keychain", chat_both_sources=False)
        del self.settings["providers"]["mistral"]
        self.assertEqual(self.ask()[0], [("codex", None)])
        # A second source in Chat's picker is a login too.
        self.settings["providers"]["claude"]["chat_both_sources"] = True
        self.assertEqual([provider for provider, _ in self.ask(after=1)[0]], ["claude"])

    def test_an_unreadable_file_is_replaced(self):
        (self.root / plan_limits.FILE).write_text("{broken")
        self.assertEqual(len(self.ask()[1]), 5)


if __name__ == "__main__":
    unittest.main()
