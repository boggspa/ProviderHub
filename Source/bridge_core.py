"""Provider Hub: shared configuration, credentials, and Claude profile transactions.

No transcript files are read or modified. Credentials never appear in JSON output.
Requires Python 3.11+. An existing Vibe installation is one supported runtime source.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import ssl
import subprocess
import tempfile
import tomllib
import urllib.error
import urllib.request
import uuid

from model_names import friendly_model_name, label_catalog
from catalogue import build_catalogue, read_observations, route_specs
from cli_routes import cli_credential_mode, discover_via_cli, native_context_models
from claude_accent import profile_accents
from hub_config import (CHAT_SOURCE_LABELS, CLAUDE_TIER_MODELS, SLOTS, chat_extra_source, chat_source_settings,
                        claude_picker_rows, claude_routes, cli_account_dir, connection_signature, key_account_label, keychain_account,
                        defaults as hub_defaults, normalize as normalize_hub_settings,
                        project_catalogue, provider_display_name, provider_presentations,
                        qualify, split_route)
from providers import PROVIDERS, discover
from vibe_catalogue import PROVIDER_ID as VIBE_HUB_PROVIDER

PROFILE_ID = str(uuid.UUID(os.environ.get("MISTRAL_BRIDGE_PROFILE_ID", "8a93d471-d0f9-428c-b203-48fce46277bc")))
# Rows the hub adds to Claude Code's modelPicker carry this description
# prefix so they can be told apart from the user's own rows on restore.
HUB_ROW_PREFIX = "Provider Hub"

# Incoming multimodal history includes base64 (at least 4/3 of the image
# bytes) and tool schemas. Keep its transport budget separate from the much
# smaller limits on individual provider responses and stream events.
MAX_REQUEST_BODY = 128 * 1024 * 1024


class BridgeError(Exception):
    pass


def state_root() -> Path:
    return Path(os.environ.get("MISTRAL_BRIDGE_STATE_DIR", str(Path.home() / "Library/Application Support/Mistral Bridge")))


def keychain_service() -> str:
    return os.environ.get("MISTRAL_BRIDGE_KEYCHAIN_SERVICE", "com.mistralbridge.local")


def app_display_name() -> str:
    return os.environ.get("MISTRAL_BRIDGE_DISPLAY_NAME", "Mistral Bridge")


def private_directory(path: Path) -> None:
    if path.is_symlink():
        raise BridgeError("The configuration directory must not be a symbolic link.")
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    path.chmod(0o700)


def read_json(path: Path, default=None):
    if path.is_symlink():
        raise BridgeError("Refusing to follow a configuration file symlink.")
    if not path.exists():
        return {} if default is None else default
    try:
        value = json.loads(path.read_text())
    except (ValueError, OSError) as exc:
        raise BridgeError(f"Cannot read {path.name}; it has not been changed.") from exc
    if not isinstance(value, dict):
        raise BridgeError(f"Expected a JSON object in {path.name}.")
    return value


def atomic_json(path: Path, value: dict) -> None:
    if path.is_symlink():
        raise BridgeError("Refusing to overwrite a configuration file symlink.")
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, temp = tempfile.mkstemp(prefix=".mistral-bridge-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(value, stream, indent=2, ensure_ascii=False)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def vibe_settings(config_dir: str | None = None) -> dict:
    root = Path(config_dir or os.environ.get("VIBE_HOME", str(Path.home() / ".vibe")))
    raw = {}
    path = root / "config.toml"
    if path.exists():
        try:
            raw = tomllib.loads(path.read_text())
        except (ValueError, OSError) as exc:
            raise BridgeError("Vibe config.toml could not be read.") from exc
    # Vibe's installed defaults are read as data, without instantiating its agent
    # or invoking configuration migrations, login, telemetry, or a model call.
    defaults = {"alias": "mistral-medium-3.5", "name": "mistral-vibe-cli-latest", "provider": "mistral", "display_name": ""}
    try:
        import ast
        import importlib.util
        spec = importlib.util.find_spec("vibe")
        if spec and spec.submodule_search_locations:
            source = Path(next(iter(spec.submodule_search_locations))) / "core/config/vibe_schema.py"
            tree = ast.parse(source.read_text())
            for node in tree.body:
                if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == "DEFAULT_ACTIVE_MODEL_CONFIG" for t in node.targets):
                    for kw in node.value.keywords:
                        if kw.arg in defaults and isinstance(kw.value, ast.Constant):
                            defaults[kw.arg] = kw.value.value
    except (ImportError, OSError, ValueError, AttributeError, SyntaxError):
        pass
    models = [dict(defaults)]
    for item in raw.get("models", []):
        if not isinstance(item, dict):
            continue
        if item.get("alias") == defaults["alias"]:
            models[0].update(item)
        elif item.get("name"):
            models.append(item)
    active_alias = raw.get("active_model") or defaults["alias"]
    active = next((m for m in models if m.get("alias") == active_alias or m.get("name") == active_alias), None)
    if not active:
        active = {"name": active_alias, "alias": active_alias, "provider": "mistral"}
    # The Hub's own Vibe profile points at the local gateway. It is a Hub
    # artifact, not a Vibe credential source, so the Mistral key stays the
    # one the user signed in with.
    active_provider = active.get("provider")
    if active_provider == VIBE_HUB_PROVIDER:
        active_provider = "mistral"
    provider = next((p for p in raw.get("providers", []) if p.get("name") == active_provider), {})
    endpoint = provider.get("api_base", "https://api.mistral.ai/v1")
    if endpoint.rstrip("/") != "https://api.mistral.ai/v1":
        raise BridgeError("Vibe is using a custom provider. This prototype supports api.mistral.ai; select a Mistral provider in Vibe first.")
    return {
        "active_alias": active_alias,
        "active_model": active["name"],
        "active_display_name": active.get("display_name") or friendly_model_name(active_alias),
        "key_name": provider.get("api_key_env_var", "MISTRAL_API_KEY"),
        "vibe_home": str(root),
        "configured_models": sorted({m["name"] for m in models if m.get("provider", "mistral") == "mistral"}),
    }


def keychain_read(service: str, account: str) -> str | None:
    # Captured privately; never forward this subprocess's stdout/stderr to logs.
    result = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", service, "-a", account, "-w"], capture_output=True, timeout=25)
    return result.stdout.decode().strip() if result.returncode == 0 else None


def _vibe_shared_key_names() -> set[str]:
    names = {"MISTRAL_API_KEY"}
    try:
        names.add(vibe_settings()["key_name"])
    except BridgeError:
        pass
    return names


def vibe_credentials(config_dir: str | None = None) -> tuple[str, str]:
    info = vibe_settings(config_dir) if config_dir else vibe_settings()
    name = info["key_name"]
    # An explicitly selected account must not inherit the app's default key.
    if not config_dir and os.environ.get(name):
        return os.environ[name], "Vibe environment"
    env_file = Path(info["vibe_home"]) / ".env"
    if env_file.is_file():
        # python-dotenv is already supplied by Vibe. Never source a shell file.
        try:
            from dotenv import dotenv_values
            key = dotenv_values(env_file).get(name)
        except ImportError:
            key = None
            for line in env_file.read_text().splitlines():
                key_name, sep, value = line.partition("=")
                if sep and key_name.strip() == name:
                    key = value.strip().strip("\"'")
                    break
        if key:
            return key, "Vibe .env"
    # Vibe keys Keychain items by api_key_env_var, not VIBE_HOME. Only a
    # profile's explicit, distinct key name is safe to read for an extra home.
    if not config_dir or name not in _vibe_shared_key_names():
        for service in ("ai.mistral.vibe", "vibe"):
            key = keychain_read(service, name)
            if key:
                return key, "Vibe Keychain"
    raise BridgeError("No Vibe credential was found. Sign in through Vibe, then click Reconnect.")


def prepare_vibe_account(config_dir: str, *, setup: bool = True) -> dict:
    """Give a new Vibe home its own native Keychain account before setup.

    Preserve existing settings. An imported home with a provider section must
    already select a distinct key name; changing its provider configuration
    behind Vibe's back would risk changing its endpoint or other credentials.
    """
    if type(setup) is not bool:
        raise BridgeError("The Vibe setup option must be true or false.")
    if not isinstance(config_dir, str) or not os.path.isabs(config_dir) or any(c in config_dir for c in ("\0", "\n")):
        raise BridgeError("Choose an absolute config folder for the Vibe account.")
    root = Path(config_dir).resolve()
    default_root = Path(os.environ.get("VIBE_HOME", str(Path.home() / ".vibe"))).resolve()
    if root == default_root:
        raise BridgeError("Use the Default row to sign in to the default Vibe folder.")
    if setup:
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        path = root / "config.toml"
        try:
            text = path.read_text() if path.exists() else ""
            raw = tomllib.loads(text)
        except (ValueError, OSError) as exc:
            raise BridgeError("Vibe config.toml could not be read.") from exc
        if "providers" not in raw:
            suffix = hashlib.sha256(str(root).encode()).hexdigest()[:20].upper()
            addition = ('\n[[providers]]\nname = "mistral"\nbackend = "mistral"\napi_base = "https://api.mistral.ai/v1"\n'
                        f'api_key_env_var = "MISTRAL_API_KEY_HUB_{suffix}"\n')
            # Never truncate or serialize away an existing Vibe configuration.
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
                stream.write(addition)
    info = vibe_settings(str(root))
    if not isinstance(info["key_name"], str) or not info["key_name"].isascii() or not info["key_name"].isidentifier():
        raise BridgeError("The Vibe provider's api_key_env_var must be a valid environment variable name.")
    if info["key_name"] in _vibe_shared_key_names():
        raise BridgeError("This Vibe folder uses the shared Keychain login. Choose an empty folder for a new account, "
                          "or give its Mistral provider a unique api_key_env_var in config.toml before opening Vibe.")
    return {"config_dir": str(root), "key_name": info["key_name"]}


def vibe_auth_state(config_dir: str | None = None) -> dict:
    """Report local credential availability without returning or logging a key."""
    try:
        _, source = vibe_credentials(config_dir) if config_dir else vibe_credentials()
        return {"state": "authenticated", "detail": f"{source} credential available; access is checked on use."}
    except BridgeError as exc:
        return {"state": "missing", "detail": str(exc)}


def credentials(settings: dict, provider_id="mistral") -> tuple[str, str]:
    if provider_id not in PROVIDERS:
        raise BridgeError("Unknown inference provider.")
    provider = PROVIDERS[provider_id]
    connection = settings["providers"][provider_id]
    mode = connection["credential_mode"]
    if provider_id == "ollama":
        return "", "Local Ollama daemon"
    if mode == "cli":
        # No secret to resolve, and none may be.  The installed CLI owns this
        # login and refreshes it; a second holder of the same rotating refresh
        # token would revoke the first.  The label keeps the (key, source)
        # contract the callers expect while the key stays empty, and names the
        # CLI rather than the provider's API, which this mode never contacts.
        active = connection.get("cli_account")
        label = next((account["label"] for account in connection.get("cli_accounts") or ()
                      if account.get("id") == active), None)
        return "", f"{provider_display_name(settings, provider_id)} CLI login" + (f" · {label}" if label else "")
    if provider_id == "mistral" and mode == "vibe":
        folder = cli_account_dir(settings, provider_id)
        key, source = vibe_credentials(folder) if folder else vibe_credentials()
        active = connection.get("cli_account")
        label = next((account["label"] for account in connection.get("cli_accounts") or ()
                      if account["id"] == active), None)
        return key, source + (f" · {label}" if label else "")
    if mode == "environment":
        name = provider.get("credential_env")
        if name and os.environ.get(name):
            return os.environ[name], name
        raise BridgeError(f"{name or 'The provider credential'} is not set in this app's environment.")
    key = keychain_read(keychain_service(), keychain_account(connection, provider_id))
    label = key_account_label(connection)
    if key:
        return key, "macOS Keychain" + (f" · {label}" if label else "")
    if label:
        raise BridgeError(f"Add the {provider['name']} API key for the {label} account in Providers to use this connection.")
    raise BridgeError(f"Add the {provider['name']} API key in Providers to use this connection.")


def key_account_states(settings: dict, provider_id: str) -> list[dict]:
    """Which of a provider's API-key accounts hold a key: the default slot
    first, then each extra account. Reads Keychain, never returns a key."""
    if provider_id not in PROVIDERS:
        raise BridgeError("Unknown inference provider.")
    connection = settings["providers"][provider_id]
    rows = [{"id": None, "label": "Default"}] + [dict(account) for account in connection.get("key_accounts") or ()]
    active = connection.get("key_account")
    service = keychain_service()
    states = []
    for row in rows:
        account = keychain_account(connection, provider_id, row["id"]) if row["id"] else keychain_account({}, provider_id)
        found = bool(account) and keychain_read(service, account) is not None
        states.append({"id": row["id"], "label": row["label"], "active": row["id"] == active, "found": found})
    return states


def default_settings() -> dict:
    try:
        model = vibe_settings()["active_model"]
    except BridgeError:
        model = "mistral-vibe-cli-latest"
    return hub_defaults(SLOTS, model, int(os.environ.get("MISTRAL_BRIDGE_DEFAULT_PORT", "11436")))


def validate_settings(value: dict) -> dict:
    try:
        model = vibe_settings()["active_model"]
    except BridgeError:
        model = "mistral-vibe-cli-latest"
    try:
        return normalize_hub_settings(value, SLOTS, model, int(os.environ.get("MISTRAL_BRIDGE_DEFAULT_PORT", "11436")))
    except ValueError as exc:
        raise BridgeError(str(exc)) from exc


def load_settings(root: Path | None = None) -> dict:
    root = root or state_root()
    return validate_settings(read_json(root / "settings.json", default_settings()))


def private_token(root: Path, name: str) -> str:
    if name not in {"gateway-token", "reasoning-signing-key", "responses-encryption-key"}:
        raise BridgeError("Unknown private token purpose.")
    private_directory(root)
    path = root / name
    if path.is_symlink():
        raise BridgeError("Private token path must not be a symbolic link.")
    try:
        value = path.read_text().strip()
        if len(value) < 32:
            raise BridgeError("A private gateway token is invalid; restore it before continuing.")
        return value
    except FileNotFoundError:
        token = secrets.token_urlsafe(36)
        try:
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except FileExistsError:
            return private_token(root, name)
        with os.fdopen(fd, "w") as stream:
            stream.write(token)
        return token


def gateway_token(root: Path) -> str:
    return private_token(root, "gateway-token")


def ssl_context():
    try:
        import certifi
        return ssl.create_default_context(cafile=certifi.where())
    except ImportError:
        return ssl.create_default_context()


def catalog(key: str) -> dict:
    req = urllib.request.Request("https://api.mistral.ai/v1/models", headers={"Authorization": "Bearer " + key, "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, context=ssl_context(), timeout=25) as response:
            data = json.load(response)
    except urllib.error.HTTPError as exc:
        raise BridgeError(f"Mistral model discovery returned HTTP {exc.code}.") from exc
    except (OSError, ValueError) as exc:
        raise BridgeError("Could not reach Mistral model discovery.") from exc
    return data


#: Keys of cached_catalogue's result that carry whole model lists rather than
#: a summary; the UI payloads leave them out.
CATALOGUE_DETAIL_KEYS = frozenset({"models", "raw", "chat_sources"})


def chat_source_catalogue_path(root, provider_id: str, source: str):
    """Where the second Chat source's inventory lives, beside the provider's own."""
    return root / "catalogues" / f"{provider_id}.{source}.json"


def cached_catalogue(settings, root=None):
    root = root or state_root()
    observations = _observations(root)
    models, summaries = [], {}
    for provider_id in PROVIDERS:
        path = root / "catalogues" / (provider_id + ".json")
        inventory = read_json(path)
        imported_legacy = False
        if (not inventory and provider_id == "mistral"
                and settings["providers"][provider_id]["credential_mode"] == "vibe"
                and settings["providers"][provider_id].get("credential_revision", 0) == 0
                and cli_account_dir(settings, provider_id) is None):
            legacy = read_json(root / "catalog.json")
            if legacy.get("schema_version") == 2:
                if legacy.get("raw"):
                    try:
                        vibe = vibe_settings(cli_account_dir(settings, "mistral"))
                    except BridgeError:
                        vibe = {}
                    bare_settings = {"mappings": {slot: split_route(route)[1] for slot, route in settings["mappings"].items() if split_route(route)[0] == "mistral"}}
                    inventory = build_catalogue(legacy["raw"], bare_settings, vibe)
                    # Rebuilding a legacy projection must not make old metadata
                    # appear freshly fetched on every read.
                    inventory["fetched_at"] = legacy.get("fetched_at")
                else:
                    inventory = legacy
                inventory["source"] = "imported-provider-metadata"
                imported_legacy = True
        expected = connection_signature(provider_id, settings["providers"][provider_id])
        if inventory and not imported_legacy and inventory.get("connection_signature") != expected:
            summaries[provider_id] = {"needs_refresh": True, "warnings": ["Connection changed; refresh this provider's catalogue."]}
            continue
        if not inventory:
            summaries[provider_id] = {"needs_refresh": True}
            continue
        projected = project_catalogue(provider_id, inventory, settings, observations)
        # A cached Codex inventory can outlive the account's window; every
        # surface reads it from here, so lower it to the current native card.
        if settings["providers"][provider_id].get("credential_mode") == "cli":
            projected = native_context_models(provider_id, projected, config_dir=cli_account_dir(settings, provider_id))
        models.extend(projected)
        summaries[provider_id] = {"model_count": len(projected), "source": inventory.get("source", "provider"),
                                  "fetched_at": inventory.get("fetched_at"), "warnings": inventory.get("warnings", [])}
    # The second source Chat lists stays out of `models`: the desktop launchers
    # and the Providers pane follow the active source, and a route id is the
    # same on both, so merging would hand a launcher a route it cannot serve.
    chat_sources, source_summaries = chat_source_inventories(settings, root, observations)
    for provider_id, entry in source_summaries.items():
        summaries[provider_id]["chat_sources"] = entry
    return {"schema_version": 3, "models": models, "providers": summaries,
            "model_count": len(models), "needs_refresh": not bool(models), "chat_sources": chat_sources}


def _observations(root):
    observations = read_observations(root)
    # Old events were bare Mistral IDs. Keep them historical, without assigning
    # them to a different provider that happens to use the same model string.
    return {qualify(*split_route(identifier)): value for identifier, value in observations.items()}


def chat_source_inventories(settings, root, observations=None):
    """Project the second source Chat lists for each provider from its cached file.

    Returns the models, ``{provider: {source: [projected]}}``, and the summary
    the Providers pane shows, ``{provider: {source: {...}}}``; a missing or
    re-signed file is summarised as needing a refresh.
    """
    if observations is None:
        observations = _observations(root)
    projected, summaries = {}, {}
    for provider_id in PROVIDERS:
        source = chat_extra_source(settings["providers"][provider_id], provider_id)
        if source is None:
            continue
        alternate = chat_source_settings(settings, provider_id, source)
        inventory = read_json(chat_source_catalogue_path(root, provider_id, source))
        entry = summaries.setdefault(provider_id, {})
        if not inventory or inventory.get("connection_signature") != connection_signature(
                provider_id, alternate["providers"][provider_id]):
            entry[source] = {"needs_refresh": True, "model_count": 0,
                             "warnings": [f"Refresh this provider's catalogue to list its {CHAT_SOURCE_LABELS[source]} models in Chat."]}
            continue
        models = project_catalogue(provider_id, inventory, alternate, observations)
        if source == "cli":
            models = native_context_models(provider_id, models, config_dir=cli_account_dir(alternate, provider_id))
        projected.setdefault(provider_id, {})[source] = models
        entry[source] = {"model_count": len(models), "source": inventory.get("source", "provider"),
                         "fetched_at": inventory.get("fetched_at"), "warnings": inventory.get("warnings", [])}
    return projected, summaries


def chat_source_specs(settings, root=None):
    """Route specs for the second source Chat lists, read fresh from its cached file.

    Chat-only metadata: no desktop profile is written from it, so the gateway
    does not freeze it at start the way it freezes ``_model_specs``. A
    catalogue refreshed after the switch is turned on reaches the picker's
    next refresh and the next request without a gateway restart.
    """
    projected, _ = chat_source_inventories(settings, root or state_root())
    return {provider_id: {source: route_specs({"models": models}) for source, models in sources.items()}
            for provider_id, sources in projected.items()}


def attach_model_specs(settings, root=None, *, inventory=None):
    if inventory is None:
        inventory = cached_catalogue(settings, root)
    specs = route_specs(inventory)
    chat_specs = {provider_id: {source: route_specs({"models": projected}) for source, projected in sources.items()}
                  for provider_id, sources in inventory.get("chat_sources", {}).items()}
    return {**settings, "_model_specs": specs,
            "_display_names": {identifier: entry["display_name"] for identifier, entry in specs.items()},
            "_chat_source_specs": chat_specs}, inventory


def model_labels(settings: dict, entries=(), vibe=None):
    if entries and all("aliases" in entry and "display_name" in entry for entry in entries):
        return {identifier: entry["display_name"] for entry in entries for identifier in entry["aliases"]}
    if vibe is None:
        try:
            vibe = vibe_settings(cli_account_dir(settings, "mistral"))
        except BridgeError:
            vibe = {}
    identifiers = set(claude_routes(settings).values()) | {entry["id"] for entry in entries} | set(vibe.get("configured_models", []))
    return label_catalog(identifiers, entries, vibe)


def claude_running() -> bool:
    try:
        result = subprocess.run(["pgrep", "-f", "/Claude.app/Contents/MacOS/Claude"], capture_output=True, timeout=5)
        if result.returncode == 0:
            return True
        elif result.returncode == 1:
            return False
    except OSError:
        pass
    try:
        result = subprocess.run(["/bin/ps", "-axo", "comm="], capture_output=True, timeout=5, text=True)
        return any(line.strip().endswith("/Claude.app/Contents/MacOS/Claude") for line in result.stdout.splitlines())
    except OSError:
        return False


class ClaudeProfile:
    """Small write-ahead transaction over profile pointers, never session data."""

    def __init__(self, root: Path, application_support: Path | None = None, claude_home: Path | None = None):
        self.root = root
        self.support = application_support or Path.home() / "Library/Application Support"
        self.normal = self.support / "Claude/claude_desktop_config.json"
        self.third_party = self.support / "Claude-3p/claude_desktop_config.json"
        self.meta = self.support / "Claude-3p/configLibrary/_meta.json"
        self.profile = self.meta.parent / (PROFILE_ID + ".json")
        # The managed Claude Code inside Claude Desktop reads the user's own
        # Claude Code settings; catalogue rows are taught to it there.
        self.code_settings = (claude_home or Path.home() / ".claude") / "settings.json"
        self.journal = root / "profile-transaction.json"

    def active(self) -> bool:
        return read_json(self.meta).get("appliedId") == PROFILE_ID

    def prepare(self, settings: dict, token: str) -> dict:
        features = settings.get("claude_features") or {}
        profile = {
            "inferenceProvider": "gateway", "inferenceCredentialKind": "static",
            "inferenceGatewayBaseUrl": f"http://127.0.0.1:{settings['port']}",
            "inferenceGatewayApiKey": token, "inferenceGatewayAuthScheme": "bearer",
            "deploymentDisplayName": app_display_name(), "chatTabEnabled": True,
            "modelDiscoveryEnabled": True, "disableDeploymentModeChooser": True,
            # Claude preserves explicit existing context choices; this asks new
            # selections to prefer a truthful advertised 1M variant when one
            # exists, without fabricating a separate fixed-context model.
            "modelPrefer1mContext": True,
            "disableEssentialTelemetry": True, "disableNonessentialTelemetry": True,
            "autoModeEnabled": settings.get("auto_mode", False),
            # Chat Completions has no hosted WebSearch tool; local WebFetch and
            # all normal coding tools retain the desktop's permission handling.
            "disabledBuiltinTools": ["WebSearch"],
        }
        # Opt-in profile features. Each is a local capability whose inference
        # still runs through this gateway. Keys are added only when enabled:
        # Claude's config health check flags any key its build does not
        # recognise, even an explicit false (2.110.x does not recognise
        # builtinBrowserEnabled), and all of these default off in its schema.
        for setting, field in (("dictation", "dictationEnabled"),
                               ("builtin_browser", "builtinBrowserEnabled"),
                               ("scheduled_tasks", "scheduledTasksEnabled"),
                               ("cowork_tab", "coworkTabEnabled")):
            if features.get(setting) is True:
                profile[field] = True
        # claudeInChromeEnabled is deliberately never written: Claude reports
        # it is delivered only by the Anthropic-hosted control plane and
        # cannot be set from a local profile, so its presence alone triggers
        # the "configuration may need attention" banner.
        return profile

    @staticmethod
    def hub_row(row) -> bool:
        return isinstance(row, dict) and str(row.get("description", "")).startswith(HUB_ROW_PREFIX)

    def code_settings_operation(self, settings: dict):
        """Journal operation teaching Claude Code the catalogue ids, or (None, why not).

        Claude Code treats an id it does not know as an unknown model: no
        effort ladder, an assumed context window and a notice in every
        session. Its documented remedy is a modelPicker row whose behavesAs
        names a model it knows, so each catalogue row gets one that points at
        its tier's Claude model. enableWorkflows is added on request because
        the Ultracode level needs dynamic workflows.
        """
        from claude_context import claude_context_spec
        from protocol import _effective_context

        rows = claude_picker_rows(settings) if settings.get("claude_code_settings", True) else []
        workflows = settings.get("claude_workflows") is True
        if not rows and not workflows:
            return None, None
        try:
            current = read_json(self.code_settings)
        except BridgeError as exc:
            return None, str(exc)
        changes, hub_ids = {}, []
        if rows:
            picker = current.get("modelPicker")
            picker = dict(picker) if isinstance(picker, dict) else {}
            options = picker.get("options")
            kept = [row for row in options if not self.hub_row(row)] if isinstance(options, list) else []
            labels = settings.get("_display_names") or {}
            added = []
            for row in rows:
                target = CLAUDE_TIER_MODELS[row["tier"]]
                model = row["id"]
                spec = claude_context_spec((settings.get("_model_specs") or {}).get(row["route"], {}), settings)
                context = _effective_context(spec)
                if type(context) is int and context >= 1_000_000:
                    # Match /v1/models so managed Code does not select the
                    # bare, 200K spelling of an extended-context Desktop row.
                    model += "[1m]"
                    target += "[1m]"
                hub_ids.append(model)
                added.append({"model": model, "label": labels.get(row["route"], row["route"]),
                              "description": f"{HUB_ROW_PREFIX} · {row['route']} · behaves as {target}",
                              "behavesAs": target})
            picker["options"] = kept + added
            changes["modelPicker"] = picker
        if workflows:
            changes["enableWorkflows"] = True
        return {"path": str(self.code_settings), "existed": self.code_settings.exists(), "changes": changes,
                "previous": {k: {"present": k in current, "value": current.get(k)} for k in changes},
                "hub_rows": hub_ids}, None

    def activate(self, settings: dict, token: str, *, require_closed: bool = True) -> dict:
        if require_closed and claude_running():
            raise BridgeError("Claude is already open. Finish your current work and quit Claude, then launch it here.")
        if self.journal.exists():
            raise BridgeError("A previous profile transaction needs restoration before launching.")
        private_directory(self.root)
        profile = self.prepare(settings, token)
        meta = read_json(self.meta)
        entries = [e for e in meta.get("entries", []) if not isinstance(e, dict) or e.get("id") != PROFILE_ID]
        entries.append({"id": PROFILE_ID, "name": app_display_name()})
        targets = [(self.profile, profile), (self.meta, {"appliedId": PROFILE_ID, "entries": entries, "hybridPointer": None}),
                   (self.third_party, {"deploymentMode": "3p"}), (self.normal, {"deploymentMode": "3p"})]
        operations = []
        for path, changes in targets:
            before = read_json(path)
            operations.append({"path": str(path), "existed": path.exists(), "changes": changes,
                               "previous": {k: {"present": k in before, "value": before.get(k)} for k in changes}})
        code_operation, code_note = self.code_settings_operation(settings)
        if code_operation:
            operations.append(code_operation)
        atomic_json(self.journal, {"version": 1, "operations": operations})
        try:
            for op in operations:
                path = Path(op["path"])
                data = read_json(path)
                data.update(op["changes"])
                atomic_json(path, data)
        except Exception:
            self.restore(require_closed=False, rollback=True)
            raise
        result = {"active": True, "profile_id": PROFILE_ID}
        if code_operation:
            result["claude_code_settings"] = "written"
        elif code_note:
            result["claude_code_settings"] = "skipped: " + code_note
        accent_status = profile_accents(self.root, settings, active=True)
        if accent_status:
            result["claude_accents"] = accent_status
        return result

    def restore_code_settings(self, data: dict, op: dict) -> bool:
        """Undo the Claude Code settings operation, leaving the user's rows alone."""
        changed = False
        hub_ids = set(op.get("hub_rows", []))
        for key, applied in op["changes"].items():
            previous = op["previous"][key]
            current = data.get(key)
            if key == "modelPicker" and current != applied and isinstance(current, dict):
                # Edited since activation: drop only the rows the hub added.
                options = current.get("options")
                if isinstance(options, list):
                    kept = [row for row in options
                            if not self.hub_row(row) and not (isinstance(row, dict) and row.get("model") in hub_ids)]
                    if kept != options:
                        picker = {**current, "options": kept}
                        if not kept and not previous["present"] and set(picker) <= {"options"}:
                            data.pop(key, None)
                        else:
                            data[key] = picker
                        changed = True
                continue
            if current != applied or key not in data:
                continue
            if previous["present"]:
                data[key] = previous["value"]
            else:
                data.pop(key, None)
            changed = True
        return changed

    def restore(self, *, require_closed: bool = True, rollback: bool = False) -> dict:
        if require_closed and claude_running():
            raise BridgeError("Quit Claude before restoring its previous setup.")
        if not self.journal.exists():
            return {"restored": False, "message": "No saved profile change needs restoration."}
        journal = read_json(self.journal)
        allowed = {str(p) for p in (self.normal, self.third_party, self.meta, self.profile, self.code_settings)}
        if journal.get("version") != 1 or any(op.get("path") not in allowed for op in journal.get("operations", [])):
            raise BridgeError("The profile recovery journal is invalid; no Claude files were changed.")
        # If another manager selected a different profile, preserve its choices.
        external_switch = read_json(self.meta).get("appliedId") != PROFILE_ID and not rollback
        skipped = []
        for op in reversed(journal["operations"]):
            path = Path(op["path"])
            if path == self.code_settings:
                try:
                    data = read_json(path)
                except BridgeError:
                    skipped.append(path.name + ":unreadable")
                    continue
                if self.restore_code_settings(data, op):
                    if not data and not op["existed"]:
                        path.unlink(missing_ok=True)
                    else:
                        atomic_json(path, data)
                continue
            data = read_json(path)
            changed = False
            for key, applied in op["changes"].items():
                if path == self.meta and key == "entries" and isinstance(data.get(key), list):
                    previous_entries = op["previous"][key]["value"] or []
                    ours_before = [e for e in previous_entries if isinstance(e, dict) and e.get("id") == PROFILE_ID]
                    cleaned = [e for e in data[key] if not isinstance(e, dict) or e.get("id") != PROFILE_ID] + ours_before
                    if data[key] != applied or external_switch:
                        if cleaned != data[key]:
                            data[key] = cleaned
                            changed = True
                        continue
                if external_switch and path != self.profile:
                    skipped.append(path.name + ":" + key)
                    continue
                if data.get(key) != applied or key not in data:
                    skipped.append(path.name + ":" + key)
                    continue
                previous = op["previous"][key]
                if previous["present"]:
                    data[key] = previous["value"]
                else:
                    data.pop(key, None)
                changed = True
            if changed:
                if not data and not op["existed"]:
                    path.unlink(missing_ok=True)
                else:
                    atomic_json(path, data)
        self.journal.unlink()
        result = {"restored": True, "preserved_external_changes": len(skipped)}
        accent_status = profile_accents(self.root, None, active=False)
        if accent_status:
            result["claude_accents"] = accent_status
        return result


