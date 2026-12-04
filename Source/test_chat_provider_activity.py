"""Regression checks for Codex's streamed activity lines."""

import copy
import json
from pathlib import Path
import tempfile
import unittest

from chat_provider_activity import LatestProviderActivity, uses_provider_activity
from chat_remote import project_entry
from chat_runtime import ChatService, ChatStore
from test_chat_reasoning import client, wire_answer, wire_message
from test_chat_runtime import model


class ProviderActivityTests(unittest.TestCase):
    def test_only_codex_and_openai_gpt_routes_use_activity(self):
        for route in ("codex/gpt-6-sol", "codex/sol", "openai/gpt-5"):
            self.assertTrue(uses_provider_activity(route), route)
        for route in (None, "codex", "codex/", "openai/o3", "openai/gpt-", "codexx/gpt-6",
                      "gemini/gpt-6", "ollama/openai/gpt-oss", "gpt-6"):
            self.assertFalse(uses_provider_activity(route), route)

    def test_latest_line_follows_fragments_breaks_and_summary_parts(self):
        activity = LatestProviderActivity(8192)
        self.assertEqual(activity.append(0, "Inspect"), "Inspect")
        self.assertEqual(activity.append(0, "ing the fixture.\r"), "Inspecting the fixture.")
        self.assertEqual(activity.append(0, "\n \nChecking "), "Checking")
        self.assertEqual(activity.append(0, "the tests. <!--"), "Checking the tests.")
        self.assertEqual(activity.append(0, " -->"), "Checking the tests.")
        self.assertEqual(activity.append(1, "\n <!-- -->"), "Checking the tests.")
        self.assertEqual(activity.append(1, "\nReviewing results."), "Reviewing results.")

    def test_a_full_previous_summary_cannot_hide_the_latest_line(self):
        activity = LatestProviderActivity(8)
        self.assertEqual(activity.append(0, "A very long line"), "A very l…")
        self.assertEqual(activity.append(0, " with more words"), "A very l…")
        self.assertEqual(activity.append(0, "\nCurrent"), "Current")
        self.assertEqual(activity.append(1, "\n"), "Current")
        self.assertEqual(activity.append(1, "Newest"), "Newest")

    def test_live_activity_and_saved_entry_keep_replay_and_remote_projection_separate(self):
        def activity(text, source_id):
            return {"type": "provider_hub_activity_delta", "text": text, "source_id": source_id, "index": 0}

        updates = [
            {"type": "provider_hub_reasoning_delta", "text": "Private trace"},
            activity("Inspecting ", "one"),
            activity("files.\nChecking the fixture.", "one"),
            activity("Running tests.", "two"),
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            store = ChatStore(root, lock=False)
            events = []
            transport = client(root, [wire_message(updates, wire_answer(0))])
            service = ChatService(store, transport, lambda event: events.append(copy.deepcopy(event)))
            service.models = [{**model("codex/gpt-6"), "source": "keychain"}]
            service.create(service.models[0]["id"], str(root))
            service.handle({"command": "send", "id": service.chat["id"], "text": "Check the fixture"})
            service.thread.join(5)
            self.assertFalse(service.busy)
            visible = [event["entry"] for event in events if event["event"] == "entry"
                       and event["entry"]["kind"] == "assistant"]
            self.assertEqual([entry.get("reasoningSummary") for entry in visible],
                             [None, "Inspecting", "Checking the fixture.", "Running tests.", "Running tests."])
            self.assertTrue(visible[-1]["recorded"])
            self.assertTrue(all("reasoningSeconds" not in entry for entry in visible))
            self.assertNotIn("Private trace", json.dumps(events))
            saved = store.load(service.chat["id"])
            self.assertEqual(saved["entries"][-1], visible[-1])
            self.assertEqual(saved["messages"][-1]["content"], [{"type": "text", "text": "Answer"}])
            self.assertNotIn("Running tests.", json.dumps(project_entry(saved["entries"][-1])))
