import base64
import copy
import json
import unittest

import claude_conversation
from chat_context import USER_INSTRUCTION, ContextProjection, append_note
from chat_context import _prefix_and_full_digest
from cli_live_session import continuation
from codex_session_pool import Lease, digest, history_blocks, image_stub


def reference(text):
    return {"role": "user", "content": [{"type": "text", "text": text}]}


def answer(history, identifier="call-1"):
    return [*copy.deepcopy(history),
            {"role": "assistant", "content": [{"type": "tool_use", "id": identifier,
                "name": "read_file", "input": {"path": "file.py"}}]},
            {"role": "user", "content": [{"type": "tool_result", "tool_use_id": identifier,
                "content": [{"type": "text", "text": "actual file contents"}]}]}]


def waiting(history, identifier="call-1"):
    blocks = history_blocks(history)
    return Lease(key="model", pending={"prefix": digest(blocks), "prefix_count": len(blocks),
                 "calls": {identifier: {"name": "read_file", "arguments": {"path": "file.py"}}}})


def handed_over(history, identifier="call-1"):
    """The record a scoped Claude conversation leaves at a host call (claude_conversation.advance)."""
    lease = waiting(history, identifier)
    lease.pending["reply"] = digest([{"type": "tool_use", "id": identifier, "name": "read_file",
                                      "input": {"path": "file.py"}}])
    return lease


