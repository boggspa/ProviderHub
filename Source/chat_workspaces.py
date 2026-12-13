"""Chat-only workspace history; never writes desktop provider settings."""
import copy
import json
import os
import re
import subprocess
from pathlib import Path
import uuid


# A wire choice, never a path to resolve against the process's current directory.
NO_FOLDER = "providerhub:no-folder"
PROJECT_PREFIX = "providerhub:project:"


def network_mount(path):
    """Read the OS mount table without opening files or authenticating to a server."""
    result = subprocess.run(["/sbin/mount"], capture_output=True, text=True, timeout=5, check=True)
    matches = []
    for line in result.stdout.splitlines():
        source, on, rest = line.partition(" on ")
        mount, sep, options = rest.rpartition(" (")
        kind = options.split(",", 1)[0].rstrip(")")
        if not on or not sep or kind not in {"smbfs", "nfs", "afpfs", "webdav", "fusefs", "macfuse", "osxfuse"}:
            continue
        mount = mount.replace(r"\040", " ")
        if Path(path).is_relative_to(mount):
            # Network shares can include a username. Only the server and export identify this mount.
            matches.append((mount, kind + ":" + source.rsplit("@", 1)[-1].lstrip("/")))
    return max(matches, key=lambda item: len(item[0]), default=None)


def workspace_identity(value):
    if not isinstance(value, str) or not value.strip() or value == NO_FOLDER:
        raise ValueError("Choose a workspace folder.")
    return str(Path(value).expanduser().resolve())


def available_workspace(value):
    folder = workspace_identity(value)
    if not Path(folder).is_dir():
        raise ValueError(f"Workspace is unavailable: {folder}. Reconnect its drive or choose another folder.")
    if not os.access(folder, os.R_OK | os.X_OK):
        raise ValueError(f"Cannot access workspace: {folder}. Check its permissions or choose another folder.")
    return folder


