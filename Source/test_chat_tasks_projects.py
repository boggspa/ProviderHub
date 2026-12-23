"""Projects on the Host's Tasks board: an Inbox task's own, and the one every Team, chat and finished task is in."""
import json
import unittest

import chat_tasks
from chat_remote_controls import TASKS_BYTES, project_archive, project_list, project_tasks_board, size
from chat_workspaces import NO_FOLDER
from test_chat_tasks import Fixture


class ProjectFixture(Fixture):
    def project(self, name, *folders):
        self.host.handle({"command": "create_project", "request": "p-" + name, "name": name, "folders": list(folders)})
        return next(event for event in reversed(self.events) if event["event"] == "project_created")["project"]

    def task(self, identifier):
        return next(item for item in self.board()["inbox"] if item["id"] == identifier)

    def update(self, identifier, **fields):
        self.host.handle({"command": "task_update", "task": identifier, "expectedUpdated": self.task(identifier)["updated"], **fields})
        return self.task(identifier)


class InboxProjectTests(ProjectFixture):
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


class BoardProjectTests(ProjectFixture):
    def finish(self, chat, title):
        """A Team's member finishes a task, as the inspector marks it."""
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "title": title})
        row = next(row for row in self.rows(chat) if row["title"] == title)
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "task": row["id"], "owner": "",
                          "expectedOwner": "", "status": "completed"})

    def test_every_item_names_its_project_and_the_list_is_in_code_s_order(self):
        plain, other, shared = self.folder("plain"), self.folder("other"), self.folder("shared")
        team = self.team("Crew", folders=[plain])
        named = self.project("Suite", shared, other)
        self.create("In a folder", workspace=plain)
        self.create("In the project", project=named)
        self.create("Nowhere")
        # Code lists `shared` only as the project's primary, so its tasks are the project's.
        self.create("In its primary", workspace=shared)
        self.create("Elsewhere", workspace="/not/listed")
        board = self.fresh()
        places = {task["title"]: task["place"] for task in board["inbox"]}
        self.assertEqual(places, {"In a folder": plain, "In the project": named, "Nowhere": NO_FOLDER, "In its primary": named,
                                  "Elsewhere": "/not/listed"})
        self.assertEqual(board["teams"][0]["place"], plain)
        # A project of several folders leads, as in Code's sidebar; what Code does not list follows, and No Folder is last.
        self.assertEqual([row["name"] for row in board["projects"]], ["Suite", "plain", "listed", "No Folder"])
        # A new name reaches a subscribed board without anything else changing.
        self.host.handle({"command": "update_project", "request": "r", "project": named, "expectedFolders": [shared, other],
                          "name": "Sweet", "folders": [shared, other]})
        self.assertEqual(self.board()["projects"][0], {"id": named, "name": "Sweet"})
        self.assertTrue(team)

    def test_a_worktree_is_its_repository_s_and_a_chat_says_what_it_waits_for(self):
        repository, tree = self.folder("repo"), self.folder("tree")
        chat = self.team("Crew", folders=[tree])
        service = self.service(chat)
        service.chat["taskWorktree"] = {"repository": repository, "path": tree, "branch": "ph/task", "baseBranch": "", "baseCommit": "1"}
        self.host.handle({"command": "team_task_user", "chat": chat, "id": chat, "title": "Look"})
        service.save()
        self.assertEqual(self.team_view(chat)["place"], repository)
        # Off the board it is a chat like any other, still its repository's.
        self.host.handle({"command": "board_remove", "chat": chat})
        row, = self.fresh()["activity"]
        self.assertEqual((row["chat"], row["place"]), (chat, repository))
        self.assertNotIn("asks", row)
        service.approval = {"id": "a", "summary": "Run", "detail": ""}
        self.assertEqual(self.fresh()["activity"][0]["asks"], "approval")
        service.approval = None
        service.chat["entries"].append({"id": "q", "kind": "question", "question": {"status": "pending"}})
        self.assertEqual(self.fresh()["activity"][0]["asks"], "question")

    def test_finished_tasks_keep_their_project_after_their_chat_is_gone(self):
        folder = self.folder("work")
        chat = self.team("Crew", folders=[folder])
        self.finish(chat, "Done here")
        rows, projects = self.host.board.finished()
        self.assertEqual([(row["title"], row["workspace"], row["place"]) for row in rows], [("Done here", folder, folder)])
        self.assertEqual(projects, [{"id": folder, "name": "work"}])
        # A row from before rows kept a folder goes by its chat's while there is one.
        with self.host.board.lock: self.host.board.archive[0].pop("workspace")
        self.assertEqual(self.host.board.finished()[0][0]["place"], folder)
        with self.host.board.lock: self.host.board.archive[0]["chat"] = "0" * 32
        self.assertEqual(self.host.board.finished()[0][0]["place"], NO_FOLDER)

    def test_a_companion_gets_each_project_once_and_items_point_at_it(self):
        folder = self.folder("work")
        self.team("Crew", folders=[folder])
        self.create("Here", workspace=folder)
        self.create("Nowhere")
        value = project_tasks_board(self.fresh())
        self.assertEqual(value["projects"], [{"id": folder, "name": "work"}, {"id": NO_FOLDER, "name": "No Folder"}])
        self.assertEqual({task["title"]: task["place"] for task in value["inbox"]}, {"Here": 0, "Nowhere": 1})
        self.assertEqual(value["teams"][0]["place"], 0)
        # Hundreds of long projects still leave the board its room, and an item past the cut names none.
        event = self.fresh()
        event["projects"] = [{"id": "/x/" + "y" * 200 + str(index), "name": "n" * 100} for index in range(300)]
        event["inbox"][0]["place"] = event["projects"][-1]["id"]
        event["inbox"][1]["place"] = event["projects"][0]["id"]
        value = project_tasks_board(event)
        self.assertLessEqual(size(value), TASKS_BYTES)
        self.assertEqual(len(value["inbox"]), 2)
        self.assertNotIn("place", value["inbox"][0])
        self.assertEqual(value["inbox"][1]["place"], 0)
        # A Host from before projects sends a board without them, as it did.
        event.pop("projects")
        self.assertNotIn("projects", project_tasks_board(event))
        listed, indexes = project_list([{"id": "/a", "name": "a"}], 1000)
        self.assertEqual(project_archive([{"id": "1", "title": "t", "place": "/a"}], indexes)[0]["place"], 0)
        self.assertNotIn("place", project_archive([{"id": "1", "title": "t"}])[0])
        self.assertEqual(listed, [{"id": "/a", "name": "a"}])


if __name__ == "__main__":
    unittest.main()
