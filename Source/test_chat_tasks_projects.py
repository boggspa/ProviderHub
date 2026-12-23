"""An Inbox task's project on the Host: made in one, moved to another, kept by edits that do not name it."""
import json
import unittest

import chat_tasks
from test_chat_tasks import Fixture


class InboxProjectTests(Fixture):
    def project(self, name, *folders):
        self.host.handle({"command": "create_project", "request": "p-" + name, "name": name, "folders": list(folders)})
        return next(event for event in reversed(self.events) if event["event"] == "project_created")["project"]

    def task(self, identifier):
        return next(item for item in self.board()["inbox"] if item["id"] == identifier)

    def update(self, identifier, **fields):
        self.host.handle({"command": "task_update", "task": identifier, "expectedUpdated": self.task(identifier)["updated"], **fields})
        return self.task(identifier)

    def test_a_task_moves_between_projects_that_share_a_folder(self):
        shared, other = self.folder("shared"), self.folder("other")
        named = self.project("Limit Counter", shared, other)
        task = self.create("Move me", workspace=shared)
        self.assertNotIn("project", self.task(task))
        moved = self.update(task, workspace=shared, project=named)
        self.assertEqual((moved["workspace"], moved["project"], moved["title"]), (shared, named, "Move me"))
        # An edit from a client that knows only the folder keeps the project.
        self.assertEqual(self.update(task, title="Renamed", workspace=shared)["project"], named)
        self.assertEqual(self.update(task, detail="More")["project"], named)
        self.assertEqual(json.loads((self.root / "chats" / "tasks.json").read_text())["inbox"][0]["project"], named)
        self.host.shutdown()
        self.host = self.start()
        self.fresh()
        self.assertEqual(self.task(task)["project"], named)
        # Back to the same folder as a plain one, then to another, then to none.
        self.assertNotIn("project", self.update(task, workspace=shared, project=None))
        self.update(task, project=named)
        moved = self.update(task, workspace=other)
        self.assertEqual(moved["workspace"], other)
        self.assertNotIn("project", moved)
        self.assertIsNone(self.update(task, workspace=None, project=None)["workspace"])

    def test_a_task_is_made_in_a_project_and_an_unknown_one_is_refused(self):
        folder = self.folder("work")
        named = self.project("Suite", folder)
        task = self.create("Here", project=named)
        self.assertEqual((self.task(task)["workspace"], self.task(task)["project"]), (folder, named))
        before = self.task(task)
        for wrong in ("providerhub:project:gone", 7, ["x"]):
            with self.assertRaises(ValueError):
                self.host.handle({"command": "task_update", "task": task, "expectedUpdated": before["updated"], "project": wrong})
        self.assertEqual(self.fresh()["inbox"], [before])
        self.refuse(chat_tasks.CHANGED, command="task_update", task=task, expectedUpdated="stale", project=None)


if __name__ == "__main__":
    unittest.main()
