"""A plan or usage limit is a known state: one request, a parked member, a held account."""
from datetime import datetime, timedelta, timezone
import json
import threading
import time
import unittest
from unittest.mock import patch
from zoneinfo import ZoneInfo

import chat_execution
import chat_team
from chat_runtime import ModelRequestError, retryable_request, usage_limit
from test_chat_agents import call
from test_chat_panel import dispatch
from test_chat_runtime import response
from test_chat_team_calls import team_call, until
import test_chat_team as fixtures

NOW = datetime(2026, 12, 8, 23, 30, tzinfo=timezone.utc).timestamp()
LONDON = ZoneInfo("Europe/London")
CLAUDE = "Claude (Anthropic API) CLI route failed: claude reported success: "
CODEX = "Codex (OpenAI API) CLI route failed: You\u2019ve hit your usage limit. "
CODEX_PRO = CODEX + "Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at "
CODEX_CREDITS = CODEX + "Visit https://chatgpt.com/settings/usage to purchase more credits or try again at "
CODEX_PLUS = CODEX + "Upgrade to Plus to continue using Codex (https://chatgpt.com/explore/plus), or try again at "
AGY = "AntiGravity CLI route failed: agy reported ERROR: "
FABLE = "Switch to another model, or manage usage credits at https://claude.ai/settings/usage?from=cc_cli_limit_message, to continue."
KIMI = "To continue now, purchase extra usage or upgrade your plan: https://www.kimi.com/membership/subscription?tab=quota"
DEVIN = "Devin CLI CLI route failed: the devin CLI rejected 'session/prompt': Your "
VIBE = "Mistral CLI route failed: "
DEVIN_BUY = " usage quota has been exhausted. Visit https://app.devin.ai/settings/usage to purchase on-demand usage or turn on auto-reload."


def london(day, hour, minute=0, month=12): return datetime(2026, month, day, hour, minute, tzinfo=LONDON).timestamp()
def local(year, month, day, hour, minute=0): return datetime(year, month, day, hour, minute).timestamp()
def next_local(hour, minute):
    base = datetime.fromtimestamp(NOW)
    target = base.replace(hour=hour, minute=minute, second=0, microsecond=0)
    return (target if target > base else target + timedelta(days=1)).timestamp()


