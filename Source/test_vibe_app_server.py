"""A Vibe turn over Mistral's app-server: one process, native steering, exact tokens, real reasons.

``Wire`` stands in for ``vibe-app-server``. Its messages have the shapes the
real 3.1.4 sent on 23 Dec 2026, and its host calls go over the real bridge.
"""
import itertools
import json
import os
from pathlib import Path
import queue
import tempfile
from threading import Event, Thread
import time
import tomllib
import unittest
from unittest.mock import patch

from chat_runtime import ModelRequestError, retryable_request, usage_limit
from cli_routes import relay_cli_turn
from cli_session import CliSessionError
from host_tools_mcp import exchange
from test_vibe_cli_agent import HOST_TOOLS, FakeSession
import vibe_app_server as app
import vibe_cli_agent as vibe

SPENT = {"usagePercentage": 100.0, "resetAt": "2027-01-01T00:00:00Z", "paygEnabled": False}


class Wire:
    """A Vibe child. Each turn runs the next script on its own thread, as Vibe runs its programs."""

    refuses = {}  # method -> error, for a request Vibe turns down
    budget = {"usagePercentage": 20.0, "resetAt": "2027-01-01T00:00:00Z", "paygEnabled": False}

    def __init__(self, argv, *, cwd, env, scripts, **_kwargs):
        self.env, self.scripts = env, scripts
        self.config = tomllib.loads((Path(env["VIBE_HOME"]) / "config.toml").read_text())
        self.requests, self.answers = [], []
        self._ids, self._turns, self._calls = itertools.count(1), itertools.count(1), itertools.count(1)
        self._news, self._waiting, self._totals = queue.Queue(), {}, [0, 0, 0]
        self._eof, self.returncode, self.process = False, None, None
        self.turn, self.steered = "", []

    # -- the hub's side
    def request(self, method, params, timeout=None):
        self.requests.append((method, params))
        if method in self.refuses:
            return {"error": self.refuses[method]}
        if method == "turn/start":
            self.turn = f"turn-{next(self._turns)}"
            Thread(target=self.scripts.pop(0), args=(self,), daemon=True).start()
        elif method == "turn/steer":
            self.steered.append(params["message"][0]["text"])
        elif method == "turn/interrupt":
            self.end("interrupted")
        elif method == "callback/result":
            answer = params["result"]
            kind = answer["output"]["decision"]["type"]
            self.answers.append(kind)
            self._waiting.pop(answer["callbackId"]).put(kind)
        return {"result": {
            "initialize": {"serverInfo": {"name": "vibe-app-server", "version": "3.1.4"}},
            "session/start": {"state": {"session": {"id": "s1"}}},
            "runtime/read": {"runtime": {"config": {"activeModel": {"thinking": "high", "thinkingLevels": ["low", "high"]}}}},
            "turn/start": {"turn": {"id": self.turn}},
            "account/read": {"account": {"status": "ready", "budget": self.budget}},
        }.get(method, {})}

    def notify(self, method, params):
        self.requests.append((method, params))

    def send(self, data):
        item = json.loads(data)
        if "method" in item:
            self.requests.append((item["method"], item["params"]))

    def events(self, timeout):
        limit = time.monotonic() + timeout
        while (left := limit - time.monotonic()) > 0:
            try:
                yield self._news.get(timeout=left)
            except queue.Empty:
                return

    def close(self):
        self.returncode, self._eof = 0, True

    def asked(self, method):
        return [params for name, params in self.requests if name == method]

    # -- Vibe's side, for scripts
    def news(self, method, **params):
        self._news.put({"jsonrpc": "2.0", "method": method, "params": {"sessionId": "s1", **params}})

    def say(self, *pieces):
        entry = f"assistant-{next(self._calls)}"
        self.news("history/entryAdded", entry={"id": entry, "type": "message", "role": "assistant",
                                               "content": [{"type": "text", "text": pieces[0]}]})
        for piece in pieces[1:]:
            self.news("history/entryUpdated", entryId=entry,
                      patch=[{"op": "append", "path": "/content/0/text", "value": piece}])
        self.news("history/entryUpdated", entryId=entry, patch=[
            {"op": "replace", "path": "/generationStatus", "value": "completed"},
            {"op": "replace", "path": "/content", "value": [{"type": "text", "text": "".join(pieces)}]}])

    def counted(self, prompt, completion, cached=0, context=None):
        """One model request finished."""
        self._totals = [total + part for total, part in zip(self._totals, (prompt, completion, cached))]
        self.news("session/statsUpdated", stats={
            **dict(zip(("sessionPromptTokens", "sessionCompletionTokens", "sessionCachedTokens"), self._totals)),
            "contextTokens": context or prompt + completion})

    def effect(self, name, arguments, *, asks=True):
        """Announce a tool call and, when it asks, wait for the hub's decision: its entry id, or None when refused."""
        entry = f"effect-{next(self._calls)}"
        detail = {"toolName": name, "input": arguments}
        self.news("history/entryAdded", entry={"id": entry, "type": "effect", "detail": detail,
                                               "state": {"status": "running", "outputText": ""}})
        if not asks:
            return entry
        self._waiting[callback := "approval-" + entry] = decision = queue.Queue()
        self._news.put({"jsonrpc": "2.0", "id": next(self._ids), "method": "callback/call", "params": {"callback": {
            "callbackId": callback, "relatedEntryId": entry, "detail": {"kind": "approval", "effect": detail}}}})
        return entry if decision.get(timeout=5) == "approve" else self.settle(entry, "failed")

    def settle(self, entry, status, output=None):
        self.news("history/entryUpdated", entryId=entry, patch=[
            {"op": "add", "path": "/state/output", "value": output}, {"op": "replace", "path": "/state/status", "value": status}])

    def call(self, tool, arguments, *, asks=True):
        """A program's call to a host tool: what the host returned."""
        if (entry := self.effect("mcp_host." + tool, arguments, asks=asks)) is None:
            return None
        tools = json.loads(Path(self.config["mcp_servers"][0]["command"][-1]).read_text())
        result = exchange({"params": {"name": tool, "arguments": arguments}}, tools["bridge"])
        self.settle(entry, "completed")
        return (result or {"content": [{"text": "no answer"}]})["content"][0]["text"]

    def end(self, status="completed", *, error=None, stop=None):
        self.news("turn/completed", turn={"id": self.turn, "status": status, "error": error, "stopReason": stop})