class ChatWorkspaces:
    def __init__(self, root, legacy=()):
        self.path = Path(root) / "workspaces.json"
        if self.path.is_symlink():
            raise ValueError("Workspace history must not be a symbolic link.")
        self.scratch_root = self.path.parent.resolve() / ".scratch"
        self.environments = {}
        self.mount_bindings = {}
        self.folders = []
        self.projects = {}
        self.named_projects = {}
        if self.path.exists():
            data = json.loads(self.path.read_text(encoding="utf-8"))
            if not isinstance(data, dict) or not isinstance(data.get("folders"), list):
                raise ValueError("Workspace history is damaged; its file has been preserved.")
            self.folders = list(dict.fromkeys(workspace_identity(item) for item in data["folders"] if not self.is_scratch(item)))
            self.mount_bindings = data.get("mountBindings", {})
            if not isinstance(self.mount_bindings, dict):
                raise ValueError("The saved share bindings are damaged.")
            for row in data.get("environments", []):
                if not isinstance(row, dict) or row.get("kind") not in {"share", "github"} or not row.get("name"):
                    raise ValueError("Workspace environments are damaged; the file has been preserved.")
                self.environments[workspace_identity(row["root"])] = row
            # Version 2 adds projects: {primaryPath: [secondaryPath, ...]}.
            # Older files have no projects key and keep loading unchanged.
            raw_projects = data.get("projects", {})
            if isinstance(raw_projects, dict):
                self.projects = self._normalized_projects(raw_projects)
            for row in data.get("namedProjects", []):
                if (not isinstance(row, dict) or not isinstance(row.get("id"), str)
                        or not re.fullmatch(PROJECT_PREFIX + r"[0-9a-f]{32}", row["id"])
                        or not isinstance(row.get("name"), str) or not row["name"].strip()
                        or not isinstance(row.get("folders"), list) or not row["folders"]
                        or any(not isinstance(folder, str) or not Path(folder).is_absolute() or self.is_scratch(folder)
                               for folder in row["folders"]) or row["id"] in self.named_projects):
                    raise ValueError("Saved projects are damaged; the workspace history has been preserved.")
                self.named_projects[row["id"]] = row
        # Migration retains saved folders even when their volume is unavailable.
        merged = list(dict.fromkeys([*self.folders, *(workspace_identity(item) for item in legacy if not self.is_scratch(item))]))
        if merged != self.folders or not self.path.exists():
            self.folders = merged
            self.save()

    def is_scratch(self, path):
        return isinstance(path, str) and Path(path).is_relative_to(self.scratch_root)

    def display_path(self, path):
        return NO_FOLDER if self.is_scratch(path) else path

    def catalogue(self):
        return copy.deepcopy({"folders": self.folders, "projects": self.projects,
                              "namedProjects": list(self.named_projects.values()),
                              "environments": list(self.environments.values())})

    @staticmethod
    def _project_name(name):
        name = name.strip() if isinstance(name, str) else ""
        if not 0 < len(name) <= 100 or len(name.splitlines()) != 1 or '\0' in name:
            raise ValueError("Enter a project name of up to 100 characters on one line.")
        return name

    def _source_folders(self, folders, existing=()):
        if not isinstance(folders, list) or not 1 <= len(folders) <= 64:
            raise ValueError("Choose between 1 and 64 source folders.")
        roots = []
        for folder in folders:
            if not isinstance(folder, str) or not Path(folder).is_absolute() or '\0' in folder:
                raise ValueError("Choose source folders using their full paths.")
            root = folder
            if folder not in existing:
                self.ensure_mounted(folder)
                root = available_workspace(folder)
                self.ensure_mounted(root)
            if self.is_scratch(root):
                raise ValueError("Choose a folder outside Chat's private scratch space.")
            if root not in roots:
                roots.append(root)
        return roots

    def create_project(self, name, folders):
        name = self._project_name(name)
        roots = self._source_folders(folders)
        identifier = PROJECT_PREFIX + uuid.uuid4().hex
        self.named_projects[identifier] = {"id": identifier, "name": name, "folders": roots}
        try:
            self.save()
        except Exception:
            del self.named_projects[identifier]
            raise
        return identifier

    def check_project(self, identifier, expected):
        if not isinstance(identifier, str):
            raise ValueError("Choose a saved project.")
        if identifier in self.named_projects:
            current = self.project_folders(identifier)
        elif identifier in self.folders:
            current = [identifier, *self.projects.get(identifier, [])]
        else:
            raise ValueError("This project is no longer available.")
        if current != expected:
            raise ValueError("The project folders changed. Reopen the project and try again.")
        return current

    def update_project(self, identifier, name, folders, current, linked):
        roots = self._source_folders(folders, current)
        named = identifier in self.named_projects
        if (not named or linked) and roots[0] != current[0]:
            raise ValueError("The primary folder is fixed for this workspace or its linked chats.")
        if named:
            row = {"id": identifier, "name": self._project_name(name), "folders": roots}
            self._save_project_change(identifier, row)
        else:
            for folder in roots[1:]:
                if folder not in current:
                    self._check_attachment(identifier, folder)
            self._save_project_change(identifier, roots[1:])

    def _save_project_change(self, identifier, replacement):
        previous = self.named_projects, self.projects, self.folders
        if identifier in self.named_projects:
            self.named_projects = self.named_projects.copy()
            if replacement is None:
                del self.named_projects[identifier]
            else:
                self.named_projects[identifier] = replacement
        else:
            self.projects = self.projects.copy()
            if replacement:
                self.projects[identifier] = replacement
            else:
                self.projects.pop(identifier, None)
            if replacement is None:
                self.folders = [folder for folder in self.folders if folder != identifier]
        try:
            self.save()
        except Exception:
            self.named_projects, self.projects, self.folders = previous
            raise

    def forget_project(self, identifier):
        self._save_project_change(identifier, None)

    def project_folders(self, identifier):
        row = self.named_projects.get(identifier)
        if row is None:
            raise ValueError("This project is unavailable. Choose a saved project or another workspace.")
        return row["folders"][:]

    def resolve_workspace(self, choice):
        if isinstance(choice, str) and choice.startswith(PROJECT_PREFIX):
            folders = self.project_folders(choice)
            for folder in folders:
                self.ensure_mounted(folder)
                if available_workspace(folder) != folder:
                    raise ValueError(f"A source folder has moved: {folder}. Choose its current location in a new project.")
            return folders[0], choice
        return choice, None

    def scratch(self, chat):
        if not re.fullmatch(r"[0-9a-f]{32}", chat):
            raise ValueError("Choose a valid chat for No Folder.")
        base = self.scratch_root / chat
        for directory in (self.scratch_root, base):
            if directory.is_symlink():
                raise ValueError("The scratch workspace cannot be a symbolic link.")
            directory.mkdir(mode=0o700, exist_ok=True)
        return str(base)

    def environment(self, folder):
        if not folder or folder == NO_FOLDER:
            return None
        path = Path(folder)
        return max((row for root, row in self.environments.items() if path.is_relative_to(root)),
                   key=lambda row: len(row["root"]), default=None)

    def ensure_mounted(self, folder):
        # A saved chat must still verify its mount after the picker entry has been forgotten.
        mount = max((path for path in self.mount_bindings if Path(folder).is_relative_to(path)), key=len, default=None)
        if mount is not None and network_mount(folder) != (mount, self.mount_bindings[mount]):
            raise ValueError("The saved share is offline or has changed. Reconnect it before working here.")

    def register_environment(self, kind, name, root):
        root = available_workspace(root)
        if self.is_scratch(root) or kind not in {"share", "github"} or not isinstance(name, str) or not 0 < len(name.strip()) <= 100:
            raise ValueError("Choose a named shared folder or GitHub checkout.")
        row = {"kind": kind, "name": name.strip(), "root": root}
        if kind == "share":
            mount = network_mount(root)
            if not mount:
                raise ValueError("Choose a folder on a mounted network share.")
            row.update(mount=mount[0], source=mount[1])
        else:
            origin = subprocess.run(["/usr/bin/git", "-C", root, "remote", "get-url", "origin"],
                                    capture_output=True, text=True, timeout=5)
            match = re.fullmatch(r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([\w.-]+/[\w.-]+?)(?:\.git)?/?", origin.stdout.strip(), re.ASCII | re.IGNORECASE)
            if origin.returncode or not match:
                raise ValueError("Choose a Git checkout whose origin is on github.com.")
            row["repository"] = match.group(1)
        previous = self.environments.copy()
        bindings = self.mount_bindings.copy()
        if kind == "share":
            self.mount_bindings[row["mount"]] = row["source"]
        folders = self.folders
        self.environments[root] = row
        self.folders = [root, *(item for item in self.folders if item != root)]
        try:
            self.save()
        except Exception:
            self.environments, self.folders, self.mount_bindings = previous, folders, bindings
            raise

    def forget_environment(self, root):
        root = workspace_identity(root)
        previous = self.environments.pop(root, None)
        if previous:
            try:
                self.save()
            except Exception:
                self.environments[root] = previous
                raise

    @staticmethod
    def _normalized_projects(raw):
        projects = {}
        for primary, secondaries in raw.items():
            if not isinstance(secondaries, list):
                continue
            primary_id = workspace_identity(primary)
            attached = list(dict.fromkeys(
                workspace_identity(item) for item in secondaries
                if isinstance(item, str) and workspace_identity(item) != primary_id))
            if attached:
                projects[primary_id] = attached
        return projects

    def secondaries(self, primary, project=None):
        """Secondary roots attached to a workspace, primary identity resolved."""
        if project is not None:
            folders = self.project_folders(project)
            if primary != folders[0]:
                raise ValueError("The project's primary folder changed. Choose the project again.")
            return folders[1:]
        return self.projects.get(workspace_identity(primary), [])[:]

    def attach(self, primary, secondary):
        """Attach an additional folder to a saved workspace."""
        primary_id = workspace_identity(primary)
        secondary_id = workspace_identity(secondary)
        if primary_id not in self.folders:
            raise ValueError("Choose a saved workspace before attaching a folder.")
        if secondary_id == primary_id:
            raise ValueError("A workspace cannot attach itself.")
        attached = self.projects.get(primary_id, [])
        if secondary_id in attached:
            return secondary_id
        self._check_attachment(primary_id, secondary_id)
        available_workspace(secondary_id)
        self._save_project_change(primary_id, [*attached, secondary_id])
        return secondary_id

    def _check_attachment(self, primary_id, secondary_id):
        if self.projects.get(secondary_id):
            raise ValueError("That folder is a project with its own folders; disconnect them first.")
        if any(secondary_id in others for primary, others in self.projects.items() if primary != primary_id):
            raise ValueError("That folder is already attached to another workspace.")

    def detach(self, primary, secondary):
        """Disconnect a secondary folder; an emptied project is demoted."""
        primary_id = workspace_identity(primary)
        secondary_id = workspace_identity(secondary)
        attached = self.projects.get(primary_id, [])
        if secondary_id not in attached:
            raise ValueError("That folder is not attached to this workspace.")
        self._save_project_change(primary_id, [folder for folder in attached if folder != secondary_id])

    def remember(self, value, *, require_available=True):
        folder = available_workspace(value) if require_available else workspace_identity(value)
        if self.is_scratch(folder):
            return folder
        if require_available:
            self.ensure_mounted(folder)
        folders = [folder, *(item for item in self.folders if item != folder)]
        if folders != self.folders:
            self.folders = folders
            self.save()
        return folder

    def save(self):
        temporary = self.path.parent / ("." + uuid.uuid4().hex + ".tmp")
        try:
            fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as stream:
                json.dump({"version": 2, "folders": self.folders, "projects": self.projects,
                           "namedProjects": list(self.named_projects.values()),
                           "environments": list(self.environments.values()), "mountBindings": self.mount_bindings}, stream)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, self.path)
        finally:
            temporary.unlink(missing_ok=True)