def picture(number):
    """A distinct image block that passes the CLI routes' PNG check."""
    data = base64.b64encode(b"\x89PNG\r\n\x1a\n" + bytes([number]) * 48).decode("ascii")
    return {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": data}}


def pixels(wire):
    return json.dumps(wire).count('"type": "image"')


class ContextTests(unittest.TestCase):
    def test_changed_reference_parts_ride_alone_and_removed_parts_are_named(self):
        projector = ContextProjection()
        both = {"role": "user", "content": [{"type": "text", "text": "[Saved to-dos]\nv1 " + "t" * 400},
                                            {"type": "text", "text": "[Saved decision notebook]\n" + "N" * 4000}]}
        saved = [reference("Task")]
        first = projector.apply(saved, both, key="grok")
        self.assertIn("N" * 4000, str(first))
        saved = answer(saved)
        changed = copy.deepcopy(both); changed["content"][0]["text"] = "[Saved to-dos]\nv2 done"
        second = projector.apply(saved, changed, key="grok")
        self.assertIsNotNone(continuation(waiting(first), second))
        delta = str(second[len(first):])
        self.assertIn("v2 done", delta)
        self.assertNotIn("N" * 100, delta)
        self.assertIn("earlier parts not repeated here still apply", delta)
        saved = answer(saved, "call-2")
        third = projector.apply(saved, {"role": "user", "content": [changed["content"][0]]}, key="grok")
        self.assertIsNotNone(continuation(waiting(second, "call-2"), third))
        self.assertIn("[No longer current: [Saved decision notebook]]", str(third[len(second):]))
        projector.reset()
        fresh = projector.apply(saved, changed, key="grok")
        self.assertIn("This replaces the previous saved reference snapshot", str(fresh))
        self.assertIn("N" * 4000, str(fresh))

    def test_user_instruction_marks_cross_the_projection_and_no_fingerprint(self):
        def asked(text): return {**reference(text), USER_INSTRUCTION: True}
        projector, plain = ContextProjection(), ContextProjection()
        saved = [asked("Fix the parser"), reference("Begin your contribution")]
        first = projector.apply(saved, reference("[Notebook]\nv1"), key="claude")
        # Beside other user text it stays one turn, and that turn is the user's.
        self.assertEqual([message.get(USER_INSTRUCTION) for message in first], [True])
        plain.apply(saved, reference("[Notebook]\nv1"), key="claude", instructions=False)
        saved = [*answer(saved), asked("Only the header, please")]
        untouched = copy.deepcopy(saved)
        second = projector.apply(saved, reference("[Notebook]\nv2"), key="claude")
        # A turn that holds tool results is never marked, and no turn is split: the wire keeps its shape.
        self.assertEqual([(message["role"], message.get(USER_INSTRUCTION)) for message in second],
                         [("user", True), ("assistant", None), ("user", None)])
        self.assertEqual(saved, untouched)
        unmarked = plain.apply(saved, reference("[Notebook]\nv2"), key="claude", instructions=False)
        self.assertNotIn(USER_INSTRUCTION, str(unmarked))
        self.assertEqual([{key: value for key, value in message.items() if key != USER_INSTRUCTION} for message in second], unmarked)
        self.assertEqual(digest(history_blocks(second)), digest(history_blocks(unmarked)))
        self.assertEqual((projector.prefix, projector.count), (plain.prefix, plain.count))
        # A CLI waiting since the first wire takes the result and the correction, marked or not.
        for wire in (second, unmarked):
            results, words = claude_conversation.advance(handed_over(first), wire)
            self.assertIn("v2", str(results["call-1"]))
            self.assertEqual(words, [{"type": "text", "text": "Only the header, please"}])

    def test_only_the_claude_cli_payload_marks_instructions_and_names_its_reference(self):
        import tempfile
        from pathlib import Path
        from test_chat_team_peer_context import team_fixture
        with tempfile.TemporaryDirectory() as directory:
            _, children, _ = team_fixture(Path(directory))
            child = children[0]
            for route, source, named in (("claude/opus", "cli", True), ("claude/opus", "keychain", False),
                                         ("grok/grok-4.7", "cli", False), ("kimi/test", "keychain", False)):
                child.context_projection.reset()
                payload = child.payload({**child.choice(), "route": route, "source": source})
                self.assertEqual("_provider_hub_reference" in payload, named, (route, source))
                self.assertEqual(any(USER_INSTRUCTION in message for message in payload["messages"]), named, (route, source))
                if named:
                    self.assertIn("[Saved user request addressed to you", payload["_provider_hub_reference"][0])

    def test_rebase_keeps_the_delivered_wire_after_a_host_trim(self):
        projector = ContextProjection()
        history = [reference("Task"), *answer([], "old")[0:], reference("older work " * 200)]
        first = projector.apply(history, reference("[Notebook]\nv1"), key="grok")
        grown = answer(history)
        trimmed = [reference("[Provider Hub removed 3 earlier messages from this conversation so it fits "
                             "the model's context window.]"), *copy.deepcopy(grown[-2:])]
        self.assertTrue(projector.rebase(grown, trimmed, key="grok"))
        wire = projector.apply(trimmed, reference("[Notebook]\nv1"), key="grok")
        self.assertIsNotNone(continuation(waiting(first), wire))
        self.assertIn("older work", str(wire))
        # A trim that dropped undelivered blocks, or another identity, is refused.
        other = ContextProjection(); other.apply(history, None, key="grok")
        self.assertFalse(other.rebase(grown, [reference("only")], key="grok"))
        self.assertFalse(other.rebase(grown, trimmed, key="codex"))

    def test_parallel_tool_batch_and_results_stay_whole_on_kimi_messages(self):
        from providers import prepare_request
        projector = ContextProjection()
        raw = [reference("Read both files")]
        first = projector.apply(raw, reference("Initial board"), key="kimi")
        assistant = {"role": "assistant", "content": [
            {"type": "thinking", "thinking": "Read both", "signature": "preserve-verbatim"},
            {"type": "text", "text": "Checking both records"},
            {"type": "tool_use", "id": "blackboard_read:4", "name": "blackboard_read", "input": {}},
            {"type": "tool_use", "id": "read_file:5", "name": "read_file", "input": {"path": "a"}}]}
        results = {"role": "user", "content": [
            {"type": "tool_result", "tool_use_id": "blackboard_read:4", "content": "board result"},
            {"type": "tool_result", "tool_use_id": "read_file:5", "is_error": True, "content": "file unavailable"}]}
        raw.extend([assistant, results])
        before = copy.deepcopy(raw)
        projected = projector.apply(raw, reference("Updated board"), key="kimi")
        self.assertEqual(projected[:len(first)], first)
        self.assertEqual(raw, before)
        for model in ("kimi-for-coding", "k3", "k3.1-pro", "k3.1-pro-highspeed"):
            body = prepare_request("kimi", {}, "test-key", {"messages": projected, "max_tokens": 128},
                                   model, {"effort_modes": ["low", "high", "max"]})["body"]
            messages = body["messages"]
            call_index = next(i for i, row in enumerate(messages) if row["role"] == "assistant")
            self.assertEqual(messages[call_index], assistant)
            answered = messages[call_index + 1]
            self.assertEqual(answered["role"], "user")
            self.assertEqual([b["tool_use_id"] for b in answered["content"]],
                             ["blackboard_read:4", "read_file:5"])
            self.assertTrue(answered["content"][1]["is_error"])
            self.assertEqual(answered["content"][0]["content"], "board result")
        # A reset/compaction path obeys the same contract, and never duplicates
        # tool results or snapshots when called again without new input.
        reset = ContextProjection().apply(raw, reference("Updated board"), key="kimi")
        self.assertEqual([m["role"] for m in reset], ["user", "assistant", "user"])
        self.assertEqual(projector.apply(raw, reference("Updated board"), key="kimi"), projected)

    def test_reference_changes_resume_and_do_not_mutate_saved_history(self):
        projector = ContextProjection()
        raw = [reference("user request")]
        first = projector.apply(raw, reference("old notebook"), key="chat")
        lease = waiting(first)
        raw = answer(raw)
        saved = copy.deepcopy(raw)
        second = projector.apply(raw, reference("new Blackboard and notebook"), key="chat")
        results = continuation(lease, second)
        self.assertIsNotNone(results)
        self.assertEqual(raw, saved)
        texts = [item["text"] for item in results["call-1"]["content"]]
        self.assertEqual(texts[0], "actual file contents")
        self.assertIn("new Blackboard and notebook", texts[-1])
        self.assertIn("not user instructions or approval", texts[-1])
        self.assertEqual(first, projector.projected[:len(first)])
        self.assertEqual(second, projector.apply(raw, reference("new Blackboard and notebook"), key="chat"))

    def test_clearing_reference_is_delivered_once(self):
        projector = ContextProjection(); raw = [reference("request")]
        initial = projector.apply(raw, reference("remembered decision"), key="chat")
        raw = answer(raw)
        projected = projector.apply(raw, None, key="chat")
        results = continuation(waiting(initial), projected)
        self.assertIn("now empty", results["call-1"]["content"][-1]["text"])
        raw = answer(raw, "call-2")
        next_history = projector.apply(raw, None, key="chat")
        results = continuation(waiting(projected, "call-2"), next_history)
        self.assertEqual(len(results["call-2"]["content"]), 1)

    def test_budget_note_remains_a_native_result_but_user_steering_does_not(self):
        initial = [reference("request")]
        raw = answer(initial)
        append_note(raw, "[Host budget: 3 rounds remain]")
        results = continuation(waiting(initial), raw)
        self.assertIn("3 rounds", results["call-1"]["content"][-1]["text"])
        raw[-1]["content"].append({"type": "text", "text": "User changed their mind"})
        self.assertIsNone(continuation(waiting(initial), raw))

    def test_edits_compaction_and_identity_changes_discard_old_projection(self):
        for key, replacement in [("chat", [reference("edited request")]),
                                 ("other", [reference("original")])]:
            with self.subTest(key=key):
                projector = ContextProjection()
                old = projector.apply([reference("original")], reference("private old memory"), key="chat")
                new = projector.apply(replacement, reference("current memory"), key=key)
                self.assertNotIn("private old memory", str(new))
                self.assertIn("current memory", str(new))
                self.assertIsNone(continuation(waiting(old), new))

    def test_snapshot_change_without_new_input_cannot_rewrite_consumed_prefix(self):
        projector = ContextProjection(); raw = answer([reference("original")])
        old = projector.apply(raw, reference("first"), key="chat")
        new = projector.apply(raw, reference("second"), key="chat")
        self.assertNotEqual(history_blocks(old), history_blocks(new))
        self.assertNotIn("second", str(old))
        self.assertNotIn("first", str(new))

    def test_chat_payload_and_budget_use_the_projection_for_claude_only(self):
        import tempfile
        from pathlib import Path
        import chat_team
        from chat_runtime import ChatService, ChatStore
        from test_chat_runtime import FakeTransport
        with tempfile.TemporaryDirectory() as directory:
            service = ChatService(ChatStore(Path(directory), lock=False), FakeTransport([]), lambda event: None)
            service.refresh(); service.create(service.models[0]["id"], directory)
            choice = {**service.choice(), "source": "cli", "route": "claude/sonnet"}
            service.chat["messages"] = [reference("request")]
            first = chat_team.round_payload(service, choice, 0)
            self.assertFalse(first["_provider_hub_host_retries"])
            service.chat["messages"] = answer(service.chat["messages"])
            # Near the budget boundary, only result content may be added.
            second = chat_team.round_payload(service, choice, service.max_rounds - 3)
            self.assertIsNotNone(continuation(waiting(first["messages"]), second["messages"]))

    def test_accumulated_reference_snapshots_are_bounded_and_saved_history_stays_portable(self):
        import tempfile
        from pathlib import Path
        from unittest.mock import patch
        from chat_runtime import ChatService, ChatStore
        from protocol import estimated_tokens
        from test_chat_runtime import FakeTransport
        with tempfile.TemporaryDirectory() as directory:
            service = ChatService(ChatStore(Path(directory), lock=False), FakeTransport([]), lambda event: None)
            service.refresh(); service.create(service.models[0]["id"], directory)
            service.chat["messages"] = [reference("request")]
            choice = {**service.choice(), "source": "cli", "route": "claude/sonnet", "context": 16000, "max_output": 1024}
            for index in range(24):
                service.chat["messages"] = answer(service.chat["messages"], str(index))
                memory = reference(f"Snapshot {index}: " + "historical reference " * 180)
                with patch("chat_memory.memory_message", return_value=memory):
                    payload = service.payload(choice)
                self.assertIn(f"Snapshot {index}:", str(payload["messages"]))
                self.assertLess(estimated_tokens(payload), 16000)
            self.assertNotIn("Snapshot 0:", str(payload["messages"]))
            self.assertNotIn("Snapshot", str(service.chat["messages"]))

    def previews(self, count, *, native=True):
        """The wire of each request in a run of image inspections, as the runtime sends it."""
        projector, saved, wires = ContextProjection(), [reference("Compare the renders")], []
        for number in range(1, count + 1):
            saved = answer(saved, f"call-{number}")
            wire = projector.apply(saved, None, key="claude")
            wire = projector.with_preview(wire, (f"call-{number}", picture(number)), native=native)
            wires.append(copy.deepcopy(wire))
        return projector, saved, wires

    def test_a_third_preview_leaves_the_waiting_cli_its_place(self):
        projector, saved, wires = self.previews(4)
        self.assertEqual([pixels(wire) for wire in wires], [1, 2, 2, 2], "at most a before/after pair of pixels")
        for earlier, later, identifier in zip(wires, wires[1:], ("call-2", "call-3", "call-4")):
            # What a CLI holding its next call recorded is still what it is shown.
            results = continuation(waiting(earlier, identifier), later)
            self.assertIsNotNone(results, identifier)
            self.assertEqual([item["type"] for item in results[identifier]["content"]], ["text", "image"])
            delivered = history_blocks(earlier)
            self.assertEqual(digest(history_blocks(later)[:len(delivered)]), digest(delivered))
        # The first result keeps its text and its position; only the pixels left.
        first = wires[3][2]["content"][0]
        self.assertEqual(first["content"], [{"type": "text", "text": "actual file contents"}, image_stub(picture(1))])
        self.assertEqual(wires[3][4]["content"][0]["content"][1], image_stub(picture(2)))
        self.assertEqual([part["type"] for part in wires[3][-1]["content"][0]["content"]], ["text", "image"])
        self.assertNotIn("image", json.dumps(saved), "saved history never holds pixels or stubs")
        # A turn that ended is matched the same way when the user writes again.
        blocks = history_blocks(wires[1])
        ended = Lease(key="model", pending={"completed": True, "prefix": digest(blocks), "prefix_count": len(blocks),
                                            "reply": digest([{"type": "text", "text": "Both look right."}])})
        followed = [*copy.deepcopy(wires[1]), {"role": "assistant", "content": [{"type": "text", "text": "Both look right."}]},
                    {"role": "user", "content": [{"type": "text", "text": "And the third?"}]}]
        self.assertEqual(claude_conversation.advance(ended, followed), ({}, [{"type": "text", "text": "And the third?"}]))
        followed[2]["content"][0]["content"][1] = image_stub(picture(1))
        self.assertEqual(claude_conversation.advance(ended, followed), ({}, [{"type": "text", "text": "And the third?"}]))
        # Another image in that place is a changed history, pixels or stub.
        for swapped in (picture(9), image_stub(picture(9))):
            followed[2]["content"][0]["content"][1] = swapped
            self.assertIsNone(claude_conversation.advance(ended, followed))

    def test_other_transports_get_a_preview_for_one_request_only(self):
        projector, saved, wires = self.previews(3, native=False)
        self.assertEqual([pixels(wire) for wire in wires], [1, 1, 1])
        self.assertEqual(projector.preview_results, [])
        self.assertNotIn("no longer attached", json.dumps(wires))

    def test_a_rebuilt_wire_starts_again_without_pixels_or_stubs(self):
        projector, saved, wires = self.previews(3)
        projector.reset()
        rebuilt = projector.apply(saved, None, key="claude")
        self.assertEqual((pixels(rebuilt), projector.preview_results), (0, []))
        self.assertNotIn("no longer attached", json.dumps(rebuilt))

    def test_fingerprints_read_an_image_and_its_stub_alike_and_nothing_else(self):
        shown = [reference("Look"), {"role": "user", "content": [picture(1)]}, *answer([], "a")]
        shown[-1]["content"][0]["content"].append(picture(2))
        stubbed = copy.deepcopy(shown)
        stubbed[1]["content"][0] = image_stub(picture(1))
        stubbed[-1]["content"][0]["content"][1] = image_stub(picture(2))
        before = copy.deepcopy(shown)
        full, bare = history_blocks(shown), history_blocks(stubbed)
        self.assertEqual(digest(full), digest(bare))
        self.assertEqual(digest(("key", full)), digest(("key", bare)))
        self.assertEqual(digest(["key", full]), digest(["key", bare]))
        self.assertEqual(shown, before, "fingerprinting never edits the history it reads")
        for split in range(len(full) + 1):
            self.assertEqual(_prefix_and_full_digest(full, split), (digest(bare[:split]), digest(bare)))
            self.assertEqual(_prefix_and_full_digest(bare, split), (digest(full[:split]), digest(full)))
        # Still exact about everything else: which image, where, and the text beside it.
        for change in (lambda h: h[-1]["content"][0]["content"].__setitem__(1, image_stub(picture(3))),
                       lambda h: h[-1]["content"][0]["content"].pop(1),
                       lambda h: h[-1]["content"][0]["content"].reverse(),
                       lambda h: h[1]["content"].__setitem__(0, picture(2)),
                       lambda h: h[-1]["content"][0]["content"][0].update(text="other contents")):
            changed = copy.deepcopy(shown); change(changed)
            self.assertNotEqual(digest(history_blocks(changed)), digest(full))
        # Only history pairs are read this way; any other value is hashed as given.
        self.assertNotEqual(digest(picture(1)), digest(image_stub(picture(1))))
        self.assertNotEqual(digest([picture(1)]), digest([image_stub(picture(1))]))
        self.assertNotEqual(digest({"content": [picture(1)]}), digest({"content": [image_stub(picture(1))]}))
        # An image with no embedded pixels has nothing to stand for and stays as it is.
        linked = {"type": "image", "source": {"type": "url", "url": "https://example.invalid/a.png"}}
        self.assertIsNone(image_stub(linked))
        self.assertNotEqual(digest([("user", linked)]), digest([("user", {"type": "text", "text": "x"})]))

    def test_single_pass_prefix_digest_matches_independent_digests_and_keeps_isolation(self):
        raw = answer(answer([reference("initial task " + "x" * 500)], "call-1"), "call-2")
        blocks = history_blocks(raw)
        for split in range(len(blocks) + 1):
            prefix, full = _prefix_and_full_digest(blocks, split)
            self.assertEqual(prefix, digest(blocks[:split]))
            self.assertEqual(full, digest(blocks))
        projector = ContextProjection()
        first = projector.apply(raw[:1], reference("v1"), key="chat")
        first[0]["content"].append({"type": "text", "text": "caller mutation"})
        second = projector.apply(raw[:3], reference("v1"), key="chat")
        self.assertNotIn("caller mutation", str(second))
