"""The Code tab's helper model list: settings, routing by role, guidance and failover."""
import json
import os
from pathlib import Path
import tempfile
import time
import unittest

import chat_subagents
from chat_agents import close_all_sides, delegate, plan_delegate, validate_delegate
from chat_runtime import ChatService, ChatStore, GatewayClient
from chat_sessions import ChatHost, SessionTransport
from hub_config import CHAT_SUBAGENT_SLOTS, normalize_chat_subagents
from test_chat_agents import call
from test_chat_runtime import FakeTransport, model, response


def slot(identifier, *roles, effort=""):
    return {"model": identifier, "roles": list(roles), "effort": effort}


class SettingsTests(unittest.TestCase):
    def test_normalizes_roles_into_display_order_and_fills_defaults(self):
        value = normalize_chat_subagents({"slots": [{"model": "a/b|", "roles": ["review", "explore"]}]})
        self.assertEqual(value, {"slots": [{"model": "a/b|", "roles": ["explore", "review"], "effort": ""}],
                                 "unassigned": "order", "strict": False})

    def test_an_empty_list_means_no_list(self):
        self.assertIsNone(normalize_chat_subagents(None))
        self.assertIsNone(normalize_chat_subagents({"slots": [], "unassigned": "spread"}))

    def test_rejects_malformed_lists(self):
        too_many = {"slots": [slot(f"p/m{index}|") for index in range(CHAT_SUBAGENT_SLOTS + 1)]}
        for value in (too_many, {"slots": [slot("p/m|"), slot("p/m|")]}, {"slots": [slot("p/m|", "dance")]},
                      {"slots": [slot("no-separator")]}, {"slots": [slot("|account")]},
                      {"slots": [slot("p/m|")], "unassigned": "random"}, {"slots": [slot("p/m|")], "strict": 1},
                      {"slots": [{"model": "p/m|", "colour": "red"}]}, {"slots": "p/m|"}, ["p/m|"]):
            with self.subTest(value=value), self.assertRaises(ValueError):
                normalize_chat_subagents(value)

    def test_gateway_client_rereads_the_settings_file_when_it_changes(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            client = GatewayClient(root)
            self.assertIsNone(client.subagent_settings())
            path = root / "settings.json"
            path.write_text(json.dumps({"chat_subagents": {"slots": [slot("ollama/test|", "work")]}}))
            self.assertEqual(client.subagent_settings()["slots"][0]["roles"], ["work"])
            path.write_text(json.dumps({"chat_subagents": {"slots": [slot("ollama/other|work", "review")],
                                                           "strict": True}}))
            later = time.time() + 5
            os.utime(path, (later, later))
            value = client.subagent_settings()
            self.assertEqual((value["slots"][0]["model"], value["strict"]), ("ollama/other|work", True))
            # A broken file leaves helpers on their parent's model.
            path.write_text("{")
            os.utime(path, (later + 5, later + 5))
            self.assertIsNone(client.subagent_settings())


class Harness(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.events = []
        self.store = ChatStore(self.root, lock=False)
        self.settings = None

    def service(self, replies=(), children=(), rows=(), own=0):
        """A chat on the catalogue's row `own`. Rows that stand for different models are on
        different providers, as a real catalogue lists them: two accounts of one provider
        are two logins or keys, which a helper never moves between by itself."""
        self.transport = FakeTransport(list(replies))
        self.transport.rows.extend(rows)
        self.transport.subagent_settings = lambda: self.settings and json.loads(json.dumps(self.settings))
        self.children = [FakeTransport(list(items)) for items in children]
        available = iter(self.children)
        parent = ChatService(self.store, self.transport, self.events.append, child_factory=lambda: next(available))
        parent.refresh(); parent.create(parent.models[own]["id"], str(self.root))
        self.addCleanup(lambda: close_all_sides(parent))
        return parent

    def use(self, *slots, unassigned="order", strict=False):
        self.settings = {"slots": list(slots), "unassigned": unassigned, "strict": strict}

    def routes(self, plan):
        return [row["id"] for row, _ in plan]


class RoutingTests(Harness):
    def test_without_a_list_helpers_stay_on_the_parent_model(self):
        parent = self.service()
        self.assertEqual(plan_delegate(parent, {"task": "Task"}), [[(parent.models[0], "")]])
        self.assertEqual(plan_delegate(parent, {"task": "Task", "role": "review"})[0][0][0]["id"], "ollama/test|")

    def test_the_form_of_a_call_implies_its_role(self):
        parent = self.service(rows=[model("one/explorer", "x"), model("two/worker", "y"), model("three/back", "z")])
        self.use(slot("one/explorer|x", "explore"), slot("two/worker|y", "work"), slot("three/back|z", "background"))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Edit"})[0]),
                         ["two/worker|y", "one/explorer|x", "three/back|z", "ollama/test|"])
        self.assertEqual(plan_delegate(parent, {"task": "Later", "background": True})[0][0][0]["id"], "three/back|z")
        lanes = plan_delegate(parent, {"tasks": [{"task": "One"}, {"task": "Two"}]})
        self.assertEqual([plan[0][0]["id"] for plan in lanes], ["one/explorer|x", "one/explorer|x"])

    def test_a_named_role_picks_its_tagged_slots_in_list_order(self):
        parent = self.service(rows=[model("one/a", "a"), model("two/b", "b"), model("three/c", "c")])
        self.use(slot("one/a|a", "work"), slot("two/b|b", "design", "browser"), slot("three/c|c", "browser"))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Page", "role": "browser"})[0]),
                         ["two/b|b", "three/c|c", "one/a|a", "ollama/test|"])
        lanes = plan_delegate(parent, {"tasks": [{"task": "Look", "role": "design"}, {"task": "Read"}]})
        self.assertEqual([plan[0][0]["id"] for plan in lanes], ["two/b|b", "one/a|a"])

    def test_spread_rotates_untagged_and_shared_roles_across_helpers(self):
        parent = self.service(rows=[model("one/a", "a"), model("two/b", "b"), model("three/c", "c")])
        self.use(slot("one/a|a"), slot("two/b|b"), slot("three/c|c"), unassigned="spread")
        lanes = plan_delegate(parent, {"tasks": [{"task": "One"}, {"task": "Two"}, {"task": "Three"}]})
        self.assertEqual([plan[0][0]["id"] for plan in lanes], ["one/a|a", "two/b|b", "three/c|c"])
        parent.subagent_spread = 1
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Next"})[0]),
                         ["two/b|b", "three/c|c", "one/a|a", "ollama/test|"])
        self.use(slot("one/a|a"), slot("two/b|b"), slot("three/c|c"))
        lanes = plan_delegate(parent, {"tasks": [{"task": "One"}, {"task": "Two"}]})
        self.assertEqual([plan[0][0]["id"] for plan in lanes], ["one/a|a", "one/a|a"])

    def test_review_prefers_another_model_than_the_parent(self):
        parent = self.service(rows=[model("one/a", "a")])
        self.use(slot("ollama/test|", "review"), slot("one/a|a", "review"))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Check", "role": "review"})[0]),
                         ["one/a|a", "ollama/test|"])

    def test_a_role_beside_tasks_is_every_lanes_that_names_none(self):
        parent = self.service(rows=[model("one/a", "a"), model("two/b", "b")])
        self.use(slot("one/a|a", "explore"), slot("two/b|b", "review"))
        lanes = plan_delegate(parent, {"tasks": [{"task": "One"}, {"task": "Two", "role": "explore"}], "role": "review"})
        self.assertEqual([plan[0][0]["id"] for plan in lanes], ["two/b|b", "one/a|a"])
        # A job lanes cannot do is refused for what it is, not for where it was written.
        with self.assertRaisesRegex(ValueError, "read-only"):
            plan_delegate(parent, {"tasks": [{"task": "One"}, {"task": "Two"}], "role": "work"})
        with self.assertRaisesRegex(ValueError, "cannot be combined with task"):
            plan_delegate(parent, {"tasks": [{"task": "One"}, {"task": "Two"}], "task": "Three"})

    def test_lanes_cannot_take_jobs_that_edit_or_browse(self):
        parent = self.service()
        self.use(slot("ollama/other|work", "work"))
        for role in ("work", "browser"):
            with self.subTest(role=role), self.assertRaisesRegex(ValueError, "read-only"):
                plan_delegate(parent, {"tasks": [{"task": "One", "role": role}, {"task": "Two"}]})
        with self.assertRaisesRegex(ValueError, "helper role"):
            plan_delegate(parent, {"task": "Task", "role": "boss"})

    def test_a_named_model_starts_the_list_and_strict_mode_refuses_others(self):
        parent = self.service(rows=[model("one/a", "a"), model("two/outside", "o")])
        self.use(slot("one/a|a", "work"))
        plan = plan_delegate(parent, {"task": "Task", "choice": "two/outside|o"})[0]
        self.assertEqual(self.routes(plan), ["two/outside|o", "one/a|a", "ollama/test|"])
        self.use(slot("one/a|a", "work"), strict=True)
        with self.assertRaisesRegex(ValueError, "one/a\\|a"):
            validate_delegate(parent, {"task": "Task", "choice": "two/outside|o"})
        self.assertEqual(validate_delegate(parent, {"task": "Task", "choice": "one/a|a"})[0]["id"], "one/a|a")

    def test_unoffered_slots_are_skipped_and_an_empty_list_falls_back_to_the_parent(self):
        parent = self.service(rows=[model("two/b", "b"), model("one/a", "a")])
        parent.models[-1]["supportsTools"] = False
        self.use(slot("gone/model|", "work"), slot("one/a|a", "work"), slot("two/b|b"))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Task"})[0]), ["two/b|b", "ollama/test|"])
        self.use(slot("gone/model|", "work"), strict=True)
        self.assertEqual(plan_delegate(parent, {"task": "Task", "choice": "ollama/other|work"}),
                         [[(parent.models[1], "")]])

    def test_efforts_come_from_the_call_then_the_slot_where_supported(self):
        parent = self.service(rows=[model("two/b", "b"), model("one/a", "a")])
        parent.models[-1]["efforts"] = ["medium"]
        parent.chat["effort"] = "high"
        self.use(slot("one/a|a", "work", effort="medium"), slot("two/b|b", effort="low"))
        self.assertEqual([level for _, level in plan_delegate(parent, {"task": "Task"})[0]], ["medium", "low", "high"])
        self.assertEqual([level for _, level in plan_delegate(parent, {"task": "Task", "effort": "high"})[0]],
                         ["medium", "high", "high"])
        with self.assertRaisesRegex(ValueError, "reasoning level"):
            plan_delegate(parent, {"task": "Task", "effort": "ultra"})

    def test_guidance_lists_offered_slots_only_while_a_list_is_set(self):
        parent = self.service(rows=[model("ollama/a", "a")])
        self.assertNotIn("Helper models the user chose", parent.payload(parent.choice())["system"])
        self.use(slot("gone/model|", "work"), slot("ollama/a|a", "review", "design", effort="high"), strict=True)
        system = parent.payload(parent.choice())["system"]
        self.assertIn("1. ollama/a · a (choice `ollama/a|a`): review, design; effort high", system)
        self.assertNotIn("gone/model", system)
        self.assertIn(chat_subagents.ROLE_GUIDANCE, system)
        self.assertIn("a choice outside the list is refused", system)
        delegate_tool = next(tool for tool in parent.payload(parent.choice())["tools"] if tool["name"] == "delegate")
        self.assertEqual(delegate_tool["input_schema"]["properties"]["role"]["enum"], list(chat_subagents.ROLES))


