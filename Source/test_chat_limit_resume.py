"""A Team whose run ended with members parked at a usage limit starts again at the reset.

The Host's scheduler does it, from a time saved in the chat's header. Its clock
is injected, as in the scheduled-message tests; the pass that delivers runs on
the test's thread.
"""
import json
import unittest
from unittest.mock import patch

import chat_schedule
import chat_team
from chat_runtime import ModelRequestError
from test_chat_runtime import response
from test_chat_schedule import Fixture


def limit(words="Resets in 2h13m"):
    return ModelRequestError("You've hit your 5-hour limit \u00b7 " + words, status=502, code="api_error")


class LimitResumeTests(Fixture):
    def setUp(self):
        super().setUp()
        for target, value in (("chat_runtime.REQUEST_BACKOFF", (0, 0, 0, 0)), ("chat_runtime.random.uniform", lambda *_: 0)):
            stub = patch(target, value); stub.start(); self.addCleanup(stub.stop)

    def parked(self, peer=None, **execution):
        """A Team whose run ended with Sol at its limit. Luna, on another model, finished."""
        chat = self.create()
        self.host.handle({"command": "configure_team", "chat": chat, "request": "roster", "enabled": True,
                          "members": [{"name": name, "choice": self.host.models[index]["id"], "effort": "", "responsibility": ""}
                                      for index, name in enumerate(("Sol", "Luna"))],
                          "execution": {"mode": "contribution", **execution}})
        service = self.host.session(chat)
        self.assertTrue(chat_team.enabled(service.chat), self.events[-1])
        self.pending_children = [[limit()], [peer or response("Luna done")]]
        self.host.handle({"command": "send", "chat": chat, "id": chat, "request": "first", "text": "Work"})
        sol, luna = service.chat["team"]["members"]
        self.wait(lambda: len(self.clients) == 3)  # The chat's own connection and one for each member.
        self.started = 3
        if peer is None:
            self.wait(lambda: not service.busy)
            self.assertEqual((sol["status"], sol.get("failureKind"), luna["status"]), ("error", "usage_limit", "done"))
        return chat, service, sol, luna

    def due(self, sol): return sol["retryAt"] + chat_team.RESUME_SLACK

    def at(self, moment):
        self.now = moment
        self.host.scheduler.deliver()

    def notices(self, service, words):
        return [row for row in service.chat["entries"] if row["kind"] == "notice" and words in row["text"]]

    def test_the_reset_time_is_saved_in_the_header_and_not_in_the_chat(self):
        chat, service, sol, _ = self.parked()
        due = self.due(sol)
        self.assertEqual(self.host.headers[chat]["limitResumeAt"], due)
        with self.store.path(chat).open(encoding="utf-8") as stream:
            self.assertEqual(json.loads(stream.readline())["value"]["limitResumeAt"], due)
        self.assertNotIn("limitResumeAt", self.store.load(chat))
        self.assertEqual(self.host.scheduler.next_due(), due)
        self.assertEqual(chat_team.resume_header({"limitResumeAt": due}), {"limitResumeAt": due})
        for damaged in ("soon", True, -1, None):
            self.assertEqual(chat_team.resume_header({"limitResumeAt": damaged}), {})

    def test_the_team_starts_again_at_the_reset_for_the_parked_member_alone(self):
        chat, service, sol, luna = self.parked()
        due = self.due(sol)
        self.at(due - 5)
        self.assertEqual((sol["status"], service.busy, len(self.clients)), ("error", False, self.started))
        self.pending_children = [[response("Sol is back")]]
        self.at(due + 1)
        self.wait(lambda: not service.busy and sol["status"] == "done")
        self.assertEqual((len(self.clients), len(self.clients[-1].requests), luna["status"]), (self.started + 1, 1, "done"))
        self.assertEqual(len(self.notices(service, "Sol resumed: the usage limit on")), 1)
        self.assertFalse({"failureKind", "retryAt", "limitResumes"} & set(sol), "a reply clears the count of tries")
        self.assertNotIn("limitResumeAt", self.host.headers[chat])
        self.assertIsNone(self.host.scheduler.next_due())
        self.at(due + 3600)
        self.assertEqual(len(self.clients), self.started + 1)

    def test_a_restarted_host_learns_the_time_without_reading_a_transcript(self):
        chat, _, sol, _ = self.parked()
        due = self.due(sol)
        self.host.shutdown()
        with patch.object(self.store, "load", side_effect=AssertionError("a transcript was read at start")):
            restarted = self.start()
            self.assertEqual(restarted.headers[chat]["limitResumeAt"], due)
            self.assertEqual(restarted.scheduler.next_due(), due)
            self.now = due - 5
            restarted.scheduler.deliver()
        self.host = restarted
        self.pending_children = [[], [response("Sol is back")]]  # The reloaded chat connects first.
        self.now = due + 3 * 3600  # The Mac slept through the reset, or no Host ran.
        restarted.scheduler.deliver()
        service = restarted.sessions[chat]
        self.wait(lambda: not service.busy)
        self.assertEqual([member["status"] for member in service.chat["team"]["members"]], ["done", "done"])

    def test_a_reset_more_than_a_day_old_waits_for_the_user(self):
        chat, service, sol, _ = self.parked()
        self.now = self.due(sol) + chat_team.RESUME_WINDOW + 1
        self.assertIsNone(self.host.scheduler.next_due())
        with patch.object(self.store, "load", side_effect=AssertionError("a stale reset loaded its chat")):
            self.host.scheduler.deliver()
        self.assertEqual((sol["status"], service.busy), ("error", False))

    def test_with_the_setting_off_nothing_is_saved_or_started(self):
        chat, service, sol, _ = self.parked(resumeAtReset=False)
        self.assertNotIn("limitResumeAt", self.host.headers[chat])
        self.assertIsNone(self.host.scheduler.next_due())
        self.at(self.due(sol) + 1)
        self.assertEqual((sol["status"], service.busy, len(self.clients)), ("error", False, self.started))

    def test_a_stopped_team_is_not_started_again(self):
        run, started, release = self.blocked()
        chat, service, sol, luna = self.parked(peer=run)
        self.assertTrue(started.wait(2))
        self.wait(lambda: sol["status"] == "error")
        self.host.handle({"command": "stop", "chat": chat, "id": chat})
        self.wait(lambda: not service.busy)
        self.assertNotIn("limitResumeAt", self.host.headers[chat])
        self.assertEqual(chat_team.resume_ended(service, self.due(sol) + 1), [])
        self.at(self.due(sol) + 1)
        self.assertEqual((sol["status"], service.busy, len(self.clients)), ("error", False, self.started))

    def test_an_interrupted_team_or_one_that_waits_for_the_user_is_not_started_again(self):
        chat, service, sol, luna = self.parked()
        for status in ("interrupted", "needs_input"):
            with self.subTest(status=status):
                luna["status"] = status
                self.assertEqual(chat_team.resume_header(service.chat), {})
                self.assertEqual(chat_team.resume_ended(service, self.due(sol) + 1), [])
        luna["status"] = "done"
        self.assertEqual(chat_team.resume_header(service.chat), {"limitResumeAt": self.due(sol)})

    def test_a_running_team_is_left_to_resume_its_own_members(self):
        run, started, release = self.blocked()
        chat, service, sol, luna = self.parked(peer=run)
        self.assertTrue(started.wait(2))
        self.wait(lambda: sol["status"] == "error")
        self.host.record(service.chat)  # A full save mid-run publishes the time.
        due = self.host.headers[chat]["limitResumeAt"]
        with patch.object(chat_team, "resume_ended", side_effect=AssertionError("the Host resumed a running Team")):
            self.at(due + 1)
            self.assertEqual(self.host.scheduler.next_due(), due + 1 + chat_schedule.POLL, "it looks again, never in a loop")
        release.set()
        self.wait(lambda: not service.busy)

    def test_the_host_waits_for_a_free_slot_without_loading_the_chat(self):
        chat, service, sol, _ = self.parked()
        due = self.due(sol)
        self.host.max_active = 0
        with patch.object(self.host, "session", side_effect=AssertionError("a waiting resume loaded its chat")):
            self.at(due + 1)
        self.assertEqual((sol["status"], self.host.scheduler.next_due()), ("error", due + 1 + chat_schedule.POLL))
        self.host.max_active = 16
        self.pending_children = [[response("Sol is back")]]
        self.at(due + 2 + chat_schedule.POLL)
        self.wait(lambda: not service.busy and sol["status"] == "done")

    def test_a_team_that_cannot_start_says_so_once_and_waits_for_the_user(self):
        chat, service, sol, _ = self.parked()
        due = self.due(sol)
        service.models = [model for model in service.models if model["id"] != sol["choice"]]
        self.at(due + 1)
        said = [event for event in self.events if event["event"] == "notice" and "could not resume after its usage limit reset" in event["message"]]
        self.assertEqual((len(said), said[0]["chat"], sol["status"], service.busy), (1, chat, "error", False))
        self.assertIsNone(self.host.scheduler.next_due(), "not tried again for this reset")
        self.at(due + 3600)
        self.assertEqual(len([event for event in self.events if event["event"] == "notice" and "could not resume" in event["message"]]), 1)

    def test_three_tries_in_a_row_without_a_reply_end_it(self):
        chat, service, sol, _ = self.parked()
        for count in (1, 2, 3):
            self.pending_children = [[limit()]]
            self.at(self.due(sol) + 1)
            self.wait(lambda: not service.busy and sol.get("limitResumes") == count and sol["status"] == "error")
        self.assertNotIn("limitResumeAt", self.host.headers[chat])
        self.assertEqual(len(self.clients), self.started + 3)
        self.assertIn("Only the user can resume it or change its model.", chat_team._uncallable(sol, service.chat["team"]))


if __name__ == "__main__":
    unittest.main()