class AppServerTurnTests(unittest.TestCase):
    def setUp(self):
        folder = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="phv-app-", dir="/tmp")))
        for name in ("vibe-acp", app.BINARY):
            (folder / name).touch(0o700)
        self.enterContext(patch.dict(os.environ, {"VIBE_HOME": str(folder)}))
        self.enterContext(patch.object(vibe, "_binary", return_value=str(folder / "vibe-acp")))
        self.enterContext(patch.object(vibe, "_UNUSABLE", set()))
        self.enterContext(patch.object(vibe, "StdioSession", side_effect=self.spawn))
        self.pool = vibe.SessionPool(vibe.cli_live_session.dispose, label="test Vibe")
        self.addCleanup(self.pool.close)
        self.children, self.scripts, self.history = [], [], []

    def spawn(self, argv, **options):
        fresh = Wire(argv, scripts=self.scripts, **options) if argv[0].endswith(app.BINARY) else FakeSession(argv, **options)
        self.children.append(fresh)
        return fresh

    def leg(self, *said, live=True, tools=HOST_TOOLS, **request):
        """One model request from the host: the adapter's events, with the reply added to the conversation."""
        from cli_routes import _messages_for_cli
        for content in said:
            self.history.append({"role": "user", "content": content})
        messages, _ = _messages_for_cli(self.history, None)
        request = {"model": "mistral-large-4-0", "tools": tools, "messages": messages, "chat_status_events": True, **request,
                   **({"history": list(self.history), "conversation": "chat:seat"} if live else {})}
        events = list(vibe.run_turn(request, timeout=5, pool=self.pool))
        reply = [{"type": "text", "text": text}] if (text := self.text(events)) else []
        reply += [{**{key: event[key] for key in ("id", "name", "input")}, "type": "tool_use"} for event in self.calls(events)]
        if reply:
            self.history.append({"role": "assistant", "content": reply})
        return events

    def text(self, events): return "".join(event["text"] for event in events if event["type"] == "text_delta")
    def calls(self, events): return [event for event in events if event["type"] == "tool_call"]
    def usage(self, events): return next((event["usage"] for event in events if event["type"] == "usage"), None)

    def result(self, events, text, *more):
        return [{"type": "tool_result", "tool_use_id": self.calls(events)[0]["id"], "content": text}, *more]


