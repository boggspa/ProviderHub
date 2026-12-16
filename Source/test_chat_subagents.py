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

    def service(self, replies=(), children=(), rows=()):
        self.transport = FakeTransport(list(replies))
        self.transport.rows.extend(rows)
        self.transport.subagent_settings = lambda: self.settings and json.loads(json.dumps(self.settings))
        self.children = [FakeTransport(list(items)) for items in children]
        available = iter(self.children)
        parent = ChatService(self.store, self.transport, self.events.append, child_factory=lambda: next(available))
        parent.refresh(); parent.create(parent.models[0]["id"], str(self.root))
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
        parent = self.service(rows=[model("ollama/explorer", "x"), model("ollama/worker", "y"), model("ollama/back", "z")])
        self.use(slot("ollama/explorer|x", "explore"), slot("ollama/worker|y", "work"), slot("ollama/back|z", "background"))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Edit"})[0]),
                         ["ollama/worker|y", "ollama/explorer|x", "ollama/back|z", "ollama/test|"])
        self.assertEqual(plan_delegate(parent, {"task": "Later", "background": True})[0][0][0]["id"], "ollama/back|z")
        lanes = plan_delegate(parent, {"tasks": [{"task": "One"}, {"task": "Two"}]})
        self.assertEqual([plan[0][0]["id"] for plan in lanes], ["ollama/explorer|x", "ollama/explorer|x"])

    def test_a_named_role_picks_its_tagged_slots_in_list_order(self):
        parent = self.service(rows=[model("ollama/a", "a"), model("ollama/b", "b"), model("ollama/c", "c")])
        self.use(slot("ollama/a|a", "work"), slot("ollama/b|b", "design", "browser"), slot("ollama/c|c", "browser"))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Page", "role": "browser"})[0]),
                         ["ollama/b|b", "ollama/c|c", "ollama/a|a", "ollama/test|"])
        lanes = plan_delegate(parent, {"tasks": [{"task": "Look", "role": "design"}, {"task": "Read"}]})
        self.assertEqual([plan[0][0]["id"] for plan in lanes], ["ollama/b|b", "ollama/a|a"])

    def test_spread_rotates_untagged_and_shared_roles_across_helpers(self):
        parent = self.service(rows=[model("ollama/a", "a"), model("ollama/b", "b"), model("ollama/c", "c")])
        self.use(slot("ollama/a|a"), slot("ollama/b|b"), slot("ollama/c|c"), unassigned="spread")
        lanes = plan_delegate(parent, {"tasks": [{"task": "One"}, {"task": "Two"}, {"task": "Three"}]})
        self.assertEqual([plan[0][0]["id"] for plan in lanes], ["ollama/a|a", "ollama/b|b", "ollama/c|c"])
        parent.subagent_spread = 1
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Next"})[0]),
                         ["ollama/b|b", "ollama/c|c", "ollama/a|a", "ollama/test|"])
        self.use(slot("ollama/a|a"), slot("ollama/b|b"), slot("ollama/c|c"))
        lanes = plan_delegate(parent, {"tasks": [{"task": "One"}, {"task": "Two"}]})
        self.assertEqual([plan[0][0]["id"] for plan in lanes], ["ollama/a|a", "ollama/a|a"])

    def test_review_prefers_another_model_than_the_parent(self):
        parent = self.service(rows=[model("ollama/a", "a")])
        self.use(slot("ollama/test|", "review"), slot("ollama/a|a", "review"))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Check", "role": "review"})[0]),
                         ["ollama/a|a", "ollama/test|"])

    def test_lanes_cannot_take_jobs_that_edit_or_browse(self):
        parent = self.service()
        self.use(slot("ollama/other|work", "work"))
        for role in ("work", "browser"):
            with self.subTest(role=role), self.assertRaisesRegex(ValueError, "read-only"):
                plan_delegate(parent, {"tasks": [{"task": "One", "role": role}, {"task": "Two"}]})
        with self.assertRaisesRegex(ValueError, "helper role"):
            plan_delegate(parent, {"task": "Task", "role": "boss"})

    def test_a_named_model_starts_the_list_and_strict_mode_refuses_others(self):
        parent = self.service(rows=[model("ollama/a", "a"), model("ollama/outside", "o")])
        self.use(slot("ollama/a|a", "work"))
        plan = plan_delegate(parent, {"task": "Task", "choice": "ollama/outside|o"})[0]
        self.assertEqual(self.routes(plan), ["ollama/outside|o", "ollama/a|a", "ollama/test|"])
        self.use(slot("ollama/a|a", "work"), strict=True)
        with self.assertRaisesRegex(ValueError, "ollama/a\\|a"):
            validate_delegate(parent, {"task": "Task", "choice": "ollama/outside|o"})
        self.assertEqual(validate_delegate(parent, {"task": "Task", "choice": "ollama/a|a"})[0]["id"], "ollama/a|a")

    def test_unoffered_slots_are_skipped_and_an_empty_list_falls_back_to_the_parent(self):
        parent = self.service(rows=[model("ollama/a", "a")])
        parent.models[-1]["supportsTools"] = False
        self.use(slot("gone/model|", "work"), slot("ollama/a|a", "work"), slot("ollama/other|work"))
        self.assertEqual(self.routes(plan_delegate(parent, {"task": "Task"})[0]), ["ollama/other|work", "ollama/test|"])
        self.use(slot("gone/model|", "work"), strict=True)
        self.assertEqual(plan_delegate(parent, {"task": "Task", "choice": "ollama/other|work"}),
                         [[(parent.models[1], "")]])

    def test_efforts_come_from_the_call_then_the_slot_where_supported(self):
        parent = self.service(rows=[model("ollama/a", "a")])
        parent.models[-1]["efforts"] = ["medium"]
        parent.chat["effort"] = "high"
        self.use(slot("ollama/a|a", "work", effort="medium"), slot("ollama/other|work", effort="low"))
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
                              rows=[model("ollama/first", "f"), model("ollama/second", "s")])
        self.use(slot("ollama/first|f", "work"), slot("ollama/second|s", "work"))
        self.send(parent)
        helper = parent.chat["agents"][0]
        requests = self.children[0].requests
        self.assertEqual([(item["model"], item["_provider_hub_account"]) for item in requests],
                         [("ollama/first", "f"), ("ollama/second", "s")])
        # The new model starts from the task alone.
        self.assertEqual(len(requests[1]["messages"]), 1)
        self.assertEqual((helper["status"], helper["route"], helper["label"]), ("ready", "ollama/second", "ollama/second"))
        notice = next(item for item in helper["entries"] if item["kind"] == "notice")
        self.assertIn("ollama/first failed before acting (upstream unavailable). Continuing on ollama/second.", notice["text"])
        result = parent.chat["messages"][-2]["content"][0]
        self.assertFalse(result["is_error"])
        self.assertIn("ollama/second (ready; ollama/first failed before acting)", result["content"][0]["text"])
        self.assertIn("Answer from the fallback", result["content"][0]["text"])

    def test_a_helper_that_acted_never_moves_to_another_model(self):
        read = {"role": "assistant", "content": [{"type": "tool_use", "id": "read-1", "name": "read_file",
                "input": {"path": "missing.txt"}}], "stop_reason": "tool_use", "usage": {}}
        parent = self.service([call("delegate", {"task": "Inspect"}), response("Parent done")],
                              [[read, ValueError("upstream unavailable")]],
                              rows=[model("ollama/first", "f"), model("ollama/second", "s")])
        self.use(slot("ollama/first|f", "work"), slot("ollama/second|s", "work"))
        self.send(parent)
        helper = parent.chat["agents"][0]
        self.assertEqual(helper["status"], "error")
        self.assertEqual({item["model"] for item in self.children[0].requests}, {"ollama/first"})
        self.assertTrue(parent.chat["messages"][-2]["content"][0]["is_error"])

    def test_the_parent_model_is_the_last_fallback(self):
        parent = self.service([call("delegate", {"task": "Inspect"}), response("Parent done")],
                              [[ValueError("first down"), ValueError("second down"), response("Parent model answered")]],
                              rows=[model("ollama/first", "f"), model("ollama/second", "s")])
        self.use(slot("ollama/first|f", "work"), slot("ollama/second|s"))
        self.send(parent)
        helper = parent.chat["agents"][0]
        self.assertEqual([item["model"] for item in self.children[0].requests],
                         ["ollama/first", "ollama/second", "ollama/test"])
        self.assertEqual((helper["status"], helper["route"]), ("ready", "ollama/test"))

    def test_spread_moves_on_after_each_launch(self):
        parent = self.service([call("delegate", {"task": "One"}), call("delegate", {"task": "Two"}, "call-two"),
                               response("Parent done")], [[response("First")], [response("Second")]],
                              rows=[model("ollama/a", "a"), model("ollama/b", "b")])
        self.use(slot("ollama/a|a"), slot("ollama/b|b"), unassigned="spread")
        self.send(parent)
        self.assertEqual([agent["route"] for agent in parent.chat["agents"]], ["ollama/a", "ollama/b"])
        self.assertEqual(parent.subagent_spread, 2)


if __name__ == "__main__":
    unittest.main()