def inspect_state(root: Path) -> dict:
    from concurrent.futures import ThreadPoolExecutor
    # Imported lazily: vibe_profile imports this module for BridgeError and the
    # atomic writers, so a top-level import would be circular.
    from vibe_profile import VibeProfile

    settings = load_settings(root)
    result = {"settings": settings, "claude_installed": Path("/Applications/Claude.app").exists(),
              "recovery_needed": (root / "profile-transaction.json").exists(),
              "profile_active": ClaudeProfile(root).active()}

    def probe_provider(provider_id: str) -> dict:
        try:
            _, source = credentials(settings, provider_id)
            return {"credential_found": True, "credential_source": source}
        except (BridgeError, subprocess.TimeoutExpired) as exc:
            return {"credential_found": False, "credential_source": "Setup needed", "credential_error": str(exc)}

    vibe_profile = VibeProfile(root)
    # Overlap Keychain and process-status subprocesses while the main thread
    # projects the cached model catalogue and provider presentations.
    with ThreadPoolExecutor(max_workers=min(len(PROVIDERS) + 2, 10)) as pool:
        claude_future = pool.submit(claude_running)
        vibe_future = pool.submit(vibe_profile.status)
        provider_futures = [(provider_id, pool.submit(probe_provider, provider_id)) for provider_id in PROVIDERS]
        try:
            result["vibe"] = vibe_settings(cli_account_dir(settings, "mistral"))
        except BridgeError as exc:
            result["vibe_error"] = str(exc)
        result["provider_definitions"] = provider_presentations(settings)
        result["profile_id"] = PROFILE_ID
        cached = cached_catalogue(settings, root)
        result["catalog"] = cached.get("models", [])
        result["catalog_summary"] = {k: v for k, v in cached.items() if k not in CATALOGUE_DETAIL_KEYS}
        result["friendly_names"] = model_labels(settings, result["catalog"], result.get("vibe", {}))
        result["claude_running"] = claude_future.result()
        states = {provider_id: future.result() for provider_id, future in provider_futures}
        result.update(states["mistral"])
        result["provider_states"] = states
        result.update(vibe_future.result())
    return result