class LiveTurnTests(AppServerTurnTests):
    def test_one_process_serves_a_call_its_result_and_the_next_message(self):
        def reads(wire):
            wire.say("Reading", " it.")
            wire.counted(1000, 30, 600)
            wire.say(f"It says {wire.call('read_file', {'path': 'a.txt'})}.")
            wire.counted(1300, 8, 1000)
            wire.end()

        def again(wire):
            wire.say("alpha")
            wire.counted(1400, 2, 1300)
            wire.end()

        self.scripts += [reads, again]
        first = self.leg("Read a.txt")
        child, = self.children
        self.assertEqual(self.text(first), "Reading it.")
        self.assertEqual([(call["name"], call["input"]) for call in self.calls(first)], [("read_file", {"path": "a.txt"})])
        self.assertEqual(first[-1], {"type": "message_stop", "stop_reason": "tool_use"})
        self.assertEqual(self.usage(first), {"input_tokens": 400, "output_tokens": 30, "cache_read_input_tokens": 600,
                                             "context_tokens": 1030})
        # Unapproved while the host works: Vibe's 60 s program clock counts a running call, not a waiting one.
        self.assertEqual(child.answers, [])

        second = self.leg(self.result(first, "alpha"))
        self.assertEqual((self.text(second), child.answers), ("It says alpha.", ["approve"]))
        self.assertEqual(self.usage(second)["input_tokens"], 300)  # this leg's, not the session's 700
        self.assertEqual(second[-1]["stop_reason"], "end_turn")

        third = self.leg("Say it again")
        self.assertEqual((self.text(third), self.usage(third)["input_tokens"]), ("alpha", 100))
        self.assertEqual(child.asked("turn/start")[1]["message"], [{"type": "text", "text": "Say it again"}])
        self.assertEqual(len(self.children), 1)

    def test_each_message_in_a_step_is_a_paragraph_and_so_is_one_started_again(self):
        def script(wire):
            wire.say("Let me check", " the setup.")
            wire.say("Now the file.")
            broken = "assistant-broken"
            wire.news("history/entryAdded", entry={"id": broken, "type": "message", "role": "assistant",
                                                   "content": [{"type": "text", "text": "It says for"}]})
            wire.news("history/entryUpdated", entryId=broken, patch=[{"op": "replace", "path": "/content/0/text", "value": ""}])
            wire.news("turn/retrying", category="connection", detail="RemoteProtocolError")
            wire.news("history/entryUpdated", entryId=broken, patch=[{"op": "append", "path": "/content/0/text", "value": "It says"}])
            wire.news("history/entryUpdated", entryId=broken, patch=[
                {"op": "replace", "path": "/content", "value": [{"type": "text", "text": "It says 42."}]}])
            wire.end()

        self.scripts += [script, lambda wire: (wire.say("Yes."), wire.end())]
        self.assertEqual(self.text(self.leg("Read it")),
                         "Let me check the setup.\n\nNow the file.\n\nIt says for\n\nIt says 42.")
        # The breaks are part of the reply a follow-up is matched on.
        self.assertEqual((self.text(self.leg("Sure?")), len(self.children)), ("Yes.", 1))

    def test_a_programs_second_call_costs_no_tokens(self):
        def script(wire):
            wire.counted(1000, 30)
            wire.say(" ".join([wire.call("read_file", {"path": "a"}), wire.call("read_file", {"path": "b"})]))
            wire.counted(1100, 5)
            wire.end()

        self.scripts.append(script)
        first = self.leg("Read both")
        second = self.leg(self.result(first, "one"))
        self.assertEqual(self.calls(second)[0]["input"], {"path": "b"})
        self.assertEqual({key: self.usage(second)[key] for key in ("input_tokens", "output_tokens")},
                         {"input_tokens": 0, "output_tokens": 0})
        self.assertEqual(self.text(self.leg(self.result(second, "two"))), "one two")
        self.assertEqual(len(self.children), 1)

    def test_new_words_steer_the_running_turn_without_cancelling_it(self):
        def script(wire):
            built = wire.call("run_shell", {"command": "make"})
            wire.say(f"{built}; heard: {wire.steered[0]}")
            wire.end()

        self.scripts.append(script)
        first = self.leg("Build it")
        events = self.leg(self.result(first, "built", {"type": "text", "text": "Use the release build."}))
        child, = self.children
        self.assertEqual(self.text(events), "built; heard: Use the release build.")
        self.assertEqual(child.asked("turn/steer")[0]["expectedTurnId"], "turn-1")
        methods = [method for method, _ in child.requests]
        self.assertLess(methods.index("turn/steer"), methods.index("callback/result"))
        self.assertNotIn("turn/interrupt", methods)
        self.assertEqual(methods.count("turn/start"), 1)

    def test_a_steer_vibe_refuses_becomes_the_same_sessions_next_prompt(self):
        self.scripts += [lambda wire: wire.call("run_shell", {"command": "make"}), lambda wire: (wire.say("On it."), wire.end())]
        first = self.leg("Build it")
        with patch.object(Wire, "refuses", {"turn/steer": {"code": "not_steerable", "message": "no"}}):
            events = self.leg(self.result(first, "built", {"type": "text", "text": "Use the release build."}))
        child, = self.children
        self.assertEqual((self.text(events), events[-1]["stop_reason"]), ("On it.", "end_turn"))
        self.assertEqual(len(child.asked("turn/interrupt")), 1)
        prompt = child.asked("turn/start")[1]["message"][0]["text"]
        self.assertLess(prompt.index("built"), prompt.index("Use the release build."))

    def test_a_program_that_gave_up_hears_the_result_in_the_same_session(self):
        # A call Vibe ran without asking counts against the program's 60 s.
        gave_up = Event()

        def script(wire):
            Thread(target=wire.call, args=("run_shell", {"command": "make"}), kwargs={"asks": False}, daemon=True).start()
            gave_up.wait(5)
            wire.say("That was cancelled.")

        self.scripts += [script, lambda wire: (wire.say("Good."), wire.end())]
        first = self.leg("Build it")
        self.assertEqual(self.calls(first)[0]["name"], "run_shell")
        gave_up.set()
        time.sleep(0.05)
        events = self.leg(self.result(first, "built after all"))
        self.assertEqual((self.text(events), len(self.children)), ("Good.", 1))
        self.assertIn("built after all", self.children[0].asked("turn/start")[1]["message"][0]["text"])

    def test_a_lost_tool_server_gets_a_fresh_process(self):
        def lost(wire):
            wire.news("warning", warning={"code": "integrations_unavailable", "message": "MCP server 'host' failed to start"})
            wire.say("I have no tools.")
            wire.end()

        self.scripts += [lost, lambda wire: (wire.say("Fine."), wire.end())]
        self.assertEqual(self.text(self.leg("Hello")), "Fine.")
        self.assertEqual(len(self.children), 2)
        self.assertIsNotNone(self.children[0].returncode)