class FailoverTests(Harness):
    def send(self, parent):
        parent.handle({"command": "send", "id": parent.chat["id"], "text": "Parent task"})
        parent.thread.join(5)
        self.assertFalse(parent.busy)

    def test_a_model_that_fails_before_acting_hands_the_task_to_the_next(self):
        parent = self.service([call("delegate", {"task": "Inspect"}), response("Parent done")],
                              [[ValueError("upstream unavailable"), response("Answer from the fallback")]],
                              rows=[model("one/first", "f"), model("two/second", "s")])
        self.use(slot("one/first|f", "work"), slot("two/second|s", "work"))
        self.send(parent)
        helper = parent.chat["agents"][0]
        requests = self.children[0].requests
        self.assertEqual([(item["model"], item["_provider_hub_account"]) for item in requests],
                         [("one/first", "f"), ("two/second", "s")])
        # The new model starts from the task alone.
        self.assertEqual(len(requests[1]["messages"]), 1)
        self.assertEqual((helper["status"], helper["route"], helper["label"]), ("ready", "two/second", "two/second"))
        notice = next(item for item in helper["entries"] if item["kind"] == "notice")
        self.assertIn("one/first failed before acting (upstream unavailable). Continuing on two/second.", notice["text"])
        result = parent.chat["messages"][-2]["content"][0]
        self.assertFalse(result["is_error"])
        self.assertIn("two/second (ready; one/first failed before acting)", result["content"][0]["text"])
        self.assertIn("Answer from the fallback", result["content"][0]["text"])

    def test_a_helper_that_acted_never_moves_to_another_model(self):
        read = {"role": "assistant", "content": [{"type": "tool_use", "id": "read-1", "name": "read_file",
                "input": {"path": "missing.txt"}}], "stop_reason": "tool_use", "usage": {}}
        parent = self.service([call("delegate", {"task": "Inspect"}), response("Parent done")],
                              [[read, ValueError("upstream unavailable")]],
                              rows=[model("one/first", "f"), model("two/second", "s")])
        self.use(slot("one/first|f", "work"), slot("two/second|s", "work"))
        self.send(parent)
        helper = parent.chat["agents"][0]
        self.assertEqual(helper["status"], "error")
        self.assertEqual({item["model"] for item in self.children[0].requests}, {"one/first"})
        self.assertTrue(parent.chat["messages"][-2]["content"][0]["is_error"])

    def test_the_parent_model_is_the_last_fallback(self):
        parent = self.service([call("delegate", {"task": "Inspect"}), response("Parent done")],
                              [[ValueError("first down"), ValueError("second down"), response("Parent model answered")]],
                              rows=[model("one/first", "f"), model("two/second", "s")])
        self.use(slot("one/first|f", "work"), slot("two/second|s"))
        self.send(parent)
        helper = parent.chat["agents"][0]
        self.assertEqual([item["model"] for item in self.children[0].requests],
                         ["one/first", "two/second", "ollama/test"])
        self.assertEqual((helper["status"], helper["route"]), ("ready", "ollama/test"))

    def test_spread_moves_on_after_each_launch(self):
        parent = self.service([call("delegate", {"task": "One"}), call("delegate", {"task": "Two"}, "call-two"),
                               response("Parent done")], [[response("First")], [response("Second")]],
                              rows=[model("one/a", "a"), model("two/b", "b")])
        self.use(slot("one/a|a"), slot("two/b|b"), unassigned="spread")
        self.send(parent)
        self.assertEqual([agent["route"] for agent in parent.chat["agents"]], ["one/a", "two/b"])
        self.assertEqual(parent.subagent_spread, 2)


