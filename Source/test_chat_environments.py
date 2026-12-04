"""Workspace changes run on the intended host, with an isolated directory for No Folder."""
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from chat_remote_controls import command
from chat_runtime import ChatStore
from chat_sessions import ChatHost
from chat_workspaces import ChatWorkspaces, NO_FOLDER
from test_chat_runtime import FakeTransport


class EnvironmentTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.repo = self.root / "project"
        self.repo.mkdir()
        self.store = ChatStore(self.root, lock=False)
        self.events = []
        client = FakeTransport([])
        client.root = self.root
        self.host = ChatHost(self.store, client, self.events.append, child_factory=lambda: client)
        self.host.models = client.catalogue()
        self.addCleanup(self.host.shutdown)
        self.choice = self.host.models[0]["id"]
        self.host.handle({"command": "create", "choice": self.choice, "workspace": str(self.repo)})
        self.desktop = self.host.view_id

    def remote(self, action, chat, **arguments):
        return self.host.handle(command({"action": action, "chat": chat, "arguments": arguments}, "fixture"))

    def test_scratch_is_an_explicit_choice_and_does_not_change_default_workspace(self):
        from chat_runtime import ChatService
        empty = ChatStore(self.root / "empty", lock=False)
        service = ChatService(empty, FakeTransport([]), lambda event: None)
        self.assertEqual(service.current_workspace(), str(Path.home()))
        service.models = self.host.models
        service.create(self.choice, NO_FOLDER)
        self.assertNotEqual(service.current_workspace(), str(Path.home()))
        self.assertTrue(service.workspaces.is_scratch(service.current_workspace()))

    def test_private_scratch_survives_restart_and_never_enters_recents(self):
        self.host.handle({"command": "configure", "chat": self.desktop, "workspace": NO_FOLDER})
        service = self.host.session(self.desktop)
        path = Path(service.chat["workspace"])
        self.assertEqual(path.parent, self.store.root / ".scratch")
        self.assertEqual(path.name, self.desktop)
        self.assertEqual(path.stat().st_mode & 0o777, 0o700)
        self.assertEqual(list(path.iterdir()), [])
        (path / "mine").write_text("one")
        self.host.handle({"command": "create", "workspace": NO_FOLDER, "choice": self.choice})
        next_path = Path(self.host.session(self.host.view_id).chat["workspace"])
        self.assertNotEqual(next_path, path)
        self.assertFalse((next_path / "mine").exists())
        restarted = ChatWorkspaces(self.store.root, [r["workspace"] for r in self.store.headers()])
        self.assertEqual(restarted.folders, [str(self.repo)])
        self.assertEqual(restarted.display_path(self.store.load(self.desktop)["workspace"]), NO_FOLDER)
        self.assertEqual([e for e in self.events if e["event"] == "chats"][-1]["chats"][0]["workspace"], NO_FOLDER)

    def test_remote_switch_is_bound_to_known_folder_and_does_not_move_desktop(self):
        chat = self.remote("remote_create", None, workspace=NO_FOLDER, choice=self.choice)["chat"]
        self.assertEqual(self.host.view_id, self.desktop)
        with self.assertRaisesRegex(ValueError, "registered"):
            self.remote("remote_workspace", chat, workspace=str(self.root), expectedWorkspace=NO_FOLDER)
        same = self.remote("remote_workspace", chat, workspace=str(self.repo), expectedWorkspace=NO_FOLDER)
        self.assertEqual(same["chat"], chat)
        with self.assertRaisesRegex(ValueError, "changed"):
            self.remote("remote_workspace", chat, workspace=NO_FOLDER, expectedWorkspace=NO_FOLDER)
        service = self.host.session(chat)
        service.add({"id": "turn", "kind": "user", "text": "Earlier conversation"}); service.save()
        new = self.remote("remote_workspace", chat, workspace=NO_FOLDER, expectedWorkspace=str(self.repo))["chat"]
        self.assertNotEqual(new, chat)
        self.assertEqual(self.store.load(chat)["workspace"], str(self.repo))
        self.assertEqual(self.host.view_id, self.desktop)

    def test_registered_share_checks_mount_identity_at_use_and_after_restart(self):
        w = self.host.workspaces
        with patch("chat_workspaces.network_mount", return_value=(str(self.root), "smbfs:nas/project")):
            w.register_environment("share", "Lab Mac files", str(self.repo))
            self.assertEqual(w.environment(str(self.repo / "sub"))["name"], "Lab Mac files")
        persisted = ChatWorkspaces(self.store.root)
        with patch("chat_workspaces.network_mount", return_value=(str(self.root), "smbfs:other/project")):
            with self.assertRaisesRegex(ValueError, "offline or has changed"):
                persisted.remember(str(self.repo))
            with self.assertRaisesRegex(ValueError, "offline or has changed"):
                self.host.handle({"command": "send", "chat": self.desktop, "id": self.desktop, "text": "hello"})
        with patch("chat_workspaces.network_mount", return_value=None):
            with self.assertRaisesRegex(ValueError, "mounted"):
                w.register_environment("share", "Fake share", str(self.root))
        persisted.forget_environment(str(self.repo))
        self.assertIsNone(ChatWorkspaces(self.store.root).environment(str(self.repo)))
        self.assertTrue(self.repo.exists())
        with patch("chat_workspaces.network_mount", return_value=None), self.assertRaisesRegex(ValueError, "offline"):
            ChatWorkspaces(self.store.root).ensure_mounted(str(self.repo))

    def test_github_checkout_requires_a_real_github_origin(self):
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        subprocess.run(["git", "-C", str(self.repo), "remote", "add", "origin", "git@github.com:owner/example.git"], check=True)
        self.host.workspaces.register_environment("github", "Example", str(self.repo))
        self.assertEqual(self.host.workspaces.environment(str(self.repo))["repository"], "owner/example")
        subprocess.run(["git", "-C", str(self.repo), "remote", "set-url", "origin", "https://github.com.example/owner/example"], check=True)
        with self.assertRaisesRegex(ValueError, "github.com"):
            self.host.workspaces.register_environment("github", "Invalid", str(self.repo))

    def test_scratch_symlinks_are_refused(self):
        self.host.workspaces.scratch_root.symlink_to(self.repo, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "symbolic link"):
            self.host.handle({"command": "create", "choice": self.choice, "workspace": NO_FOLDER})
        self.assertEqual(list(self.repo.iterdir()), [])