class OneStepTests(AppServerTurnTests):
    def test_a_host_call_ends_a_stateless_step(self):
        self.scripts.append(lambda wire: (wire.say("Reading."), wire.counted(1000, 30), wire.call("read_file", {"path": "a"})))
        events = self.leg("Read a", live=False, chat_status_events=False)
        self.assertEqual([event["type"] for event in events], ["text_delta", "usage", "tool_call", "message_stop"])
        self.assertEqual(self.usage(events), {"input_tokens": 1000, "output_tokens": 30})

    def test_the_session_starts_on_the_requested_model_with_only_the_hosts_tools(self):
        for effort, written in (("low", [{"sessionId": "s1", "reasoningEffort": "low", "sessionOnly": True}]),
                                ("high", []), ("xhigh", []), (None, [])):  # current; not on this model's list; default
            with self.subTest(effort=effort):
                self.scripts.append(lambda wire: wire.end())
                self.leg("Hi", live=False, effort=effort)
                start, = self.children[-1].asked("session/start")
                self.assertEqual((start["model"], start["agentConfig"]["enabledTools"], start["agentConfig"]["approvalPolicy"]),
                                 ("mistral-large-4-0", ["host_*"], "ask"))
                self.assertEqual(self.children[-1].asked("config/model/write"), written)

    def test_vibes_own_tools_are_refused(self):
        self.scripts.append(lambda wire: (wire.effect("file_system.bash", {"command": "ls"}), wire.say("Moving on."), wire.end()))
        events = self.leg("Look around", live=False)
        self.assertEqual((self.text(events), self.children[0].answers, self.calls(events)), ("Moving on.", ["deny"], []))

    def test_an_answer_cut_at_its_length_says_so(self):
        self.scripts.append(lambda wire: (wire.say("Once upon"), wire.end(stop="length")))
        self.assertEqual(self.leg("Tell me", live=False)[-1], {"type": "message_stop", "stop_reason": "max_tokens"})

    def test_a_retry_is_a_notice(self):
        self.scripts.append(lambda wire: (wire.news("turn/retrying", category="provider", detail="HTTP 500"), wire.end()))
        self.assertIn("HTTP 500", next(event["text"] for event in self.leg("Hi", live=False) if event["type"] == "status"))