# Every distinct wording in the owner's saved chats, identifiers removed: (message, short text, reset).
PHRASES = [
    (CLAUDE + "You've hit your session limit \u00b7 resets 4:40am (Europe/London)", "usage limit", london(9, 4, 40)),
    (CLAUDE + "You've hit your session limit \u00b7 resets 5am (Europe/London)", "usage limit", london(9, 5)),
    (CLAUDE + "You've hit your 5-hour limit \u00b7 resets 2:50am (Europe/London)", "5-hour usage limit", london(9, 2, 50)),
    (CLAUDE + "You've hit your 5-hour limit \u00b7 resets 12am (Europe/London)", "5-hour usage limit", london(9, 0)),
    (CLAUDE + "You've hit your weekly limit \u00b7 resets 8pm (Europe/London)", "weekly usage limit", london(9, 20)),
    (CLAUDE + "You've hit your weekly limit \u00b7 resets Dec 19 at 8pm (Europe/London)", "weekly usage limit", london(19, 20)),
    (CLAUDE + "You've hit your Fable limit \u00b7 resets Dec 15 at 7am (Europe/London). " + FABLE, "usage limit", london(15, 7)),
    (CLAUDE + "You've reached your Fable limit. " + FABLE, "usage limit", None),
    (CODEX_PRO + "5:59 AM.", "usage limit", next_local(5, 59)),
    (CODEX_PRO + "7:49 PM.", "usage limit", next_local(19, 49)),
    (CODEX_PRO + "Dec 17th, 2026 12:11 AM.", "usage limit", local(2026, 12, 17, 0, 11)),
    (CODEX_CREDITS + "Dec 26th, 2026 10:17 PM.", "usage limit", local(2026, 12, 26, 22, 17)),
    (CODEX_PLUS + "Dec 24th, 2026 6:59 PM.", "usage limit", local(2026, 12, 24, 18, 59)),
    (AGY + "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 145h40m13s.",
     "usage limit", NOW + 145 * 3600 + 40 * 60 + 13),
    (AGY + "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 7m36s.", "usage limit", NOW + 456),
    (AGY + "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 31s.", "usage limit", NOW + 31),
    (AGY + "Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits. "
     "Resets in 120h42m30s.", "usage limit", NOW + 120 * 3600 + 42 * 60 + 30),
    (AGY + "5-hour third-party usage limit reached. Switch to Gemini models or wait for your limit to reset. Resets in 4h58m25s.",
     "5-hour usage limit", NOW + 4 * 3600 + 58 * 60 + 25),
    ("Muse (Meta Model API) CLI route failed: muse reported failed: API error 429: Subscription quota exhausted. "
     "Your usage window resets at 2026-12-09T02:54:28Z. (rate_limit_error)", "usage limit",
     datetime(2026, 12, 9, 2, 54, 28, tzinfo=timezone.utc).timestamp()),
    ("MiniMax returned HTTP 429: The Token Plan usage limit has been reached. To avoid interruption, please upgrade your plan "
     "or buy credits and turn on auto consumption. (2067)", "usage limit", None),
    ("Kimi Code returned HTTP 429: You've reached your 5-hour usage limit. Your quota will reset when the current 5-hour window "
     "ends. " + KIMI, "5-hour usage limit", None),
    ("Kimi Code returned HTTP 429: You've reached your monthly usage limit for this billing cycle. Your quota will be refreshed "
     "in the next cycle. " + KIMI, "monthly usage limit", None),
    (DEVIN + "daily" + DEVIN_BUY, "daily usage limit", None),
    (DEVIN + "weekly" + DEVIN_BUY, "weekly usage limit", None),
    ("Xiaomi MiMo Token Plan returned HTTP 429: quota exhausted", "usage limit", None),
    ("Mistral returned HTTP 402: API budget exhausted.", "usage limit", None),
    ("Mistral returned HTTP 402: Vibe budget exhausted.", "usage limit", None),
    ("OpenRouter returned HTTP 429: Rate limit exceeded: free-models-per-day. Add 3 credits to unlock 1000 free model requests per "
     "day: https://openrouter.ai/settings/credits", "usage limit", None),
    # A Vibe login, as vibe_app_server.failure words it: Vibe 3.1.4, then 3.2.8.
    (VIBE + "Vibe budget exhausted \u00b7 resets Jan 1, 2027 at 12:00 AM (UTC).", "usage limit",
     datetime(2027, 1, 1, tzinfo=timezone.utc).timestamp()),
    (VIBE + "You've used your weekly included Vibe usage \u00b7 resets Mon 09:00 UTC. Enable pay-as-you-go at admin.mistral.ai to "
     "keep going.", "weekly usage limit", datetime(2026, 12, 14, 9, tzinfo=timezone.utc).timestamp()),
    (VIBE + "You're out of Vibe allowance \u00b7 resets Dec 20, 2026 at 6:30 PM (UTC).", "usage limit",
     datetime(2026, 12, 20, 18, 30, tzinfo=timezone.utc).timestamp()),
    (VIBE + "You're out of Vibe allowance.", "usage limit", None),
]
# Throttling, and other failures whose words come close: (error, retried as before).
OTHERS = [
    ("Provider returned HTTP 429; retry later", True), ("HTTP 429", True),
    ("Mistral returned HTTP 429: Rate limit exceeded", True), ("rate limit exceeded, retry in 2s", True),
    ("You've reached your rate limit. Try again in 20s.", True), ("Rate limit reached for requests per day. HTTP 429", True),
    ("HTTP 429: usage limit reached: 60 requests per minute", True),
    ("HTTP 429: Quota exhausted for requests per minute, try again in 12s", True),
    ("HTTP 429: You've hit your limit of 4 concurrent requests", True), ("HTTP 429: quota exhausted, retry in 2s", True),
    (CLAUDE + "API Error: 529 Overloaded. This is a server-side issue, usually temporary \u2014 try again in a moment. (HTTP 529)", True),
    ("MiniMax returned HTTP 529: The server cluster is currently under high load. Please retry after a short wait", True),
    ("agy CLI turn failed: structured tool arguments exceed the size limit", False),
    ("the claude CLI did not finish before its deadline; last output: usage limit reached", False),
    ("You've reached your output token limit", False), ("the prompt is above the 1,000,000-token context limit", False),
    (CLAUDE + "Failed to authenticate: this login reached its time limit and cannot be renewed.", False),
    (VIBE + "this login was refused. Please resolve your last payment failure to restore access.", False),
    (VIBE + "Rate limit exceeded for mistral (model: mistral-large-4-0).", True),
]


class UsageLimitTextTests(unittest.TestCase):
    def test_every_saved_phrase_is_a_limit_with_its_reset_and_is_not_retried(self):
        for message, text, reset in PHRASES:
            for error in (ModelRequestError(message, status=502, code="api_error"), ModelRequestError(message, status=429, code="rate_limit_error")):
                with self.subTest(message=message):
                    self.assertEqual(usage_limit(error, NOW), {"kind": "usage_limit", "resetAt": reset, "text": text})
                    self.assertFalse(retryable_request(error))

    def test_throttling_and_other_failures_are_not_limits(self):
        for message, retried in OTHERS:
            with self.subTest(message=message):
                self.assertIsNone(usage_limit(ValueError(message), NOW))
                self.assertEqual(retryable_request(ValueError(message)), retried)
        # A discarded reply is quoted in its error; the words are the model's, not the provider's.
        quoted = "ending 'You've hit your usage limit \u00b7 resets 1:40am'"
        self.assertIsNone(usage_limit(ModelRequestError(quoted, code="invalid_tool_arguments"), NOW))
        self.assertTrue(retryable_request(ModelRequestError(quoted, code="invalid_cli_tool_call")))
        self.assertTrue(usage_limit(ModelRequestError("You exceeded your current quota", code="insufficient_quota"), NOW))

    def test_reset_times(self):
        def reset(words, now=NOW): return usage_limit(ValueError("You've hit your usage limit \u00b7 " + words), now)["resetAt"]
        self.assertEqual(reset("Resets in 2h13m"), NOW + 7980)
        self.assertEqual(reset("resets in 1 day, 2 hours and 5 minutes"), NOW + 93900)
        self.assertEqual(reset("resets 11:30pm (Europe/London)", NOW - 60), NOW)
        self.assertEqual(reset("resets at 23:45 UTC"), NOW + 900)
        self.assertEqual(reset("resets 2026-12-09T01:30:00+01:00"), NOW + 3600)
        # A weekday is the next one, or today's when it has only just passed.
        self.assertEqual(reset("resets Wed 09:00 UTC"), NOW + 9.5 * 3600)
        self.assertEqual(reset("resets Tue 23:25 UTC"), NOW - 300)
        self.assertEqual(reset("resets Tue 09:00 UTC"), NOW + 7 * 86400 - 14.5 * 3600)
        self.assertEqual(reset("resets Thursday, 09:00 (Europe/London)"), london(10, 9))
        # A new year, and a reply that arrives just after the reset it names.
        self.assertEqual(reset("resets Jan 2 at 7am (Europe/London)"), datetime(2027, 1, 2, 7, tzinfo=LONDON).timestamp())
        self.assertEqual(reset("resets 11:25pm (Europe/London)"), NOW - 300)
        self.assertEqual(reset("resets Dec 8 at 11pm (Europe/London)"), NOW - 1800)
        # Unreadable or implausible: no time rather than a wrong one.
        for words in ("resets 3pm (Mars/Olympus)", "resets 3:15 PM PST", "resets 25:10", "resets Thursday at 3pm", "resets Thursday 15:00", "resets Feb 31 at 3pm",
                      "resets 2026-12-09 03:00", "resets in 3 months", "resets soon", "resets in 90 days", "try again shortly"):
            with self.subTest(words=words): self.assertIsNone(reset(words))