LIMIT = ValueError("You've hit your usage limit. Your limit resets at 6pm.")


class AccountTests(Harness):
    """A helper holds one account per provider: moving down its list never changes account."""
    FIRST, SECOND, OTHER = "claude/opus|cli:", "claude/opus|cli:second", "codex/gpt|cli:"

    def logins(self, replies=(), children=(), **options):
        """Two logins of one provider and one of another, after the fixture's own two rows."""
        return self.service(replies, children, rows=[model("claude/opus", "cli:"), model("claude/opus", "cli:second"),
                                                     model("codex/gpt", "cli:")], **options)

    send = FailoverTests.send

    def test_a_list_with_two_accounts_of_a_provider_gives_each_helper_only_one(self):
        parent = self.logins()
        self.use(slot(self.FIRST, "work"), slot(self.SECOND, "work"), slot(self.OTHER))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Edit"})[0]), [self.FIRST, self.OTHER, "ollama/test|"])
        # Spread still starts helpers on each account the user listed; none holds both.
        self.use(slot(self.FIRST), slot(self.SECOND), slot(self.OTHER), unassigned="spread")
        lanes = plan_delegate(parent, {"tasks": [{"task": "One"}, {"task": "Two"}, {"task": "Three"}]})
        self.assertEqual([self.routes(plan) for plan in lanes],
                         [[self.FIRST, self.OTHER, "ollama/test|"], [self.SECOND, self.OTHER, "ollama/test|"],
                          [self.OTHER, self.FIRST, "ollama/test|"]])
        # A model the call names keeps its account in the same way.
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Edit", "choice": self.SECOND})[0]),
                         [self.SECOND, self.OTHER, "ollama/test|"])

    def test_the_parents_own_model_is_no_fallback_from_another_account_of_its_provider(self):
        parent = self.logins(own=3)  # the chat itself runs on the second login
        self.assertEqual(parent.choice()["id"], self.SECOND)
        self.use(slot(self.FIRST, "work"), slot(self.OTHER))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Edit"})[0]), [self.FIRST, self.OTHER])
        # On the parent's own account it closes the list as before.
        self.use(slot(self.OTHER, "work"))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Edit"})[0]), [self.OTHER, self.SECOND])
        # Other models of one account are the same account.
        same = self.service(rows=[model("claude/opus", "cli:"), model("claude/sonnet", "cli:")], own=2)
        self.use(slot("claude/sonnet|cli:", "work"))
        self.assertEqual(self.routes(plan_delegate(same, {"task": "Edit"})[0]), ["claude/sonnet|cli:", "claude/opus|cli:"])

    def test_a_usage_limit_moves_a_helper_to_another_provider_never_to_the_other_account(self):
        parent = self.logins([call("delegate", {"task": "Inspect"}), response("Parent done")],
                             [[LIMIT, response("Answer from the other provider")]])
        self.use(slot(self.FIRST, "work"), slot(self.SECOND, "work"), slot(self.OTHER))
        self.send(parent)
        self.assertEqual([(item["model"], item["_provider_hub_account"]) for item in self.children[0].requests],
                         [("claude/opus", "cli:"), ("codex/gpt", "cli:")])
        self.assertEqual(parent.chat["agents"][0]["status"], "ready")

    def test_with_only_the_other_account_left_the_helper_stops_and_reports(self):
        parent = self.logins([call("delegate", {"task": "Inspect"}), response("Parent done")], [[LIMIT]], own=3)
        self.use(slot(self.FIRST, "work"))
        self.send(parent)
        helper = parent.chat["agents"][0]
        self.assertEqual([(item["model"], item["_provider_hub_account"]) for item in self.children[0].requests],
                         [("claude/opus", "cli:")], "the parent's own login is never tried by itself")
        self.assertEqual((helper["status"], helper["account"]), ("error", "cli:"))
        result = parent.chat["messages"][-2]["content"][0]
        self.assertTrue(result["is_error"])
        self.assertIn("claude/opus (error):\nHelper produced no final answer. Its model request failed: You've hit your usage limit.",
                      result["content"][0]["text"])