class SearchTests(AppServerTurnTests):
    LIVE = {"live": True, "allowed_domains": []}

    def search(self, asked):
        def script(wire):
            entry = wire.effect("connector_web_search.web_search", {"query": "vibe release"})
            if entry is not None:
                wire.settle(entry, "completed", {"sources": [{"title": "Releases", "url": "https://example.com/r"},
                                                             {"title": "x", "url": "file:///etc/passwd"}]})
            wire.say("Found it." if entry else "No search.")
            wire.end()

        self.scripts.append(script)
        events = self.leg("What's new?", web_search=asked, live=False)
        return events, self.children[-1]

    def test_a_search_runs_and_reports_its_pages(self):
        events, child = self.search(self.LIVE)
        self.assertEqual([event for event in events if event["type"] == "web_search"], [
            {"type": "web_search", "id": "effect-1", "status": "in_progress"},
            {"type": "web_search", "id": "effect-1", "status": "completed", "action": {"type": "search", "query": "vibe release"},
             "results": [{"title": "Releases", "url": "https://example.com/r"}]}])
        self.assertEqual(self.text(events), "Found it.")
        self.assertEqual(child.asked("session/start")[0]["agentConfig"]["enabledTools"], ["host_*", "connector_web_search*"])
        self.assertEqual(child.env["VIBE_ENABLE_CONNECTORS"], "true")
        self.assertIn("connector_web_search.web_search", child.asked("turn/start")[0]["message"][0]["text"])

    def test_no_search_unless_asked_for_as_mistral_runs_it(self):
        # Mistral's search is always live and takes no list of sites.
        for asked in (None, {**self.LIVE, "live": False}, {**self.LIVE, "allowed_domains": ["example.com"]}):
            with self.subTest(asked=asked):
                events, child = self.search(asked)
                self.assertEqual((self.text(events), child.answers), ("No search.", ["deny"]))
                self.assertEqual(child.asked("session/start")[0]["agentConfig"]["enabledTools"], ["host_*"])
                self.assertEqual(child.env["VIBE_ENABLE_CONNECTORS"], "false")

    def test_a_search_does_not_cost_chat_its_live_session(self):
        # Chat sends the search back as blocks of its own in the reply.
        def script(wire):
            wire.settle(wire.effect("connector_web_search.web_search", {"query": "x"}), "completed", {"sources": []})
            wire.say("Found it.")
            wire.end()

        self.scripts += [script, lambda wire: (wire.say("Yes."), wire.end())]
        self.leg("What's new?", web_search=self.LIVE)
        self.history[-1]["content"][:0] = [
            {"type": "server_tool_use", "id": "srv1", "name": "web_search", "input": {"query": "x"}},
            {"type": "web_search_tool_result", "tool_use_id": "srv1", "content": []}]
        self.assertEqual(self.text(self.leg("Really?", web_search=self.LIVE)), "Yes.")
        self.assertEqual(len(self.children), 1)