def discover_chat_source(settings, provider_id, source, root=None):
    """Discover the second source Chat lists for a provider.

    Runs the same discovery the provider would run if ``source`` were its
    active credential mode, and caches it beside the provider's own file under
    that mode's own signature. A failure here (no key saved, a signed-out CLI)
    is recorded as the inventory's warning rather than raised: it must never
    fail the refresh of the active source the desktop launchers depend on.
    """
    root = root or state_root()
    alternate = chat_source_settings(settings, provider_id, source)
    connection = alternate["providers"][provider_id]
    key = ""
    try:
        key, _ = credentials(alternate, provider_id)
        if source == "cli":
            inventory = discover_via_cli(provider_id, config_dir=cli_account_dir(alternate, provider_id))
        else:
            inventory = discover(provider_id, connection, key)
    except Exception as exc:  # noqa: BLE001 - recorded, never raised past the active source
        detail = str(exc).replace(key, "[redacted]") if key else str(exc)
        inventory = {"provider_id": provider_id, "models": [], "source": source,
                     "warnings": [f"Chat cannot list this provider's {CHAT_SOURCE_LABELS[source]} models: {detail}"]}
    inventory["connection_signature"] = connection_signature(provider_id, connection)
    inventory["fetched_at"] = time_now_iso()
    atomic_json(chat_source_catalogue_path(root, provider_id, source), inventory)
    return inventory