class UsageLimitTeamTests(unittest.TestCase):
    service = fixtures.TeamTests.service
    send = fixtures.TeamTests.send
    finish = fixtures.TeamTests.finish
    wait_for = fixtures.TeamTests.wait_for
    chips = fixtures.TeamTests.chips

    def setUp(self):
        fixtures.TeamTests.setUp(self)
        for target, value in (("chat_runtime.REQUEST_BACKOFF", (0, 0, 0, 0)), ("chat_runtime.random.uniform", lambda *_: 0)):
            stub = patch(target, value); stub.start(); self.addCleanup(stub.stop)

    def configure(self, parent, routes=(0, 0), ranks=None, **execution):
        """Members on ollama/test (0) or ollama/other with the work account (1)."""
        specs = [{"choice": parent.models[index]["id"], "name": name, "effort": "", "responsibility": name,
                  **({"rank": ranks[i]} if ranks else {})} for i, (index, name) in enumerate(zip(routes, ("Sol", "Luna", "Kim")))]
        parent.handle({"command": "configure_team", "id": parent.chat["id"], "enabled": True, "members": specs, "request": "config",
                       "execution": {"mode": "contribution", **({"structure": "panel"} if ranks else {}), **execution}})
        self.assertTrue(parent.chat.get("team"), self.events[-1])
        return parent.chat["team"]["members"]

    def limit(self, words="Resets in 2h13m"):
        return ModelRequestError("You've hit your 5-hour limit \u00b7 " + words, status=502, code="api_error")

    def notices(self, parent, words=""):
        return [e for e in parent.chat["entries"] if e["kind"] == "notice" and words in e["text"]]

    def requests(self): return sum(len(t.requests) for t in self.transports)

    def after(self, member, reply):
        """A scripted reply that arrives once another member has parked."""
        def run(payload, cancel, delta):
            self.assertTrue(until(lambda: member()["status"] == "error"))
            return reply
        return run

    def limited(self, started):
        """The limit, once that many members (this one included) are mid-request."""
        def run(payload, cancel, delta):
            self.assertTrue(until(lambda: self.requests() >= started))
            raise self.limit()
        return run

    def parked(self, routes=(0,), later=()):
        """A Team whose first member met its limit on the first message.
        `later` scripts the members that start after it, in order: each run connects anew."""
        parent = self.service([[self.limit()], *[[response("Peer done")] for _ in routes[1:]], *later])
        members = self.configure(parent, routes)
        self.send(parent); self.finish(parent)
        self.assertEqual(members[0]["status"], "error")
        return parent, members

    def test_a_limit_takes_one_request_and_parks_with_its_cause_and_reset(self):
        parent = self.service([[self.limit()], [response("Peer done")]])
        sol, kim = self.configure(parent, (0, 1))
        before = time.time()
        self.send(parent); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [1, 1])
        self.assertEqual([sol["status"], kim["status"]], ["error", "done"])
        self.assertEqual(sol["failureKind"], "usage_limit")
        self.assertAlmostEqual(sol["retryAt"], before + 7980, delta=5)
        when = time.strftime("%H:%M", time.localtime(sol["retryAt"]))
        self.assertEqual(sol["failureReason"], "5-hour usage limit on ollama/test; resets " + when)
        notice, = self.notices(parent)
        self.assertTrue(notice["text"].startswith("Team member stopped after 1 attempt \u00b7 "))  # Clients key the red row on this.
        self.assertIn("Not retried", notice["text"]); self.assertIn("resets " + when, notice["text"])
        self.assertIn("Attempt 1", notice["detail"])
        public = chat_team.public(parent.chat["team"])["members"]
        self.assertEqual((public[0]["failureKind"], public[0]["retryAt"]), ("usage_limit", sol["retryAt"]))
        self.assertIsNone(public[1]["failureKind"])
        saved = self.store.load(parent.chat["id"])["team"]
        self.assertEqual(saved["limits"], {"ollama/test|": {"until": sol["retryAt"], "text": "5-hour usage limit",
                                                            "member": sol["id"], "name": "Sol"}})
        self.assertEqual(saved["members"][0]["retryAt"], sol["retryAt"])

    def test_the_reason_names_the_account(self):
        parent = self.service([[self.limit()]])
        member, = self.configure(parent, (1,))
        self.send(parent); self.finish(parent)
        self.assertTrue(member["failureReason"].startswith("5-hour usage limit on ollama/other \u00b7 work; resets "))

    def test_without_a_reset_time_each_member_finds_out_for_itself(self):
        parent = self.service([[self.limit("upgrade your plan")], [self.limit("upgrade your plan")], [response("Back")], [response("Back")]])
        members = self.configure(parent)
        self.send(parent); self.finish(parent)
        self.assertEqual(self.requests(), 2)
        self.assertEqual([m["failureKind"] for m in members], ["usage_limit"] * 2)
        self.assertNotIn("retryAt", members[0]); self.assertFalse(parent.chat["team"].get("limits"))
        self.assertEqual(len(self.notices(parent, "Not retried")), 2)
        self.send(parent, "Again"); self.finish(parent)
        self.assertEqual([m["status"] for m in members], ["done", "done"])
        self.assertNotIn("failureKind", members[0])

    def test_a_hold_parks_a_continuing_peer_without_a_request_and_leaves_another_route_alone(self):
        roster = []
        parent = self.service([[self.limited(3)], [self.after(lambda: roster[0], fixtures.decision("continue", "Verify"))],
                               [self.after(lambda: roster[1], response("Kim is unaffected"))]])
        roster.extend(self.configure(parent, (0, 0, 1)))
        sol, luna, kim = roster
        self.send(parent); self.finish(parent)
        # Luna's own reply settles first; its continuation is never sent.
        self.assertEqual([len(t.requests) for t in self.transports], [1, 1, 1])
        self.assertEqual([m["status"] for m in roster], ["error", "error", "done"])
        self.assertEqual((luna["failureKind"], luna["retryAt"]), ("usage_limit", sol["retryAt"]))
        self.assertIn("same usage limit as Sol; resets ", luna["failureReason"])
        self.assertEqual(len(self.notices(parent)), 1)
        self.assertEqual(set(parent.chat["team"]["queue"]), {sol["id"], luna["id"]})

    def test_a_queued_member_on_a_held_account_is_not_started(self):
        parent = self.service([[response("Kim done")], []])
        luna, kim = self.configure(parent, (0, 1))
        chat_team.start_run(parent, new_input=True)
        parent.chat["team"]["limits"] = {"ollama/test|": {"until": time.time() + 3600, "text": "usage limit", "member": "gone", "name": "Sol"}}
        parent._working = True; chat_team.run(parent)
        self.assertEqual(self.requests(), 1)
        self.assertEqual([luna["status"], kim["status"]], ["error", "done"])
        self.assertTrue(luna["failureReason"].startswith("Not started: same usage limit as Sol; resets "))
        self.assertEqual(self.notices(parent), [])

    def test_a_working_peer_stops_before_its_next_request_with_its_tool_result_kept(self):
        roster = []
        parent = self.service([[self.limited(2)], [self.after(lambda: roster[0], call("read_file", {"path": "missing"}))]])
        roster.extend(self.configure(parent))
        self.send(parent); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [1, 1])
        self.assertEqual([m["status"] for m in roster], ["error", "error"])
        self.assertTrue(roster[1]["failureReason"].startswith("Stopped: same usage limit as Sol"))
        self.assertEqual(roster[1]["messages"][-1]["content"][0]["type"], "tool_result")
        self.assertEqual(len(self.notices(parent)), 1)

    def test_a_peer_already_in_flight_shares_the_hold_and_its_notice(self):
        roster = []
        def failing(payload, cancel, delta):
            self.assertTrue(until(lambda: roster[0]["status"] == "error"))
            raise self.limit("Resets in 2h13m")
        parent = self.service([[self.limited(2)], [failing]])
        roster.extend(self.configure(parent))
        self.send(parent); self.finish(parent)
        self.assertEqual(self.requests(), 2)
        self.assertEqual(roster[1]["retryAt"], roster[0]["retryAt"])
        self.assertEqual(len(self.notices(parent)), 1)

    def test_a_waiting_teammate_is_told_the_cause_and_the_reset(self):
        roster = []
        waiting = lambda *_: call("team_status", {"state": "waiting", "member_id": roster[0]["id"], "next_step": "Use Sol's result"})
        parent = self.service([[self.limit()], [waiting, response("Re-planned")]])
        roster.extend(self.configure(parent, (0, 1), resumeAtReset=False))
        self.send(parent); self.finish(parent)
        when = time.strftime("%H:%M", time.localtime(roster[0]["retryAt"]))
        self.assertIn(f"Member Sol failed: usage limit until {when}. Only the user can resume it or change its model.",
                      json.dumps(self.transports[1].requests[-1]))

    def test_a_panel_lead_reads_the_cause_and_cannot_call_or_dispatch_into_it(self):
        both = call("team_status", {"state": "waiting", "member_ids": ["Luna"], "next_step": "Combine"}, "wait")
        parent = self.service([[dispatch("Luna"), both, team_call("Luna", identifier="again"), dispatch("Kim", identifier="kim"),
                                response("Re-planned")], [self.limit()], []])
        sol, luna, kim = self.configure(parent, (1, 0, 0), ("boss", "member", "member"), resumeAtReset=False)
        self.send(parent); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [5, 1, 0])
        when = time.strftime("%H:%M", time.localtime(luna["retryAt"]))
        self.assertIn(f"Member Luna failed: usage limit until {when}. Only the user can resume it", json.dumps(self.transports[0].requests[2]))
        read = json.dumps(self.transports[0].requests[-1])
        self.assertIn(f"Luna failed: usage limit until {when}. Only the user can resume it or change its model.", read)
        self.assertIn(f"Kim cannot start: its model and account are at a usage limit until {when}.", read)
        self.assertEqual([row["status"] for row in parent.chat["team"]["dispatches"]], ["error"])
        # Without a reset time, and once it has passed.
        team = parent.chat["team"]
        self.assertEqual(chat_team._uncallable({**luna, "retryAt": None}, team), "Luna failed: usage limit. Only the user can resume it or change its model.")
        self.assertIn("usage limit, which reset at", chat_team._uncallable({**luna, "retryAt": time.time() - 60}, team))
        team["limits"] = {}
        self.assertIsNone(chat_team._uncallable(kim, team))

    def test_an_untagged_message_leaves_the_member_parked_with_one_quiet_notice(self):
        parent, (sol, kim) = self.parked((0, 1), [[response("Carried on")]])
        reason = sol["failureReason"]
        self.send(parent, "Carry on"); self.finish(parent)
        self.assertEqual(self.requests(), 3)
        self.assertEqual((sol["status"], sol["failureReason"]), ("error", reason))
        when = time.strftime("%H:%M", time.localtime(sol["retryAt"]))
        quiet, = self.notices(parent, "Not started, still at a usage limit")
        self.assertIn(f"Sol (until {when})", quiet["text"]); self.assertFalse(quiet["isError"])
        self.assertEqual(len(self.notices(parent, "Team member stopped")), 1)
        self.assertIn(sol["id"], parent.chat["team"]["queue"])

    def test_an_untagged_panel_message_does_not_restart_a_limited_lead(self):
        parent = self.service([[self.limit()], [response("Captain plan")], [response("Captain again")]])
        boss, captain, member = self.configure(parent, (0, 1, 1), ("boss", "captain", "member"))
        self.send(parent); self.finish(parent)
        self.send(parent, "Carry on"); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [1, 1, 1])
        self.assertEqual([m["status"] for m in (boss, captain, member)], ["error", "done", "ready"])
        team = parent.chat["team"]  # The same addressees, sent to a running Panel.
        self.assertEqual([m["name"] for m, _ in chat_team.queue_update(team, [boss["id"], captain["id"]], tagged=False)], ["Sol"])
        self.assertEqual((boss["status"], captain["status"], team["status"]), ("error", "queued", "working"))

    def test_a_message_to_a_fully_limited_team_is_kept_and_ends_at_once(self):
        parent, (sol,) = self.parked()
        self.send(parent, "Anyone there?"); self.finish(parent)
        self.assertEqual(self.requests(), 1)
        self.assertEqual((sol["status"], parent.chat["team"]["status"], parent.chat["status"]), ("error",) * 3)
        saved = self.store.load(parent.chat["id"])["entries"]
        self.assertEqual([e["text"] for e in saved if e["kind"] == "user"][-1], "Anyone there?")

    def test_tag_resume_and_start_each_lift_the_hold_and_try_once(self):
        actions = {
            "tag": lambda parent, sol: self.send(parent, "@Sol try again", tagged=True),
            "resume member": lambda parent, sol: parent.handle({"command": "team_resume", "id": parent.chat["id"], "member": sol["id"]}),
            "resume all": lambda parent, sol: parent.handle({"command": "team_resume", "id": parent.chat["id"]}),
            "start": lambda parent, sol: parent.handle({"command": "team_member_start", "id": parent.chat["id"], "member": sol["id"]})}
        for name, action in actions.items():
            for outcome in (response("Back"), self.limit()):
                with self.subTest(name, outcome=type(outcome).__name__):
                    parent, (sol, kim) = self.parked((0, 1), [[outcome]])
                    action(parent, sol); self.finish(parent)
                    sol = parent.chat["team"]["members"][0]
                    self.assertEqual(len(self.transports[2].requests), 1)
                    if isinstance(outcome, dict):
                        self.assertEqual(sol["status"], "done"); self.assertFalse(parent.chat["team"]["limits"])
                        self.assertFalse({"failureKind", "retryAt"} & set(sol))
                    else:
                        self.assertEqual(sol["status"], "error"); self.assertTrue(chat_team.usage_hold(parent.chat["team"], sol))

    def test_resuming_one_member_does_not_restart_its_limited_peers(self):
        roster = []
        parent = self.service([[self.limited(2)], [self.after(lambda: roster[0], call("read_file", {"path": "missing"}))], [response("Back")]])
        roster.extend(self.configure(parent))
        self.send(parent); self.finish(parent)
        parent.handle({"command": "team_resume", "id": parent.chat["id"], "member": roster[0]["id"]}); self.finish(parent)
        self.assertEqual([m["status"] for m in parent.chat["team"]["members"]], ["done", "error"])
        self.assertEqual(self.requests(), 3)

    def test_an_update_to_a_running_team_leaves_it_parked_reset_atit_is_tagged(self):
        roster, steps = [], []
        def busy(payload, cancel, delta):
            steps.append(1); until(lambda: len(steps) > 1)
            return response("Kim done")
        parent = self.service([[self.limit(), response("Sol is back")], [busy, response("Read the update"), response("Read the tag")]])
        roster.extend(self.configure(parent, (0, 1)))
        sol = roster[0]
        self.send(parent)
        self.wait_for(lambda: sol["status"] == "error" and steps)
        parent.handle({"command": "steer", "id": parent.chat["id"], "text": "Also check the docs"})
        self.assertEqual((sol["status"], len(self.transports[0].requests)), ("error", 1))
        rows = [e["text"] for e in parent.chat["entries"]]
        self.assertTrue(rows[rows.index("Also check the docs") + 1].startswith("Not started, still at a usage limit: Sol (until "))
        self.assertTrue(any(e.get("event") == "entry" and "still at a usage limit" in e["entry"]["text"] for e in self.events))
        parent.handle({"command": "steer", "id": parent.chat["id"], "text": "@Sol try now", "mentions": self.chips(parent, "@Sol try now")})
        steps.append(1); self.finish(parent)
        self.assertEqual((sol["status"], len(self.transports[0].requests)), ("done", 2))
        self.assertEqual(len(self.notices(parent, "still at a usage limit")), 1)

    def test_a_failed_save_undoes_the_update_the_hold_change_and_the_notice(self):
        for text in ("Carry on", "@Sol try now"):
            parent, (sol, kim) = self.parked((0, 1))
            parent._working = True; self.addCleanup(setattr, parent, "_working", False)
            limits, rows = parent.chat["team"]["limits"], [e["id"] for e in parent.chat["entries"]]
            with patch.object(parent, "save", side_effect=OSError("disk full")), self.assertRaises(OSError):
                parent.interrupt_with_update({"id": parent.chat["id"], "text": text, "mentions": self.chips(parent, text)})
            self.assertEqual((parent.chat["team"]["limits"], [e["id"] for e in parent.chat["entries"]]), (limits, rows))
            self.assertEqual((sol["status"], sol["failureKind"]), ("error", "usage_limit"))

    def test_a_passed_hold_is_ignored(self):
        parent, (sol, kim) = self.parked((0, 1), [[response("Back")], [response("Carried on")]])
        sol["retryAt"] = parent.chat["team"]["limits"]["ollama/test|"]["until"] = time.time() - 1
        self.send(parent, "Carry on"); self.finish(parent)
        self.assertEqual([sol["status"], kim["status"]], ["done", "done"])
        self.assertEqual(self.notices(parent, "still at a usage limit"), [])

    def test_an_idle_roster_edit_keeps_the_hold_and_a_new_model_is_free_of_it(self):
        parent, _ = self.parked((0,), [[response("Back")]])
        sol, = self.configure(parent, (0,))
        self.send(parent, "Same model"); self.finish(parent)
        self.assertEqual((sol["status"], self.requests()), ("error", 1))
        spec = {"id": sol["id"], "choice": parent.models[1]["id"], "name": "Sol", "effort": "", "responsibility": "Sol"}
        parent.handle({"command": "configure_team", "id": parent.chat["id"], "enabled": True, "members": [spec], "request": "swap"})
        parent.handle({"command": "team_resume", "id": parent.chat["id"]}); self.finish(parent)
        sol, = parent.chat["team"]["members"]
        self.assertEqual((sol["status"], self.requests()), ("done", 2))
        self.assertNotIn("failureKind", sol)

    def test_http_429_still_gets_five_attempts(self):
        parent = self.service([[ModelRequestError("Provider returned HTTP 429; retry later", status=429, code="rate_limit_error")] * 5])
        member, = self.configure(parent, (0,))
        self.send(parent); self.finish(parent)
        self.assertEqual(self.requests(), 5)
        self.assertEqual(member["status"], "error")
        self.assertNotIn("failureKind", member); self.assertFalse(parent.chat["team"].get("limits"))
        self.assertIn("after 5 attempts", self.notices(parent, "Team member stopped")[0]["text"])

    # Resuming at the reset. The wall clock is moved; waits stay on the monotonic one.

    def jump(self, seconds):
        self.ahead += seconds

    def running(self, scripts, routes=(0, 1), **execution):
        """A Team kept running by its last member, which replies once released; the others are scripted."""
        self.ahead, real, self.release = 0, time.time, threading.Event()
        clock = patch.object(time, "time", lambda: real() + self.ahead); clock.start(); self.addCleanup(clock.stop)
        self.addCleanup(self.release.set)
        def busy(payload, cancel, delta):
            until(lambda: self.release.is_set() or cancel.is_set(), 8)
            return response("Kim done")
        parent = self.service([*scripts, [busy]])
        members = self.running_members = self.configure(parent, routes, **execution)
        self.send(parent)
        self.wait_for(lambda: all(m["status"] == "error" for m in members[:-1]) and self.transports[-1].requests)
        return parent, members

    def settle(self):
        """A few scheduler passes, for what must not happen."""
        time.sleep(.6)

    def test_the_setting_defaults_on_and_is_validated_and_carried(self):
        self.assertIs(chat_execution.settings()["resumeAtReset"], True)
        self.assertIs(chat_execution.policy({"execution": {"mode": "task"}})["resumeAtReset"], True)  # Saved before the setting.
        self.assertIs(chat_execution.policy({})["resumeAtReset"], True)
        for value in (None, 1, "yes"):
            with self.subTest(value=value), self.assertRaises(ValueError): chat_execution.settings({"resumeAtReset": value})
        parent = self.service([])
        self.configure(parent, resumeAtReset=False)
        self.assertIs(chat_team.public(parent.chat["team"])["execution"]["resumeAtReset"], False)
        self.configure(parent)  # A client that does not know the setting.
        self.assertIs(self.store.load(parent.chat["id"])["team"]["execution"]["resumeAtReset"], False)
        self.configure(parent, resumeAtReset=True)
        self.assertIs(parent.chat["team"]["execution"]["resumeAtReset"], True)

    def test_parked_members_resume_once_each_after_the_reset(self):
        peers = lambda: self.running_members[0]
        parent, (sol, luna, kim) = self.running(
            [[self.limited(3), response("Sol is back")],
             [self.after(peers, fixtures.decision("continue", "Verify")), response("Luna is back")]], (0, 0, 1))
        reset_at = sol["retryAt"]
        self.jump(reset_at - time.time() + 20); self.settle()  # Past the time, within the slack.
        self.assertEqual([sol["status"], luna["status"]], ["error", "error"])
        self.jump(11)
        self.wait_for(lambda: sol["status"] == luna["status"] == "done")
        self.release.set(); self.finish(parent)
        self.assertEqual([len(t.requests) for t in self.transports], [2, 2, 1])
        self.assertEqual([m["route"] for m in (sol, luna)], ["ollama/test"] * 2)
        notice, = self.notices(parent, "resumed")
        self.assertEqual(notice["text"], "Sol and Luna resumed: the usage limit on ollama/test reset at "
                         + time.strftime("%H:%M", time.localtime(reset_at)) + ".")
        self.assertFalse(notice["isError"])
        self.assertIn("Your previous stated next step: Verify", json.dumps(self.transports[1].requests[1]))
        self.assertNotIn("The user started another contribution", json.dumps(self.transports[0].requests[1]))
        self.assertEqual(parent.chat["team"]["limits"], {})
        self.assertFalse({"failureKind", "retryAt"} & set(sol))
        self.assertIn(notice, self.store.load(parent.chat["id"])["entries"])

    def test_with_the_setting_off_a_member_stays_parked(self):
        parent, (sol, kim) = self.running([[self.limit()]], resumeAtReset=False)
        self.assertNotIn("tried again", self.notices(parent)[0]["text"])
        self.assertIn("Only the user can resume it or change", chat_team._uncallable(sol, parent.chat["team"]))
        self.jump(9000); self.settle()
        self.release.set(); self.finish(parent)
        self.assertEqual((sol["status"], len(self.transports[0].requests)), ("error", 1))
        self.assertEqual(self.notices(parent, "resumed"), [])

    def test_a_member_is_resumed_at_most_three_times_a_run(self):
        parent, (sol, kim) = self.running([[self.limit()] * 4])
        self.assertIn("tried again after the reset", self.notices(parent)[0]["text"])
        self.assertIn("tried again after the reset", chat_team._uncallable(sol, parent.chat["team"]))
        for count in (1, 2, 3):
            before = sol["retryAt"]
            self.jump(8100)
            self.wait_for(lambda: sol["status"] == "error" and sol.get("retryAt", 0) > before)
            self.assertEqual((sol["limitResumes"], len(self.transports[0].requests)), (count, count + 1))
        self.assertIn("Only the user can resume it or change", chat_team._uncallable(sol, parent.chat["team"]))
        self.assertNotIn("tried again", self.notices(parent, "Team member stopped")[-1]["text"])
        self.jump(8100); self.settle()
        self.release.set(); self.finish(parent)
        self.assertEqual((sol["status"], len(self.transports[0].requests), len(self.notices(parent, "resumed"))), ("error", 4, 3))
        chat_team.start_run(parent, new_input=True)
        self.assertNotIn("limitResumes", sol)

    def test_a_member_without_a_reset_time_stays_parked(self):
        parent, (sol, kim) = self.running([[self.limit("upgrade your plan")]])
        self.jump(30 * 86400); self.settle()
        self.release.set(); self.finish(parent)
        self.assertEqual((sol["status"], len(self.transports[0].requests)), ("error", 1))

    def test_a_lifted_or_replaced_hold_still_resumes_whoever_it_parked(self):
        parent, (sol, kim) = self.running([[self.limit(), response("Sol is back")]])
        with parent._mutex: parent.chat["team"]["limits"] = {}
        self.jump(8100); self.wait_for(lambda: sol["status"] == "done")
        self.release.set(); self.finish(parent)

    def test_a_waiting_question_holds_the_resume_back(self):
        parent, (sol, kim) = self.running([[self.limit()]])
        with parent._mutex: kim["status"] = "needs_input"
        self.jump(8100)
        self.assertEqual(chat_team.resume_limited(parent, "ollama/test|"), [])
        with parent._mutex: kim["status"] = "working"; self.jump(-8100)
        self.release.set(); self.finish(parent)

    def test_a_task_given_to_someone_else_is_not_taken_back(self):
        team = {"members": [], "dispatches": [{"task": "t", "to": "sol"}, {"task": "u", "to": "kim"}]}
        sol = {"id": "sol", "dispatch": {"task": "t"}}
        self.assertTrue(chat_team.resumes_at_reset(team, sol, 1))
        team["dispatches"].append({"task": "t", "to": "kim"})
        self.assertFalse(chat_team.resumes_at_reset(team, sol, 1))

    def test_a_stopped_run_resumes_nobody(self):
        parent, (sol, kim) = self.running([[self.limit()]])
        parent.handle({"command": "stop"}); self.finish(parent)
        self.jump(9000)
        self.assertEqual(chat_team.due_limits(parent.chat["team"]), ["ollama/test|"])
        self.assertEqual(chat_team.resume_limited(parent, "ollama/test|"), [])
        parent.cancel.clear()  # As a reopened Chat has it.
        self.assertEqual(chat_team.resume_limited(parent, "ollama/test|"), [])
        self.assertEqual((sol["status"], self.requests()), ("error", 2))

    def test_the_same_entry_point_restarts_an_ended_run_for_the_parked_members_alone(self):
        parent, (sol, kim) = self.parked((0, 1), [[response("Sol is back")]])
        ended = parent.chat["team"]["runID"]
        self.assertEqual(chat_team.due_limits(parent.chat["team"]), [])
        self.assertEqual(chat_team.due_limits(parent.chat["team"], sol["retryAt"] + 31), ["ollama/test|"])
        with patch.object(parent, "save", side_effect=OSError("disk full")), self.assertRaises(OSError):
            chat_team.resume_limited(parent, "ollama/test|")
        self.assertEqual((sol["status"], sol["failureKind"], parent.busy, parent.chat["team"]["runID"]), ("error", "usage_limit", False, ended))
        self.assertTrue(chat_team.usage_hold(parent.chat["team"], sol)); self.assertNotIn("limitResumes", sol)
        self.assertEqual(chat_team.resume_limited(parent, "ollama/test|"), [sol]); self.finish(parent)
        self.assertEqual([sol["status"], kim["status"], sol.get("limitResumes")], ["done", "done", None])  # A reply clears the count.
        self.assertEqual(self.requests(), 3)
        self.assertNotEqual(parent.chat["team"]["runID"], ended)
        self.assertEqual(len(self.notices(parent, "Sol resumed")), 1)
        self.assertEqual(chat_team.resume_limited(parent, "ollama/test|"), [])

    def test_a_restart_keeps_the_park_and_the_hold(self):
        parent, (sol, kim) = self.parked((0, 1))
        saved = self.store.load(parent.chat["id"])
        saved["team"]["status"] = "working"; saved["team"]["members"][1]["status"] = "waiting"
        self.assertTrue(chat_team.recover(saved, lambda *_: None))
        self.assertEqual(saved["team"]["limits"], parent.chat["team"]["limits"])
        self.assertEqual([saved["team"]["members"][0][key] for key in ("status", *chat_team.FAILURE_FIELDS)],
                         [sol[key] for key in ("status", *chat_team.FAILURE_FIELDS)])

    def test_a_reset_seconds_away_is_waited_out_once_in_the_request(self):
        with patch("chat_runtime.SHORT_RESET_SLACK", .05):
            parent = self.service([[self.limit("Resets in 0m0s"), response("Back")]])
            sol, = self.configure(parent, (0,))
            self.send(parent); self.finish(parent)
            self.assertEqual((sol["status"], self.requests()), ("done", 2))
            notice, = self.notices(parent)
            self.assertIn("5-hour usage limit resets in under a minute; trying once more", notice["text"])
            # Still at the limit: it parks, and says what was tried.
            parent = self.service([[self.limit("Resets in 1s"), self.limit("Resets in 40s")]])
            sol, = self.configure(parent, (0,))
            started = time.monotonic(); self.send(parent); self.finish(parent)
            self.assertGreaterEqual(time.monotonic() - started, 1)
            self.assertEqual((sol["status"], self.requests()), ("error", 2))
            self.assertIn("Tried once more after a short wait", self.notices(parent, "Team member stopped")[0]["text"])
            # Off, or a minute and more away: parked at once.
            for words, execution in (("Resets in 1s", {"resumeAtReset": False}), ("Resets in 1m5s", {})):
                parent = self.service([[self.limit(words)]])
                sol, = self.configure(parent, (0,), **execution)
                self.send(parent); self.finish(parent)
                self.assertEqual((sol["status"], self.requests()), ("error", 1))
                self.assertIn("Not retried", self.notices(parent)[0]["text"])

    def test_stop_ends_a_short_wait(self):
        parent = self.service([[self.limit("Resets in 50s")]])
        self.configure(parent, (0,))
        self.send(parent)
        self.wait_for(lambda: any("Waiting for a usage limit" in e.get("status", "") for e in self.events))
        parent.handle({"command": "stop"}); self.finish(parent)
        self.assertEqual((parent.chat["team"]["members"][0]["status"], self.requests()), ("stopped", 1))


if __name__ == "__main__":
    unittest.main()