class FallbackTests(AppServerTurnTests):
    def turn(self):
        return self.text(self.leg("Hi", live=False, tools=None))

    def test_another_protocol_falls_back_to_acp_and_is_remembered(self):
        with patch.object(Wire, "refuses", {"initialize": {"code": "invalid_params", "message": "unsupported"}}):
            self.assertEqual([self.turn(), self.turn()], ["hello", "hello"])
        self.assertEqual([type(child) for child in self.children], [Wire, FakeSession, FakeSession])
        self.assertFalse(vibe.searches())
        os.utime(vibe._binary().replace("vibe-acp", app.BINARY), (1, 1))  # updated: worth another try
        self.assertTrue(vibe.searches())

    def test_a_passing_failure_falls_back_for_that_turn_only(self):
        with patch.object(Wire, "refuses", {"session/start": {"code": "internal_error", "message": "busy"}}):
            self.assertEqual(self.turn(), "hello")
        self.scripts.append(lambda wire: (wire.say("Hi."), wire.end()))
        self.assertEqual(self.turn(), "Hi.")

    def test_a_missing_model_or_sign_in_is_said_and_not_retried_over_acp(self):
        for error, words in (({"code": "invalid_params", "message": "Unknown model: mistral-large-4-0"}, "no longer offers"),
                             ({"code": "unauthorized", "message": "Missing API key"}, "requires sign-in")):
            with self.subTest(words=words), patch.object(Wire, "refuses", {"session/start": error}):
                event, = self.leg("Hi", live=False)
                self.assertIn(words, event["message"])
        self.assertEqual([type(child) for child in self.children], [Wire, Wire])


class ReasonTests(AppServerTurnTests):
    """What a failed turn says, as the gateway words it, and what Chat makes of it."""

    def failed(self, error, budget=None):
        self.scripts.append(lambda wire: wire.end("failed", error=error))
        with patch.object(Wire, "budget", budget or Wire.budget):
            result = relay_cli_turn(iter(self.leg("Hi", live=False)), [].append, model="mistral-large-4-0")
        self.history.clear()
        self.assertEqual(result["usage"], {"input_tokens": 0, "output_tokens": 0})
        return ModelRequestError("Mistral CLI route failed: " + result["error"], status=result.get("http_status") or 502,
                                 code=result.get("error_code") or "api_error")

    def test_a_spent_plan_names_its_reset(self):
        error = self.failed({"code": "model_billing_denied", "message": "Vibe budget exhausted.", "details": {"httpStatus": 402}}, SPENT)
        self.assertEqual(str(error), "Mistral CLI route failed: Vibe budget exhausted · resets Jan 1, 2027 at 12:00 AM (UTC).")
        # A month away: Chat reads it once it is near enough to be believed.
        self.assertEqual(usage_limit(error, app.moment("2026-12-23T00:00:00Z"))["resetAt"], app.moment(SPENT["resetAt"]))
        self.assertFalse(retryable_request(error))

    def test_the_last_spent_allowance_decides_the_reset(self):
        windows = [{"name": "five_hour", "usagePercentage": 100, "resetsAt": "2026-12-23T15:00:00Z"},
                   {"name": "weekly", "usagePercentage": 100, "resetsAt": "2026-12-28T09:00:00Z"},
                   {"name": "monthly", "usagePercentage": 60, "resetsAt": "2027-01-01T00:00:00Z"}]
        self.assertEqual(app.spent_until({"usagePercentage": 60, "resetAt": SPENT["resetAt"], "windows": windows}),
                         app.moment("2026-12-28T09:00:00Z"))
        for budget in (None, {}, Wire.budget, {"usagePercentage": 100, "resetAt": "soon"}):
            self.assertIsNone(app.spent_until(budget))

    def test_a_day_vibe_names_gives_way_to_the_moment_it_sends(self):
        error = app.failure("You're out of Vibe allowance. It resets on January 1, 2027.", code="rate_limit",
                            reason="usage_limit", reset_at=SPENT["resetAt"], budget=self.fail)
        self.assertEqual(str(error), "You're out of Vibe allowance · resets Jan 1, 2027 at 12:00 AM (UTC).")
        weekly = "You've used your weekly included Vibe usage · resets Mon 09:00 UTC. Enable pay-as-you-go to keep going."
        self.assertEqual(str(app.failure(weekly, code="usage_limit", budget=self.fail)), weekly)

    def test_a_refused_payment_is_not_a_limit_that_comes_back(self):
        error = self.failed({"code": "model_billing_denied", "details": {"httpStatus": 402},
                             "message": "Please resolve your last payment failure to restore access."}, SPENT)
        self.assertIn("Please resolve your last payment failure to restore access.", str(error))
        self.assertIsNone(usage_limit(error, time.time()))
        self.assertFalse(retryable_request(error))

    def test_other_reasons_keep_mistrals_words(self):
        for error, words, retried in (
                ({"code": "model_stream_failed", "message": "Rate limit exceeded", "details": {"httpStatus": 429}}, "Rate limit exceeded", True),
                ({"code": "model_stream_failed", "message": "upstream error", "details": {"httpStatus": 503}}, "upstream error (HTTP 503)", True),
                ({"code": "invalid_api_key", "message": "The model provider refused this request: not on your plan",
                  "details": {"httpStatus": 403, "reason": "http_forbidden"}}, "not on your plan", False),
                ({"code": "invalid_api_key", "message": "Invalid API key", "details": {"httpStatus": 401}}, "requires sign-in", False)):
            with self.subTest(words=words):
                failure = self.failed(error)
                self.assertIn(words, str(failure))
                self.assertEqual((usage_limit(failure, time.time()), retryable_request(failure)), (None, retried))
        self.assertEqual(self.failed({"code": "context_too_long", "message": "x"}).code, "context_length_exceeded")

    def test_a_key_in_a_vendor_message_is_not_shown(self):
        shown = str(app.failure("bad key sk1234567890abcdef1234567890 for org"))
        self.assertNotIn("1234567890", shown)
        self.assertIn("bad key … for org", shown)