class HostTests(unittest.TestCase):
    """The list as the app runs a chat: through ChatHost and each session's own transport.

    Every other test here puts the reader on a fake transport. Real chats use
    chat_sessions.SessionTransport, which had no such reader, so a saved list
    never applied: helpers ran on their parent's model and prompts never named it.
    """
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.requests = []
        test = self

        class Client(FakeTransport):
            """A gateway client as the Host makes one for each session: the real settings reader."""
            def __init__(self):
                super().__init__([])
                self.root = test.root
                self.rows.append(model("one/helper", "h"))
                self.subagent_settings = GatewayClient(test.root).subagent_settings

            def stream(self, payload, cancel, delta):
                test.requests.append(json.loads(json.dumps(payload)))
                if len(test.requests) > 6: raise ValueError("The scripted chat did not settle.")
                if payload["model"] == "one/helper": return response("Helper answer")
                if "tool_result" in json.dumps(payload["messages"]): return response("Parent done")
                return call("delegate", {"task": "Inspect"})

        self.host = ChatHost(ChatStore(self.root, lock=False), Client(), lambda event: None, child_factory=Client)
        self.host.models = Client().catalogue()
        self.addCleanup(self.host.shutdown)

    def run_chat(self):
        workspace = self.root / "project"
        workspace.mkdir(exist_ok=True)
        self.host.handle({"command": "create", "choice": self.host.models[0]["id"], "workspace": str(workspace)})
        chat = self.host.view_id
        service = self.host.session(chat)
        self.assertIsInstance(service.transport, SessionTransport)
        self.host.handle({"command": "send", "chat": chat, "id": chat, "text": "Parent task"})
        deadline = time.monotonic() + 6
        while (self.host.active(service) or service.thread and service.thread.is_alive()) and time.monotonic() < deadline:
            time.sleep(.005)
        self.assertFalse(self.host.active(service), "the chat did not settle")
        return service

    def test_a_saved_list_reaches_a_real_chats_prompt_and_routes_its_helper(self):
        (self.root / "settings.json").write_text(json.dumps({"chat_subagents": {"slots": [slot("one/helper|h", "work")]}}))
        service = self.run_chat()
        self.assertIn("Helper models the user chose for delegate, in priority order:\n1. one/helper · h (choice `one/helper|h`): work",
                      self.requests[0]["system"])
        self.assertEqual([(item["model"], item["_provider_hub_account"]) for item in self.requests],
                         [("ollama/test", ""), ("one/helper", "h"), ("ollama/test", "")])
        helper = service.chat["agents"][0]
        self.assertEqual((helper["route"], helper["account"], helper["status"]), ("one/helper", "h", "ready"))

    def test_without_a_saved_list_a_real_chats_helper_stays_on_its_parents_model(self):
        service = self.run_chat()
        self.assertNotIn("Helper models the user chose", self.requests[0]["system"])
        self.assertEqual({item["model"] for item in self.requests[:2]}, {"ollama/test"})
        self.assertIsNone(service.transport.subagent_settings())


if __name__ == "__main__":
    unittest.main()