def discover_provider(settings, provider_id, root=None):
    root = root or state_root()
    if provider_id not in PROVIDERS:
        raise BridgeError("Unknown inference provider.")
    try:
        key, source = credentials(settings, provider_id)
    except BridgeError:
        if PROVIDERS[provider_id].get("capabilities", {}).get("model_discovery") != "documentation":
            raise
        key, source = "", "Public provider documentation; credential not configured"
    if cli_credential_mode(settings, provider_id):
        # The CLI owns this login. Its own catalogue report is the inventory:
        # no HTTP endpoint is contacted and no key is resolved for this mode.
        inventory = discover_via_cli(provider_id, config_dir=cli_account_dir(settings, provider_id))
    else:
        try:
            inventory = discover(provider_id, settings["providers"][provider_id], key)
        except ValueError as exc:
            raise BridgeError(str(exc).replace(key, "[redacted]") if key else str(exc)) from exc
    inventory["connection_signature"] = connection_signature(provider_id, settings["providers"][provider_id])
    inventory["fetched_at"] = time_now_iso()
    atomic_json(root / "catalogues" / (provider_id + ".json"), inventory)
    extra = chat_extra_source(settings["providers"][provider_id], provider_id)
    if extra is not None:
        discover_chat_source(settings, provider_id, extra, root)
    return source


def bootstrap_metadata(root: Path):
    """Seed a preview with non-secret Mistral catalogue data only."""
    source = os.environ.get("MISTRAL_BRIDGE_SEED_CATALOG")
    target = root / "catalog.json"
    if not source or target.exists():
        return
    seed = read_json(Path(source))
    if seed.get("schema_version") == 2 and isinstance(seed.get("raw"), dict):
        private_directory(root)
        atomic_json(target, seed)


def time_now_iso():
    from datetime import datetime, timezone
    return datetime.now(timezone.utc).isoformat()