class UpdateTests(unittest.TestCase):
    def test_text_is_written_once_however_vibe_sends_it(self):
        server = app.AppServer(None)
        server.session_id = "s1"

        def seen(method, **params):
            with patch.object(server, "session") as session:
                session.events.return_value = [{"method": method, "params": {"sessionId": "s1", **params}}]
                return [event[1] for event in server.updates(timeout=0)]

        entry = {"id": "a", "type": "message", "role": "assistant", "content": []}
        self.assertEqual(seen("history/entryAdded", entry=entry), [])
        for patches, text in (
                ([{"op": "add", "path": "/content/0", "value": {"type": "text", "text": "One"}}], ["One"]),
                ([{"op": "append", "path": "/content/0/text", "value": " two"}], [" two"]),
                ([{"op": "replace", "path": "/content/0/text", "value": "One two three"}], [" three"]),
                ([{"op": "replace", "path": "/content", "value": [{"type": "text", "text": "One two three"}]}], []),
                ([{"op": "replace", "path": "/generationStatus", "value": "completed"}], [])):
            self.assertEqual(seen("history/entryUpdated", entryId="a", patch=patches), text)
        other = {"method": "history/entryAdded", "params": {"sessionId": "s2", "entry": {**entry, "id": "b"}}}
        with patch.object(server, "session") as session:
            session.events.return_value = [other]
            self.assertEqual(list(server.updates(timeout=0)), [])

    def test_a_slow_tool_server_does_not_fail_the_session(self):
        class Slow(Wire):
            def request(self, method, params, timeout=None):
                if method == "session/ready/wait":
                    raise CliSessionError("timed out")
                return super().request(method, params, timeout)

        with tempfile.TemporaryDirectory() as folder:
            Path(folder, "config.toml").touch()
            session = Slow([], cwd=folder, env={"VIBE_HOME": folder}, scripts=[])
            app.AppServer(session).open(folder, model="m", tools=[app.HOST_TOOLS])
            session.returncode = 1
            with self.assertRaises(CliSessionError):
                app.AppServer(session).open(folder, model="m", tools=[app.HOST_TOOLS])


if __name__ == "__main__":
    unittest.main()
