#!/usr/bin/env python3
"""Provider Hub's private worker for Python 3.11 or newer."""
from __future__ import annotations

import argparse
import copy
import fcntl
import hashlib
import hmac
import http.client
import ipaddress
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request

import cli_routes
import usage_ledger
from bridge_core import (BridgeError, CATALOGUE_DETAIL_KEYS, ClaudeProfile, MAX_REQUEST_BODY, atomic_json, attach_model_specs, bootstrap_metadata, cached_catalogue, chat_source_specs, credentials, discover_provider, gateway_token,
                         inspect_state, key_account_states, load_settings, model_labels, prepare_vibe_account, private_directory, private_token, read_json, ssl_context, state_root, validate_settings)
from catalogue_lifecycle import (CataloguePreparationError, catalogue_fingerprint,
                                 prepare_launch, refresh_all, require_prepared,
                                 runtime_fingerprint_error,
                                 validate_prepared_launch)
from catalogue import build_catalogue, read_observations
from hub_config import CHAT_SOURCE_LABELS, chat_extra_source, claude_routes, cli_account_dir, connection_signature, provider_presentations, qualify, split_route
from launch_selection import apply_plan, effective_launch_settings, require_launchable, servable_shortfall, usable_providers, write_plan
from ollama_lifecycle import (PREFILL_TIMEOUT_SECONDS, RuntimeContexts, canonical_model, cloud_model,
                              http_transport, lease_seconds, release as release_resident_model,
                              running_contexts, serving_context, with_runtime_context)
from providers import PROVIDERS, prepare_request, ProviderError
from rate_limit import (MAX_UPSTREAM_ATTEMPTS, RETRYABLE_STATUSES, SLOT_RETRY_AFTER, SLOT_WAIT_TIMEOUT,
                        THROTTLE_CAP, ProviderAdmission, ProviderThrottle, parse_retry_after)
from devin_agent import (DESCRIPTOR as DEVIN_DESCRIPTOR, DevinAgentError,
                         create_session as devin_create_session,
                         list_sessions as devin_list_sessions,
                         get_session as devin_get_session,
                         archive_session as devin_archive_session,
                         cancel_session as devin_cancel_session,
                         submit_task as devin_submit_task,
                         catalogue as devin_catalogue)
from cerebras_replay import CerebrasReplayError, CerebrasStreamAdapter, sanitize_compacted_messages, sign_thinking, validate_messages
from gemini_provider import GeminiError, GeminiStreamAdapter, translate_response as translate_gemini_response, _estimated_input_tokens as estimated_gemini_tokens
from protocol import (StreamTranslator, apply_mapping_options, apply_mistral_prefix, compact_conversation, compact_threshold, estimated_tokens, limit_image_history, mapping_options_for, reported_input_tokens, TokenCalibration, trim_stale_tool_results, validate_mistral_roles,
                      model_catalog, normalize_native_message, resolve_model, response_shape, rewrite_context_reminders, translate_request,
                      ultracode_active, with_ultracode_note, with_identity_note, without_reasoning_controls, mask_effort_rejection,
                      translate_response, _effective_context)
from responses_native import ResponseOwnership, handle_responses, NATIVE_PROVIDERS
from openai_responses import ResponsesStreamToChat, ResponsesTranslationError, responses_to_chat
import openai_persistent
from codex_accent import bridge_command as codex_accent_bridge
from codex_catalogue import catalogue_digest, choices as codex_choices, launch_settings as codex_launch_settings
from vibe_catalogue import catalogue_digest as vibe_catalogue_digest, choices as vibe_choices, launch_settings as vibe_launch_settings
from vibe_profile import VibeProfile
from antigravity_catalogue import (catalogue_digest as antigravity_catalogue_digest,
                                   choices as antigravity_choices,
                                   launch_settings as antigravity_launch_settings)
from antigravity_profile import AntigravityProfile
from gemini_bridge import (is_gemini_path as is_gemini_request, serve as serve_gemini,
                           serve_models as serve_gemini_models)
from chat_catalogue import chat_choices, chat_connection, native_search_available
from chat_provider_activity import completion_activity_events, uses_provider_activity
from codex_profile import CodexProfile
from codex_projects import disk_root_projects
from codex_runtime import qualify_runtime, runtime_signature
from claude_context import claude_context_spec

MAX_BODY = 32 * 1024 * 1024
CLI_KEEPALIVE_INTERVAL = 5.0
# After the stream is committed, ping sparingly. Claude Code lets pings re-arm
# its 300 s idle watchdog only 30 times in a row, so a silent CLI phase (long
# thinking, buffered tool-call text) is aborted after ~30 pings + 300 s: 7.5
# minutes at 5 s, 20 minutes at 30 s. The loopback Responses reader times out
# at 180 s, so this must stay well below that.
CLI_KEEPALIVE_REPEAT = 30.0


def build_identity(resources=None):
    """Report the running bundle's identity without exposing build host paths."""
    resources = Path(resources) if resources is not None else Path(__file__).resolve().parent.parent
    identity = {"version": "development", "build": None, "source_revision": None,
                "source_dirty": None, "source_verification": "unverified"}
    try:
        manifest = json.loads((resources / "build-manifest.json").read_text(encoding="utf-8"))
        application, source = manifest["application"], manifest["source"]
        version, build, revision = application["version"], application["build"], source["revision"]
        if not isinstance(version, str) or not isinstance(build, str):
            return identity
        if revision is not None and (not isinstance(revision, str) or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", revision)):
            return identity
        dirty, verification = source.get("dirty"), source.get("verification", "unverified")
        if dirty is not None and type(dirty) is not bool:
            return identity
        if verification not in {"git-head", "git-tree", "unverified-export", "unverified"}:
            return identity
        return {"version": version, "build": build, "source_revision": revision,
                "source_dirty": dirty, "source_verification": verification}
    except (OSError, ValueError, KeyError, TypeError):
        return identity


BUILD_IDENTITY = build_identity()
MAX_PROVIDER_REQUESTS = 16


def save_key_metadata(root: Path, provider_id: str, value: dict, *, credential_saved=True) -> dict:
    """Persist only the credential slot, never a pane's pending routing edits."""
    if provider_id not in PROVIDERS or not PROVIDERS[provider_id].get("credential_account"):
        raise BridgeError("This provider does not have an API-key slot.")
    if not isinstance(value, dict) or set(value) - {"key_account", "key_accounts"}:
        raise BridgeError("Save key accepts only API-key account metadata.")
    settings = load_settings(root)
    connection = settings["providers"][provider_id]
    if credential_saved:
        if provider_id != "mistral":
            connection["credential_mode"] = "keychain"
        connection["credential_revision"] += 1
    for field in ("key_account", "key_accounts"):
        if field in value:
            connection.pop(field, None)
            if value[field] is not None: connection[field] = value[field]
    settings = validate_settings(settings)
    if not credential_saved:
        # Selecting an existing primary key must not overwrite its secret or
        # turn a live subscription route into a different credential source.
        if settings["providers"][provider_id]["credential_mode"] == "keychain":
            if not any(row["active"] and row["found"] for row in key_account_states(settings, provider_id)):
                raise BridgeError("Save a key in the selected account before making it primary.")
    private_directory(root)
    atomic_json(root / "settings.json", settings)
    return settings


def _inventory_reusable(saved: dict, planned: dict, inventory: dict) -> bool:
    """Return True when cached_catalogue(planned, root) is provably identical to inventory."""
    if saved == planned:
        return True
    if (saved.get("providers") != planned.get("providers")
            or saved.get("branding_overrides") != planned.get("branding_overrides")
            or saved.get("mappings") != planned.get("mappings")):
        return False
    advertised = {entry["id"] for entry in inventory.get("models", ())}
    for entry in inventory.get("models", ()):
        advertised.update(entry.get("aliases") or ())

    def selected(cfg: dict):
        return (
            tuple(route for route in claude_routes(cfg).values() if route in advertised),
            tuple(route for route in (cfg.get("codex_model"), *(cfg.get("codex_catalogue") or ()))
                  if route and route in advertised),
        )

    return selected(saved) == selected(planned)


class Runtime:
    def __init__(self, root: Path, upstream_url=None, key=None, request_planner=None):
        self.root = root
        # CLI turn timings, including whether a live CLI was reused or why not.
        cli_routes.TurnTiming.default_log = str(Path(root) / "cli-timing.jsonl")
        # Serve the selection the prepare step projected (launch-plan.json),
        # so the snapshot matches what activation handed the desktop app.
        stamp = self._chat_stamp()
        saved = load_settings(root)
        inventory = cached_catalogue(saved, root)
        planned, _ = apply_plan(saved, inventory, root)
        self.settings, self.catalogue = attach_model_specs(
            planned, root, inventory=inventory if _inventory_reusable(saved, planned, inventory) else None)
        self._chat_projection = (stamp, self.settings)
        # Runtime snapshots model planning metadata at startup or refresh.
        # Activation checks this fingerprint after launch preparation so a
        # newly prepared selected route cannot be served by an older snapshot.
        self.catalogue_fingerprint = catalogue_fingerprint(
            self.settings, root, model_specs=self.settings["_model_specs"])
        self.token = gateway_token(root)
        self.replay_key = private_token(root, "reasoning-signing-key")
        self.response_ownership = ResponseOwnership(root)
        self.codex_catalogue_digest = catalogue_digest(self.settings, self.catalogue)
        self.vibe_catalogue_digest = vibe_catalogue_digest(self.settings, self.catalogue)
        self.antigravity_catalogue_digest = antigravity_catalogue_digest(self.settings, self.catalogue)
        self.key = key
        self.source = "Provider-specific credentials"
        self.upstream_url = upstream_url
        self.request_planner = request_planner
        self.credential_cache = {}
        self.lock = threading.Lock()
        self.semaphore = threading.BoundedSemaphore(MAX_PROVIDER_REQUESTS)
        self.admission = ProviderAdmission(self.semaphore, capacity=MAX_PROVIDER_REQUESTS)
        self.throttle = ProviderThrottle()
        self.calibration = TokenCalibration()
        # Mistral reports a model-dependent image count only when rejecting a
        # request. Remember it for later turns in this gateway process.
        # (provider_id, upstream_model) -> the image ceiling that provider
        # stated in a rejection; see IMAGE_LIMIT_ERRORS.
        self.image_limits = {}
        # The context each Ollama model was last loaded with; see
        # ollama_lifecycle.RuntimeContexts.
        self.ollama_contexts = RuntimeContexts(root)
        self.active = 0
        self.completed = 0
        self.failed = 0
        self.input_tokens = 0
        self.output_tokens = 0
        self.estimated_input_tokens = 0
        self.cache_read_input_tokens = 0
        self.cache_creation_input_tokens = 0
        self.last_error = ""
        self.last_model = ""
        self.started = time.time()
        self.stopping = threading.Event()
        self.connections = set()
        self.provider_counts = {provider_id: {"completed": 0, "failed": 0, "input_tokens": 0, "output_tokens": 0,
            "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0, "total_input_tokens": 0,
            "estimated_input_tokens": 0} for provider_id in PROVIDERS}

    def request_snapshot(self):
        with self.lock:
            return RequestRuntime(self)

    def refresh_routes(self, expected=None):
        """Install prepared routing for new requests; existing requests keep it."""
        stamp = self._chat_stamp()
        saved = load_settings(self.root)
        inventory = cached_catalogue(saved, self.root)
        planned, _ = apply_plan(saved, inventory, self.root)
        settings, catalogue = attach_model_specs(
            planned, self.root, inventory=inventory if _inventory_reusable(saved, planned, inventory) else None)
        fingerprint = catalogue_fingerprint(settings, self.root, model_specs=settings["_model_specs"])
        digest = catalogue_digest(settings, catalogue)
        vibe_digest = vibe_catalogue_digest(settings, catalogue)
        antigravity_digest = antigravity_catalogue_digest(settings, catalogue)
        actual = {"catalogue_fingerprint": fingerprint, "codex_catalogue_digest": digest,
                  "vibe_catalogue_digest": vibe_digest,
                  "antigravity_catalogue_digest": antigravity_digest}
        if any(actual[key] != value for key, value in (expected or {}).items()):
            raise BridgeError("The prepared selection changed. Try launching again.")
        with self.lock:
            if self.stopping.is_set():
                raise BridgeError("The gateway is stopping. Try launching again.")
            if settings["port"] != self.settings["port"]:
                raise BridgeError("Keep the running gateway's port until its connected sessions close.")
            self.settings, self.catalogue = settings, catalogue
            self.catalogue_fingerprint, self.codex_catalogue_digest = fingerprint, digest
            self.vibe_catalogue_digest = vibe_digest
            self.antigravity_catalogue_digest = antigravity_digest
            self.credential_cache = {}
            self._credential_settings = self._cli_account_settings = None
            self._chat_projection = (stamp, settings)
        return self.status()

    def resolve_route(self, requested, settings=None):
        settings = settings or self.settings
        if not isinstance(requested, str):
            raise BridgeError("Choose a model route.")
        try:
            route = resolve_model(requested, claude_routes(settings))
        except BridgeError:
            route = qualify(*split_route(requested.removesuffix("[1m]")))
        if route not in settings["_model_specs"]:
            raise BridgeError("This route is not in the current provider catalogue. Refresh its models first.")
        return route

    def _chat_stamp(self):
        """What a fresh Chat projection depends on: settings, plan and cached catalogues.

        The activity logs feed only context observations and change on every
        request, so they are left out; the startup snapshot ignores them too.
        """
        stamp = []
        for path in (self.root / "settings.json", self.root / "launch-plan.json", self.root / "catalog.json"):
            try:
                info = path.stat()
                stamp.append((path.name, info.st_ino, info.st_mtime_ns, info.st_size))
            except OSError:
                stamp.append((path.name, None))
        try:
            with os.scandir(self.root / "catalogues") as entries:
                for entry in sorted(entries, key=lambda e: e.name):
                    info = entry.stat()
                    stamp.append((entry.name, info.st_ino, info.st_mtime_ns, info.st_size))
        except OSError:
            stamp.append(("catalogues", None))
        return tuple(stamp)

    def chat_settings(self):
        """Saved settings with route specs projected fresh, for Chat alone.

        Desktop launches keep the snapshot taken at start or at a launch
        refresh, because their profiles were written from it. Chat writes no
        profile, so a route ticked, or a model a catalogue refresh found, after
        the gateway started reaches its picker and its next turn without a
        restart. Rebuilt only when a file it reads changes; an unreadable state
        keeps the last good projection, then the startup snapshot.
        """
        stamp = self._chat_stamp()
        with self.lock:
            cached = getattr(self, "_chat_projection", None)
            if cached is not None and cached[0] == stamp:
                return cached[1]
        try:
            saved = load_settings(self.root)
            inventory = cached_catalogue(saved, self.root)
            planned, _ = apply_plan(saved, inventory, self.root)
            fresh, _ = attach_model_specs(
                planned, self.root, inventory=inventory if _inventory_reusable(saved, planned, inventory) else None)
        except (BridgeError, OSError, ValueError):
            return cached[1] if cached is not None else self.settings
        with self.lock:
            self._chat_projection = (stamp, fresh)
        return fresh

    def cli_account_dir(self, provider_id):
        """The active CLI account's config folder, read live from settings.json.

        Unlike model planning, which snapshots at startup, the account choice
        is re-read whenever the settings file changes, so switching to another
        subscription (say, when one plan runs out) takes effect on the next
        turn without restarting the gateway or quitting the desktop app.
        Every account serves the same routes, so the catalogue snapshot stays
        valid. An unreadable file keeps the last good choice.
        """
        try:
            stamp = (self.root / "settings.json").stat().st_mtime_ns
        except OSError:
            stamp = None
        with self.lock:
            cached = getattr(self, "_cli_account_settings", None)
            if cached is not None and cached[0] == stamp:
                return cli_account_dir(cached[1], provider_id)
        try:
            live = load_settings(self.root) if stamp is not None else self.settings
        except (BridgeError, OSError, ValueError):
            live = cached[1] if cached is not None else self.settings
        with self.lock:
            self._cli_account_settings = (stamp, live)
        return cli_account_dir(live, provider_id)

    def provider_key(self, provider_id):
        if self.key is not None:
            return self.key
        live = self.credential_settings()
        signature = connection_signature(provider_id, live["providers"][provider_id])
        with self.lock:
            cached = self.credential_cache.get(provider_id)
        if cached is None or cached[0] != signature:
            resolved = credentials(live, provider_id)
            with self.lock:
                self.credential_cache[provider_id] = (signature, resolved)
            return resolved[0]
        return cached[1][0]

    def credential_settings(self):
        """Reload key revisions/accounts between calls; keep running routes stable.

        A provider request already owns its headers/key. Saving a replacement
        never closes that socket or changes the model/source it is executing.
        """
        try:
            stat = (self.root / "settings.json").stat()
            stamp = (stat.st_ino, stat.st_mtime_ns, stat.st_size)
        except OSError:
            stamp = None
        with self.lock:
            cached = getattr(self, "_credential_settings", None)
            if cached is not None and cached[0] == stamp: return cached[1]
        live = copy.deepcopy(self.settings)
        saved = load_settings(self.root) if stamp is not None else self.settings
        for provider_id, connection in live["providers"].items():
            current = saved["providers"][provider_id]
            # A saved key may replace an environment API credential too.
            # An installed-CLI route keeps its process, login and protocol.
            if connection["credential_mode"] not in {"cli", "vibe"} and current["credential_mode"] == "keychain":
                connection["credential_mode"] = "keychain"
            for field in ("credential_revision", "key_account", "key_accounts"):
                connection.pop(field, None)
                if field in current: connection[field] = copy.deepcopy(current[field])
            if provider_id == "mistral" and connection["credential_mode"] == "vibe":
                for field in ("cli_account", "cli_accounts"):
                    connection.pop(field, None)
                    if field in current: connection[field] = copy.deepcopy(current[field])
        with self.lock:
            self._credential_settings = (stamp, live)
        return live

    def chat_route(self, requested, connection, settings):
        """Resolve a Chat request's route and spec on the credential source its account names.

        Both sources are read fresh, since Chat writes no desktop profile:
        the active one from ``chat_settings`` (the same projection a launch
        would take now), the second (hub_config.chat_sources) from its cached
        catalogue (``settings`` is the saved state naming it). A route ticked
        or a catalogue refreshed reaches the next request without a restart.
        Both are keyed the same way, because a route id reads the same on
        both while the models behind it need not.
        """
        provider_id = split_route(requested)[0]
        current = self.chat_settings()
        if provider_id == "mistral" and connection["credential_mode"] == "vibe":
            account = connection.get("cli_account") or ""
            specs = current.get("_vibe_chat_specs") or {}
            spec = specs.get(account, {}).get(qualify(*split_route(requested)))
            if spec is None:
                raise BridgeError("This model is not in the selected Vibe account's catalogue. Refresh Mistral's models or choose another model.")
            return spec["id"], spec
        active_mode = current["providers"][provider_id]["credential_mode"]
        if (connection["credential_mode"] == active_mode
                or connection["credential_mode"] not in {"cli", "vibe"} and active_mode not in {"cli", "vibe"}):
            route = self.resolve_route(requested, current)
            return route, current["_model_specs"][route]
        source = chat_extra_source(settings["providers"][provider_id], provider_id)
        if connection["credential_mode"] != source:
            # Only an active source changed since start reaches here: the
            # snapshot was built for the earlier one and cannot serve the new.
            raise BridgeError("The gateway started on this provider's earlier credential source. "
                              "Restart the gateway to chat on the one now chosen.")
        specs = chat_source_specs(settings, self.root).get(provider_id, {}).get(source) or {}
        spec = specs.get(qualify(*split_route(requested)))
        if spec is None:
            raise BridgeError(f"This model is not in the {CHAT_SOURCE_LABELS[source]} catalogue Chat lists for this "
                              "provider. Refresh the provider's models, or choose another model.")
        return spec.get("id") or requested, spec

    def plan(self, payload):
        is_chat = payload.get("_provider_hub_surface") == "chat"
        chat_directory = None
        chat_scope = None
        if is_chat:
            try:
                provider_id = split_route(payload.get("model"))[0]
                saved = load_settings(self.root)
                selected_settings, connection, chat_directory, chat_scope = chat_connection(
                    saved, provider_id, payload.get("_provider_hub_account", ""),
                    payload.get("_provider_hub_connection"))
            except ValueError as exc:
                raise BridgeError(str(exc)) from exc
            route, spec = self.chat_route(payload.get("model"), connection, saved)
        else:
            route = self.resolve_route(payload.get("model"))
            spec = self.settings["_model_specs"][route]
            selected_settings = self.credential_settings()
        provider_id, upstream_model = split_route(route)
        persistent = openai_persistent.requested(payload)
        native_directory = chat_directory
        if not is_chat:
            connection = selected_settings["providers"][provider_id]
        native_cli = cli_routes.cli_credential_mode(selected_settings, provider_id)
        if native_cli and not is_chat:
            native_directory = (cli_account_dir(selected_settings, provider_id) if provider_id == "mistral"
                                else self.cli_account_dir(provider_id))
            if provider_id == "mistral":
                # The desktop snapshot names the route. Resolve that route
                # again on the live Vibe account before starting its session.
                account = connection.get("cli_account") or ""
                current = self.chat_settings().get("_vibe_chat_specs") or {}
                spec = current.get(account, {}).get(route)
                if spec is None:
                    raise BridgeError("The active Vibe account does not offer this desktop model. Refresh Mistral's models or change the selection.")
        if provider_id == "codex" and connection.get("credential_mode") == "cli":
            spec = cli_routes.current_context_spec(provider_id, upstream_model, spec,
                config_dir=chat_directory if is_chat else self.cli_account_dir(provider_id))
        if persistent:
            if provider_id != "codex" or not is_chat or not openai_persistent.supported(upstream_model):
                raise BridgeError("Persistent reasoning is available for GPT-6.3 Astra in Provider Hub Chat.")
            if native_cli:
                from codex_cli_agent import has_persistent_effort
                if not has_persistent_effort(upstream_model, native_directory):
                    raise BridgeError("This Codex account does not advertise Persistent reasoning for Astra. Refresh its models first.")
                spec = {**spec, "reasoning": True}
        if is_chat:
            if not native_search_available(spec, connection, provider_id):
                # Recheck the live route: Chat's model list may predate a refresh.
                payload = {key: value for key, value in payload.items() if key != "_web_search"}
        if payload.get("_provider_hub_surface") not in {"responses", "chat"}:
            spec = claude_context_spec(spec, self.settings)
        if provider_id == "ollama":
            # Ollama trims a prompt past its loaded window without saying so,
            # so compact and bound the request to that window, not the far
            # larger maximum the model declares.
            spec = with_runtime_context(spec, self.ollama_context_for(connection, upstream_model))
        context = _effective_context(spec)
        options = mapping_options_for(payload.get("model"), {} if is_chat else self.settings)
        if not is_chat:
            payload = apply_mapping_options(payload, self.settings)
        # Ultracode announces itself only through reminders Claude Code writes
        # into user turns, which a non-Claude model has no reason to read as
        # standing orchestration instructions. One system note carries the
        # intent across the translation. It rides the top-level system field
        # rather than a message so it survives compaction, and it is skipped
        # for a route the user has asked to run without a system prompt.
        # Everything here arrives wearing a Claude model id, and the harness
        # prompt then tells the model it is that Claude model. One line says
        # who is actually answering, added before the request is built so it
        # sits inside the prompt-cache key rather than after it was computed.
        #
        # Not on a one-token request: that is Desktop's health probe, which
        # only checks that a valid Messages reply comes back, and nothing
        # answering in one token can use the information anyway. Keeping the
        # probe's shape untouched also keeps it diagnosable - a greyed-out
        # model picker was traced to that request once already.
        wants_output = payload.get("max_tokens")
        if not options.get("omit_system") and not (type(wants_output) is int and wants_output <= 1):
            identity = with_identity_note(payload.get("system"), spec, harness="Provider Hub Chat") if is_chat else with_identity_note(payload.get("system"), spec)
            payload = {**payload, "system": identity}
        if ultracode_active(payload) and not options.get("omit_system"):
            payload = {**payload, "system": with_ultracode_note(payload.get("system"))}
        # A route with no reasoning axis is still shown the slider, so it will
        # be asked for an effort. The shared control block in providers
        # ignores that too, but several builders refuse on their own before
        # reaching it, so the controls come off here as well.
        payload, reasoning_dropped = (without_reasoning_controls(payload)
                                      if spec.get("reasoning") is False else (payload, []))
        image_compaction = None
        if provider_id in IMAGE_LIMIT_ERRORS:
            with self.lock:
                image_limit = self.image_limits.get((provider_id, upstream_model))
            if image_limit is not None:
                messages, image_compaction = limit_image_history(payload.get("messages"), image_limit,
                                                                 IMAGE_LIMIT_ERRORS[provider_id][0])
                if image_compaction["removed"]:
                    payload = {**payload, "messages": messages}
                    image_compaction = {"limit": image_limit, **image_compaction}
                else:
                    image_compaction = None
        raw_estimate_fn = estimated_gemini_tokens if provider_id == "gemini" else estimated_tokens
        # Scale the pessimistic byte estimate by what this route's provider
        # has actually reported for earlier requests (never upwards), so a
        # code-heavy Codex thread is not refused or compacted long before
        # the provider's own window, or the client's own compaction, applies.
        calibration_factor = self.calibration.factor(route)
        estimate_fn = lambda value: max(1, int(raw_estimate_fn(value) * calibration_factor))
        estimate = estimate_fn(payload)
        tool_result_trimming = None
        if type(context) is int and estimate >= context:
            # Last resort before the refusal below: an agent transcript's bulk
            # is old tool output, and the wire history is only a view of the
            # chat's saved transcript. Collapse every tool result but the
            # newest few *before* compaction runs, so the freed room lets the
            # compactor keep more of the conversation instead of the refusal
            # firing on what is left. Nothing trimmed here is persisted; the
            # client keeps its own history and the host stores the full text
            # of every tool result as a searchable transcript entry.
            trimmed, trim_stats = trim_stale_tool_results(payload.get("messages") or [])
            if trim_stats["trimmed"]:
                payload = {**payload, "messages": trimmed}
                estimate = estimate_fn(payload)
                tool_result_trimming = trim_stats
                self.record("tool_results_trimmed", route, 200, trim_stats)
        # Compact before enforcing the hard window: Claude Desktop meters the
        # session at 200K/1M regardless of the selected route, so a small-window
        # route would otherwise fail instead of trimming old turns first. The
        # threshold also reserves room for the requested output so input
        # pressure cannot silently shrink the response below what the client
        # asked for (effective request after the model's own output cap).
        wanted_output = payload.get("max_tokens")
        if type(wanted_output) is not int or wanted_output <= 0:
            wanted_output = 4096
        model_output_cap = spec.get("max_output")
        if type(model_output_cap) is int and model_output_cap > 0:
            wanted_output = min(wanted_output, model_output_cap)
        auto_compact = None
        threshold = compact_threshold(context, options, reserve_output=wanted_output)
        if threshold is not None and estimate >= threshold:
            compacted_payload = compact_conversation(payload, threshold, estimate=estimate_fn)
            after = estimate_fn(compacted_payload)
            if after < estimate:
                auto_compact = {"threshold": threshold, "requested_output": wanted_output,
                                "estimated_before": estimate, "estimated_after": after}
                payload = compacted_payload
                estimate = after
                self.record("compacted", route, 200, {"estimated_before": auto_compact["estimated_before"],
                                                      "estimated_after": after})
        if type(context) is int and estimate >= context:
            raise BridgeError(f"Provider Hub did not send this request: the conversation (~{estimate:,} tokens, "
                              f"gateway estimate) is above the {context:,}-token context limit "
                              f"{PROVIDERS[provider_id]['name']} reports for this model.")
        if payload.get("model", "").endswith("[1m]") and (type(context) is not int or context < 1000000):
            raise BridgeError("A 1M context window has not been established for this route.")
        # Translate a trailing bare assistant message to a Mistral prefill
        # prefix first, then validate the remaining role requirements.
        if provider_id == "mistral" and not native_cli:
            payload = apply_mistral_prefix(payload)
            validate_mistral_roles(payload)
        # A native Claude signature is bound to its original system/messages.
        # Rewriting old remaining-token reminders on each call invalidates
        # that prefix even in an otherwise append-only tool loop. The native
        # request still enforces real context/output limits below.
        # Lean Chat enforces its own live budget and reference snapshots.
        # Rewriting historical budget text at each step would invalidate the
        # append-only prefix used by these audited transports.
        stable_chat = is_chat and provider_id in {"codex", "grok", "antigravity", "kimi", "mistral", "ollama"}
        rewritten = payload if provider_id == "claude" or stable_chat else rewrite_context_reminders(payload, context, estimate)
        reminders_rewritten = rewritten is not payload
        payload = rewritten
        key = "" if native_cli else (
            (self.key if self.key is not None else credentials(selected_settings, provider_id)[0])
            if is_chat else self.provider_key(provider_id))
        scope = chat_scope if is_chat else connection_signature(provider_id, connection)
        # Bind replay to the actual credential as well as the configured revision.
        # This covers API credential rotation between gateway runs.
        scope += ":" + hmac.new(self.replay_key.encode(), key.encode(), hashlib.sha256).hexdigest()
        replay_required = provider_id == "cerebras" and spec.get("reasoning_history") in {"adapter_required", "gateway_signed_replay", "gateway_signed_replay_required"}
        cerebras_repair = None
        try:
            if provider_id == "cerebras":
                try:
                    replay = validate_messages(payload.get("messages"), upstream_model, scope, self.replay_key,
                                               require_tool_reasoning=replay_required)
                except CerebrasReplayError:
                    # Desktop compaction rewrites old assistant output, which
                    # invalidates gateway-bound signatures. Repair the history
                    # (strip broken traces, drop unverified tool cycles) so the
                    # follow-up turn runs instead of failing with HTTP 400.
                    sanitized, replay, cerebras_repair = sanitize_compacted_messages(
                        payload.get("messages"), upstream_model, scope, self.replay_key,
                        require_tool_reasoning=replay_required)
                    payload = {**payload, "messages": sanitized}
            else:
                replay = None
            request_options = {"reasoning_by_message": replay} if provider_id == "cerebras" else {}
            if provider_id == "gemini":
                request_options.update(replay_scope=scope, replay_key=self.replay_key)
            if calibration_factor < 1.0:
                # The provider builder repeats the window check on its own
                # byte estimate; hand it the same learned factor.
                request_options["estimate_factor"] = calibration_factor
            if native_cli:
                # The CLI owns this login: skip HTTP request building entirely.
                # The adapter turns the payload into a prompt-in/text-out turn.
                if provider_id == "mistral":
                    upstream_model = spec.get("vibe_alias")
                    if not upstream_model:
                        raise BridgeError("Refresh Mistral's Vibe catalogue before using this route.")
                plan = cli_routes.plan_turn(provider_id, upstream_model, payload, spec,
                                            wanted_output=wanted_output, config_dir=native_directory)
            else:
                plan = (self.request_planner or prepare_request)(provider_id, connection, key, payload, upstream_model, spec, **request_options)
        except (ProviderError, CerebrasReplayError) as exc:
            raise BridgeError(str(exc).replace(key, "[redacted]") if key else str(exc)) from exc
        plan.update(route=route, provider_id=provider_id, provider_name=PROVIDERS[provider_id]["name"],
                    private_key=key, upstream_model=upstream_model, replay_scope=scope, replay_required=replay_required,
                    model_spec=spec, estimate_raw=raw_estimate_fn(payload))
        plan["credential_mode"] = connection.get("credential_mode")
        plan["surface"] = ("chat" if is_chat else "responses" if payload.get("_provider_hub_surface") == "responses" else "messages")
        # Fixed at planning time, so the usage ledger names the account this
        # request actually ran as even if the active account changes mid-turn.
        plan["request_id"] = usage_ledger.new_request_id()
        plan["usage_account"] = (self.usage_account(provider_id, connection, native_directory) if is_chat or provider_id == "mistral"
                                 else self.usage_account(provider_id))
        if calibration_factor < 1.0:
            plan.setdefault("compatibility", {})["estimate_calibration"] = round(calibration_factor, 3)
        if reminders_rewritten:
            plan.setdefault("compatibility", {})["context_reminders"] = "catalogue_remaining"
        if reasoning_dropped:
            plan.setdefault("compatibility", {})["reasoning_controls_dropped"] = reasoning_dropped
        dropped = [name for name, on in (("system", options["omit_system"]), ("tools", options["omit_tools"])) if on]
        if dropped:
            plan.setdefault("compatibility", {})["omitted_mapping_fields"] = dropped
        if auto_compact is not None:
            plan.setdefault("compatibility", {})["auto_compact"] = auto_compact
        if tool_result_trimming is not None:
            plan.setdefault("compatibility", {})["tool_result_trimming"] = tool_result_trimming
        if image_compaction is not None:
            plan.setdefault("compatibility", {})[provider_id + "_image_compaction"] = image_compaction
        if cerebras_repair is not None and cerebras_repair.get("repaired"):
            plan.setdefault("compatibility", {})["cerebras_history_repair"] = cerebras_repair
        if type(context) is int and provider_id != "gemini":
            # The budget key depends on the upstream API: Responses bodies carry
            # max_output_tokens (see openai_responses.chat_body_to_responses).
            budget_key = next((key for key in ("max_output_tokens", "max_completion_tokens", "max_tokens")
                               if key in plan["body"]),
                              "max_output_tokens" if plan.get("upstream_api") == "responses" else "max_tokens")
            allowed_output = min(plan["body"].get(budget_key, 4096), max(1, context - estimate))
            plan["body"][budget_key] = allowed_output
            if allowed_output < wanted_output:
                # Compaction could not free enough room (system/tools bound):
                # record that the response was shrunk below the request so a
                # later max_tokens truncation is not misread as a harness cap.
                plan.setdefault("compatibility", {})["output_headroom_clamped"] = {
                    "requested": wanted_output, "allowed": allowed_output}
        # The only override is an explicit in-process test-harness argument,
        # never a client request field or persisted provider setting.
        if self.upstream_url is not None and not plan.get("cli"):
            if plan["protocol"] == "anthropic":
                endpoint = "/v1/messages"
            elif plan.get("upstream_api") == "responses":
                endpoint = "/responses"
            else:
                endpoint = "/chat/completions"
            plan["url"] = self.upstream_url.rstrip("/") + endpoint
        if persistent:
            round_id = payload.get("_provider_hub_persistent_round")
            if not isinstance(round_id, str) or not openai_persistent.ROUND_ID.fullmatch(round_id):
                raise BridgeError("Persistent reasoning requires a valid Chat round.")
            owner = [route, scope, payload.get("_provider_hub_conversation")]
            if native_cli:
                plan["body"]["persistent_chat"] = json.dumps(owner)
            else:
                plan["persistent_response"] = openai_persistent.BackgroundResponse(
                    self.root, plan["body"], round_id, payload.get("_provider_hub_persistent_previous"), owner)
        return plan

    def ollama_context_for(self, connection, model):
        """The context window Ollama will serve for ``model`` right now.

        A resident runner reports its loaded ``context_length``; a cold model
        reports ``serving_context_length`` from ``/api/show``. Either is the
        window the daemon will actually keep, unlike the model maximum the
        catalogue may carry. Cloud tags are remote and keep their own spec.
        Daemon housekeeping must never fail a request: any transport problem
        falls back to the last observed value, then to the catalogue spec.
        """
        contexts = getattr(self, "ollama_contexts", None)
        if contexts is None or cloud_model(model):
            return None
        try:
            base_url = (connection or {}).get("base_url")
            if not base_url:
                return contexts.get(model)
            transport = http_transport()
            observed = running_contexts(base_url, transport=transport)
            contexts.observe(observed)
            canonical = canonical_model(model)
            if canonical in observed:
                return observed[canonical]
            serving = serving_context(base_url, model, transport=transport)
            if serving is not None:
                contexts.observe({canonical: serving})
                return serving
            return contexts.get(model)
        except (OSError, ValueError, TypeError, KeyError, http.client.HTTPException):
            return contexts.get(model)

    def release_local_model(self, plan):
        """Hand this turn's Ollama model its idle lease, and nothing else.

        Ollama re-arms its own five-minute default as each turn's upstream
        connection closes, and its Messages/Responses compatibility layers
        drop the keep_alive that would have said otherwise, so the lease is
        set here instead — after the client has its answer, after that
        connection is closed, and only for a model the daemon still holds.
        Housekeeping for an answered turn never reports a failure upward.
        """
        if not isinstance(plan, dict) or plan.get("provider_id") != "ollama":
            return
        contexts = getattr(self, "ollama_contexts", None)
        try:
            connection = self.settings["providers"]["ollama"]
            release_resident_model(connection["base_url"], split_route(plan["route"])[1],
                                   lease_seconds(connection), transport=http_transport(),
                                   observe=contexts.observe if contexts is not None else None)
        except (OSError, ValueError, TypeError, KeyError):
            pass

    def status(self):
        with self.lock:
            return {"running": True, "active": self.active, "completed": self.completed, "failed": self.failed,
                    "input_tokens": self.input_tokens, "output_tokens": self.output_tokens,
                    "estimated_input_tokens": self.estimated_input_tokens,
                    "cache_read_input_tokens": self.cache_read_input_tokens,
                    "cache_creation_input_tokens": self.cache_creation_input_tokens,
                    "total_input_tokens": self.input_tokens + self.cache_read_input_tokens + self.cache_creation_input_tokens,
                    "last_error": self.last_error, "last_model": self.last_model,
                    "credential_source": self.source, "uptime_seconds": int(time.time() - self.started), "pid": os.getpid(),
                    "build": {"version": BUILD_IDENTITY["version"], "build": BUILD_IDENTITY["build"]},
                    "catalogue_fingerprint": self.catalogue_fingerprint,
                    "codex_catalogue_digest": self.codex_catalogue_digest,
                    "vibe_catalogue_digest": self.vibe_catalogue_digest,
                    "antigravity_catalogue_digest": self.antigravity_catalogue_digest,
                    "providers": {key: dict(value) for key, value in self.provider_counts.items()}}

    def usage_account(self, provider_id, connection=None, config_dir=None):
        """The account serving a request, for the usage ledger.

        Chat passes the connection and folder it chose. Everything else uses
        the live settings: the active API-key account, or the active CLI
        folder that ``cli_account_dir`` resolves for the next turn.
        """
        if connection is None:
            connection = dict(self.credential_settings()["providers"].get(provider_id) or {})
            if usage_ledger.uses_folder_accounts(provider_id, connection.get("credential_mode")):
                config_dir = self.cli_account_dir(provider_id)
                live = getattr(self, "_cli_account_settings", None)
                live_connection = ((live[1] if live else self.settings).get("providers") or {}).get(provider_id) or {}
                connection["cli_accounts"] = live_connection.get("cli_accounts") or connection.get("cli_accounts")
        return usage_ledger.account(provider_id, connection, config_dir)

    def record(self, kind, model="", code=None, usage=None, model_unavailable=False, service_tier=None,
               credential_mode=None, surface=None, request_id=None, account=None):
        # Deliberately excludes prompts, tool arguments, response text, headers,
        # credentials, and raw upstream error bodies.
        ledger_usage = usage
        event = {"time": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "event": kind}
        if model:
            event["model"] = model
            event["provider_id"] = split_route(model)[0]
        if code is not None:
            event["status"] = code
        if usage:
            event["usage"] = usage
        if isinstance(credential_mode, str) and credential_mode in {"keychain", "environment", "vibe", "cli", "none"}:
            event["credential_mode"] = credential_mode
        if isinstance(surface, str) and surface in {"chat", "responses", "messages"}:
            event["surface"] = surface
        if service_tier in {"default", "priority"}:
            event["service_tier"] = service_tier
        if model_unavailable:
            event["model_unavailable"] = True
        estimated_input = 0
        if isinstance(usage, dict) and usage.get("provider_hub_usage_source") == "estimate":
            value = usage.get("input_tokens")
            if type(value) is int and value >= 0:
                estimated_input = value
            # Retain the tagged estimate in the activity log, but never add it
            # to provider-reported totals or imply the output was really zero.
            usage = None
        with self.lock:
            if kind == "completed":
                self.completed += 1
                self.estimated_input_tokens += estimated_input
                self.input_tokens += (usage or {}).get("input_tokens", 0)
                self.output_tokens += (usage or {}).get("output_tokens", 0)
                for key in ("cache_read_input_tokens", "cache_creation_input_tokens"):
                    value = (usage or {}).get(key)
                    if type(value) is int and value >= 0:
                        setattr(self, key, getattr(self, key) + value)
                self.last_error = ""
            elif kind == "error":
                self.failed += 1
                self.last_error = f"Request failed (HTTP {code}). See the message in the desktop client."
            elif kind == "slot_timeout":
                self.failed += 1
                self.last_error = "Gateway admission timed out waiting for a request slot."
            self.last_model = model or self.last_model
            if model:
                counters = self.provider_counts[split_route(model)[0]]
                if kind == "completed":
                    counters["completed"] += 1
                    counters["estimated_input_tokens"] += estimated_input
                    counters["input_tokens"] += (usage or {}).get("input_tokens", 0)
                    counters["output_tokens"] += (usage or {}).get("output_tokens", 0)
                    for key in ("cache_read_input_tokens", "cache_creation_input_tokens"):
                        value = (usage or {}).get(key)
                        if type(value) is int and value >= 0:
                            counters[key] += value
                    counters["total_input_tokens"] = counters["input_tokens"] + counters["cache_read_input_tokens"] + counters["cache_creation_input_tokens"]
                elif kind in {"error", "slot_timeout"}:
                    counters["failed"] += 1
            path = self.root / "activity.jsonl"
            if path.exists() and path.stat().st_size > 512000:
                path.replace(self.root / "activity.previous.jsonl")
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            with os.fdopen(fd, "a") as stream:
                stream.write(json.dumps(event) + "\n")
        if kind == "completed" and request_id and model:
            # activity.jsonl above rotates within hours; this line is permanent.
            usage_ledger.append(self.root, usage_ledger.entry(
                request_id, model, split_route(model)[0], account, ledger_usage,
                surface=surface, service_tier=service_tier))

    def upstream(self, url):
        parsed = urllib.parse.urlsplit(url)
        if parsed.scheme == "https":
            connection = http.client.HTTPSConnection(parsed.hostname, parsed.port or 443, timeout=180, context=ssl_context())
        elif parsed.scheme == "http" and ipaddress.ip_address(parsed.hostname).is_loopback:
            connection = http.client.HTTPConnection(parsed.hostname, parsed.port, timeout=10 if self.upstream_url else 180)
        else:
            raise BridgeError("Hosted provider connections require HTTPS.")
        return connection, parsed.path + ("?" + parsed.query if parsed.query else "")

    def inference_upstream(self, plan):
        """The upstream connection for a model request.

        A local Ollama daemon answers nothing until it has read the whole
        prompt, which on a deep thread with a cold cache takes minutes; see
        ollama_lifecycle.PREFILL_TIMEOUT_SECONDS. Hosted routes keep the
        ordinary read timeout. A test harness override keeps its short one.
        """
        connection, endpoint = self.upstream(plan["url"])
        if plan.get("provider_id") == "ollama" and self.upstream_url is None:
            connection.timeout = PREFILL_TIMEOUT_SECONDS
        return connection, endpoint


def error_type(status):
    return {400: "invalid_request_error", 401: "authentication_error", 403: "permission_error",
            404: "not_found_error", 413: "request_too_large", 429: "rate_limit_error", 503: "overloaded_error"}.get(status, "api_error")


#: Providers that reject a request for carrying too many images, and state
#: the ceiling in their 400 text. The number is always read from that text,
#: never assumed. MiniMax's wording is from its live rejection on 26 Sep
#: 2026: "invalid params, the num of image is larger than the limit: 200
#: (2013)". A long autonomous session (a screenshot every few steps) reaches
#: these; failing the turn stops a goal's continuation, so the gateway drops
#: the oldest images and retries instead.
IMAGE_LIMIT_ERRORS = {
    "mistral": ("Mistral", re.compile(r"\btotal number of images exceeds the maximum allowed of (\d+)\b", re.I)),
    "minimax": ("MiniMax", re.compile(r"\bnum of image is larger than the limit:\s*(\d+)\b", re.I)),
}


def image_limit_error(provider_id, detail):
    """The request image ceiling a provider's 400 text states, or None."""
    entry = IMAGE_LIMIT_ERRORS.get(provider_id)
    match = entry[1].search(detail) if entry else None
    return int(match.group(1)) if match else None



def rejection_details(payload):
    """Attributable (model, usage) for a planning rejection, else None.

    Returns the requested route verbatim when it parses; an unparseable
    route is kept in usage so the attempt is still diagnosable without
    breaking provider attribution. Anything without a model string —
    malformed bodies, missing fields — yields None: nothing to attribute.
    """
    if not isinstance(payload, dict):
        return None
    model = payload.get("model")
    if not isinstance(model, str) or not model:
        return None
    try:
        split_route(model)
    except ValueError:
        return "", {"requested": model[:120]}
    return model, None


def _client_gone(handler):
    """True when the local client disconnected (socket peek only, like the monitors)."""
    try:
        ready, _, _ = select.select([handler.connection], [], [], 0)
        return bool(ready and handler.connection.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT) == b"")
    except (OSError, ValueError):
        return True


class RequestRuntime(Runtime):
    """Pin routing per HTTP request while sharing service state and accounting.

    Runtime methods bind to this view, so planning and delayed stream cleanup
    see the same settings. Mutable counters, locks, throttles and connections
    remain owned by the serving Runtime, including while a refresh happens.
    """
    _local = frozenset({"_owner", "settings", "catalogue", "catalogue_fingerprint", "codex_catalogue_digest",
                        "vibe_catalogue_digest", "antigravity_catalogue_digest",
                        "credential_cache", "_credential_settings", "_cli_account_settings"})

    def __init__(self, owner):
        object.__setattr__(self, "_owner", owner)
        for name in self._local - {"_owner"}:
            object.__setattr__(self, name, getattr(owner, name, None))

    def __getattr__(self, name):
        return getattr(self._owner, name)

    def __setattr__(self, name, value):
        if name in self._local:
            object.__setattr__(self, name, value)
        else:
            setattr(self._owner, name, value)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "ProviderHub/" + BUILD_IDENTITY["version"]

    @property
    def runtime(self):
        if getattr(self, "_request_runtime", None) is None:
            self._request_runtime = self.server.runtime.request_snapshot()
        return self._request_runtime

    def handle_one_request(self):
        # HTTP keep-alive may carry another turn after a routing refresh.
        self._request_runtime = None
        try:
            return super().handle_one_request()
        finally:
            self._request_runtime = None

    def setup(self):
        super().setup()
        self.connection.settimeout(30)

    def log_message(self, *_):
        pass

    def json_response(self, status, body, headers=None):
        encoded = json.dumps(body, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(encoded)
        self.close_connection = True

    def error(self, status, message, headers=None, *, code=None):
        self.json_response(status, {"type": "error", "error": {"type": error_type(status), "message": message,
                            **({"code": code} if code else {})}},
                           headers=headers)

    def end_headers(self):
        # Claude Desktop's webview-originated requests (model discovery,
        # config checks) carry an Origin and must pass CORS. Every non-health
        # route still requires the local bearer token, so cross-site pages
        # gain nothing from the echoed origin.
        origin = self.headers.get("Origin")
        if origin and self.headers.get("Host", "").split(":")[0] in {"127.0.0.1", "localhost"}:
            self.send_header("Access-Control-Allow-Origin", origin)
            self.send_header("Vary", "Origin")
        super().end_headers()

    def do_OPTIONS(self):
        # Preflight for the desktop webview's cross-origin fetches. The base
        # handler would answer 501, which strands the desktop's model picker
        # mid-load; the token check in allowed() still guards real routes.
        host = self.headers.get("Host", "").split(":")[0]
        if host not in {"127.0.0.1", "localhost"}:
            self.error(403, "This gateway accepts local desktop requests only.")
            return
        self.send_response(204)
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        requested = self.headers.get("Access-Control-Request-Headers")
        self.send_header("Access-Control-Allow-Headers", requested or "authorization, content-type, x-api-key")
        self.send_header("Access-Control-Max-Age", "600")
        self.send_header("Content-Length", "0")
        self.end_headers()

    # ------------------------------------------------------------------
    # Devin agent-session endpoints. Devin is a session-based agent
    # (protocol "agent_session"), not a chat-completions provider, so these
    # routes sit beside the LLM routes instead of flowing through plan().
    # ------------------------------------------------------------------
    def _devin_key(self):
        return self.runtime.provider_key("devin")

    def _devin_org_id(self):
        connection = self.runtime.settings.get("providers", {}).get("devin", {})
        org_id = connection.get("org_id")
        if not org_id:
            raise DevinAgentError("Devin requires an organization ID. Set one in the provider connection.")
        return org_id

    def _devin_transport(self):
        # Reuse the gateway's own HTTPS outbound path so Devin session calls
        # share the same TLS context and local-only policy as model requests.
        # A test-harness upstream_url override rewrites the target exactly as
        # plan() does, without touching the real api.devin.ai default.
        override = self.runtime.upstream_url
        def transport(plan):
            method = plan.get("method", "GET")
            body = plan.get("body")
            encoded = json.dumps(body, ensure_ascii=False).encode() if body is not None else None
            url = plan["url"]
            if override is not None:
                base = override.rstrip("/")
                parsed_plan = urllib.parse.urlsplit(url)
                url = base + parsed_plan.path + ("?" + parsed_plan.query if parsed_plan.query else "")
            parsed = urllib.parse.urlsplit(url)
            if parsed.scheme == "https":
                connection = http.client.HTTPSConnection(parsed.hostname, parsed.port or 443, timeout=180, context=ssl_context())
            elif parsed.scheme == "http" and ipaddress.ip_address(parsed.hostname).is_loopback:
                connection = http.client.HTTPConnection(parsed.hostname, parsed.port, timeout=10)
            else:
                raise DevinAgentError("Devin requests require HTTPS on the official endpoint.")
            endpoint = parsed.path + ("?" + parsed.query if parsed.query else "")
            try:
                connection.request(method, endpoint, encoded, plan.get("headers", {}))
                response = connection.getresponse()
                raw = response.read(MAX_BODY + 1)
                if len(raw) > MAX_BODY:
                    raise DevinAgentError("Devin response exceeded the response limit.")
                if response.status >= 400:
                    raise DevinAgentError(f"Devin returned HTTP {response.status}: {raw[:200].decode('utf-8', 'replace')}")
                if not raw:
                    return {}
                return json.loads(raw)
            finally:
                connection.close()
        return transport

    def _read_json_body(self):
        if self.headers.get("Transfer-Encoding"):
            self.error(400, "Use a Content-Length request body.")
            return None
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= MAX_BODY:
                self.error(413, "Request body is empty or above 32 MB.")
                return None
            body = self.rfile.read(length)
            if len(body) != length:
                self.error(400, "The request body was interrupted.")
                return None
            payload = json.loads(body)
            if not isinstance(payload, dict):
                self.error(400, "The request must be a JSON object.")
                return None
            return payload
        except (ValueError, TypeError) as exc:
            self.error(400, str(exc))
            return None

    def _handle_list_agent_sessions(self):
        try:
            key = self._devin_key()
            org_id = self._devin_org_id()
            sessions, cursor = devin_list_sessions(key, org_id, transport=self._devin_transport())
        except DevinAgentError as exc:
            self.error(400, str(exc))
            return
        self.json_response(200, {"data": [session.to_dict() for session in sessions], "cursor": cursor})

    def _handle_get_agent_session(self, path):
        session_id = path[len("/v1/agents/sessions/"):].strip("/")
        if not session_id or "/" in session_id:
            self.error(404, "Unknown agent endpoint.")
            return
        try:
            key = self._devin_key()
            org_id = self._devin_org_id()
            session = devin_get_session(key, org_id, session_id, transport=self._devin_transport())
        except DevinAgentError as exc:
            self.error(400, str(exc))
            return
        self.json_response(200, session.to_dict())

    def _handle_create_agent_session(self):
        payload = self._read_json_body()
        if payload is None:
            return
        try:
            key = self._devin_key()
            org_id = self._devin_org_id()
            task = payload.get("task")
            mode = payload.get("mode", "normal")
            tags = payload.get("tags")
            metadata = payload.get("metadata")
            session = devin_create_session(key, org_id, task, mode=mode, tags=tags, metadata=metadata,
                                           transport=self._devin_transport())
        except (DevinAgentError, TypeError) as exc:
            self.error(400, str(exc))
            return
        self.json_response(200, session.to_dict())

    def _handle_agent_session_action(self, path):
        remainder = path[len("/v1/agents/sessions/"):].strip("/")
        parts = remainder.split("/") if remainder else []
        if not parts:
            self.error(404, "Unknown agent endpoint.")
            return
        session_id = parts[0]
        action = parts[1] if len(parts) > 1 else ""
        payload = {}
        content_length = self.headers.get("Content-Length")
        if self.command == "POST" and content_length and int(content_length) > 0:
            payload = self._read_json_body() or {}
        try:
            key = self._devin_key()
            org_id = self._devin_org_id()
            if action == "cancel" or action == "archive":
                session = (devin_cancel_session(key, org_id, session_id, transport=self._devin_transport())
                           if action == "cancel"
                           else devin_archive_session(key, org_id, session_id, transport=self._devin_transport()))
            elif action == "messages" or action == "tasks":
                message = (payload or {}).get("content") or (payload or {}).get("message")
                result = devin_submit_task(key, org_id, session_id, message, transport=self._devin_transport())
                self.json_response(200, result if isinstance(result, dict) else {"data": result})
                return
            else:
                self.error(404, "Unknown agent endpoint.")
                return
        except DevinAgentError as exc:
            self.error(400, str(exc))
            return
        self.json_response(200, session.to_dict())

    def _handle_refresh(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
            if not 0 < length <= 4096 or self.headers.get("Transfer-Encoding"):
                raise ValueError("Send the prepared catalogue fingerprint or digest.")
            request = json.loads(self.rfile.read(length))
            if request == {"reload": True}:
                # Save loads whatever is saved: unlike a launch, it has no
                # prepared selection to check it against.
                self.json_response(200, self.server.runtime.refresh_routes())
                return
            keys = {"catalogue_fingerprint", "codex_catalogue_digest", "vibe_catalogue_digest",
                    "antigravity_catalogue_digest"}
            if (not isinstance(request, dict) or not request or not set(request) <= keys
                    or any(not isinstance(value, str) or not value for value in request.values())):
                raise ValueError("Send the prepared catalogue fingerprint or digest.")
            status = self.server.runtime.refresh_routes(request)
        except (ValueError, BridgeError) as exc:
            self.error(400, str(exc))
            return
        self.json_response(200, status)

    def _handle_shutdown(self):
        """An explicit, authenticated stop. No client process owns this lifetime.

The hub, the Chat Host and their windows each leave the gateway running when
they exit or restart, so none of them can interrupt another's requests.
"""
        try:
            length = int(self.headers.get("Content-Length") or 0)
            request = json.loads(self.rfile.read(length) or b"{}") if 0 <= length <= 4096 else None
        except ValueError:
            request = None
        if not isinstance(request, dict) or type(request.get("ifIdle", False)) is not bool:
            self.error(400, "Send {\"ifIdle\": true|false}.")
            return
        stop = getattr(self.server, "stop_service", None)
        if stop is None:
            self.error(409, "This gateway is not serving as a stoppable service.")
            return
        with self.runtime.lock:
            # Checked and closed together: a request admitted after this point
            # is refused before any upstream call instead of being torn down.
            active = self.runtime.active
            if not (request.get("ifIdle") and active): self.runtime.stopping.set()
        if request.get("ifIdle") and active:
            self.error(409, "The gateway still has active requests.")
            return
        self.json_response(202, {"stopping": True, "pid": os.getpid(), "active": active})
        stop()

    def allowed(self, *, health=False):
        host = self.headers.get("Host", "").split(":")[0]
        if host not in {"127.0.0.1", "localhost"}:
            self.error(403, "This gateway accepts local desktop requests only.")
            return False
        if health:
            return True
        auth = self.headers.get("Authorization", "")
        token = auth[7:] if auth.startswith("Bearer ") else self.headers.get("x-api-key", "")
        if not hmac.compare_digest(token, self.runtime.token):
            self.error(401, "The local gateway credential is missing or incorrect.")
            return False
        return True

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/v1beta/models":
            return serve_gemini_models(self)
        if not self.allowed(health=path == "/_bridge/health"):
            return
        if path == "/_bridge/health":
            self.json_response(200, {"service": "mistral-bridge", "product": "Provider Hub", **BUILD_IDENTITY})
        elif path == "/_bridge/status":
            self.json_response(200, self.runtime.status())
        elif path == "/v1/models":
            self.json_response(200, model_catalog(self.runtime.settings))
        elif path == "/_bridge/codex/models":
            self.json_response(200, {"models": codex_choices(self.runtime.settings, self.runtime.catalogue)})
        elif path == "/_bridge/chat/models":
            # Everything here is read live without changing a desktop's
            # selection: accounts, display overrides, ticked routes and both
            # sources' route metadata. No desktop profile depends on Chat's
            # list, so a tick or a refresh reaches the picker's next ask.
            projected = self.runtime.chat_settings()
            live = load_settings(self.runtime.root)
            chat_specs = projected.get("_chat_source_specs")
            if chat_specs is None:
                chat_specs = chat_source_specs(live, self.runtime.root)
            settings = {**live, "_model_specs": projected["_model_specs"],
                        "_chat_source_specs": chat_specs,
                        "_vibe_chat_specs": projected.get("_vibe_chat_specs"),
                        "_ollama_runtime_contexts": self.runtime.ollama_contexts.snapshot()}
            self.json_response(200, {"models": chat_choices(settings)})
        elif path == "/v1/agents/sessions":
            return self._handle_list_agent_sessions()
        elif path.startswith("/v1/agents/sessions/"):
            return self._handle_get_agent_session(path)
        elif path == "/v1/agents/catalogue":
            modes, warnings, docs = devin_catalogue()
            self.json_response(200, {"provider_id": "devin", "modes": modes, "warnings": warnings, "documentation": docs})
        else:
            self.error(404, "Unknown gateway endpoint.")

    def do_POST(self):
        if is_gemini_request(urllib.parse.urlsplit(self.path).path):
            # Antigravity's Gemini client sends its key the way the Gemini API
            # does, so this surface reads the credential itself rather than
            # the bearer form the other surfaces use.
            return serve_gemini(self)
        if not self.allowed():
            return
        path = urllib.parse.urlsplit(self.path).path
        if path == "/_bridge/refresh":
            return self._handle_refresh()
        if path == "/_bridge/shutdown":
            return self._handle_shutdown()
        if path == "/v1/responses/compact":
            from responses_compact import handle_compact
            return handle_compact(self)
        if path == "/v1/responses":
            return handle_responses(self)
        if path == "/v1/agents/sessions":
            return self._handle_create_agent_session()
        if path.startswith("/v1/agents/sessions/"):
            return self._handle_agent_session_action(path)
        if path not in {"/v1/messages", "/v1/messages/count_tokens"}:
            self.error(404, "Unknown gateway endpoint.")
            return
        if self.headers.get("Transfer-Encoding"):
            self.error(400, "Use a Content-Length request body.")
            return
        payload = None
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0:
                self.error(400, "Request body is empty.")
                return
            if length > MAX_REQUEST_BODY:
                self.error(413, "Request body exceeds the 128 MiB transport limit; compact the conversation or reduce attachments.")
                return
            body = self.rfile.read(length)
            if len(body) != length:
                raise BridgeError("The request body was interrupted.")
            payload = json.loads(body)
            del body
            if not isinstance(payload, dict):
                raise BridgeError("The request must be a JSON object.")
            atomic_json(self.runtime.root / "last-request-shape.json", {
                "fields": sorted(payload),
                "roles": [str(m.get("role"))[:30] for m in payload.get("messages", []) if isinstance(m, dict)],
                "content_types": sorted({str(b.get("type"))[:50] for m in payload.get("messages", []) if isinstance(m, dict)
                                         and isinstance(m.get("content"), list) for b in m["content"] if isinstance(b, dict)}),
                "tool_formats": sorted({str(t.get("type", "function"))[:50] + (":schema" if "input_schema" in t else ":no-schema")
                                         for t in payload.get("tools", []) if isinstance(t, dict)})})
            settings = self.runtime.settings
            if path == "/v1/messages/count_tokens":
                self.runtime.resolve_route(payload.get("model", ""))
                # This path deliberately does not go through plan(), so a
                # count taken while Ultracode is on excludes the note plan()
                # would add - roughly seventy tokens the client is never told
                # about. Counting it here would mean a second copy of the
                # injection rule, and the client uses this only to decide when
                # to compact; the divergence is smaller than the estimate's
                # own error.
                counted = apply_mapping_options(payload, settings)
                self.json_response(200, {"input_tokens": estimated_tokens(counted)}, {"X-Mistral-Bridge-Token-Count": "estimate"})
                return
            plan = self.runtime.plan(payload)
            requested_model = payload["model"]
            cancel_persistent = payload.get("_provider_hub_persistent_cancel") is True
            names = plan.get("tool_name_map", {})
            if plan["protocol"] == "anthropic":
                # Protocol capability negotiation belongs to the Messages request.
                # Never copy local authentication or arbitrary client headers.
                for name in ("anthropic-version", "anthropic-beta"):
                    value = self.headers.get(name)
                    if value and len(value) <= 4096 and "\r" not in value and "\n" not in value:
                        if name == "anthropic-beta" and plan["headers"].get(name):
                            # Anthropic Fast needs its beta token even when
                            # Desktop also sends unrelated feature tokens.
                            value = ",".join(dict.fromkeys(
                                token.strip() for token in
                                (plan["headers"][name] + "," + value).split(",")
                                if token.strip()))
                        plan["headers"][name] = value
        except (ValueError, TypeError, KeyError, AttributeError, BridgeError) as exc:
            # Planning rejections (unknown route, context over window,
            # capability mismatch) used to be silent: the desktop retried
            # a deterministic 400 with nothing in activity.jsonl. "rejected"
            # attributes without blaming the provider — no counters move.
            details = rejection_details(payload)
            if details is not None:
                model, usage = details
                self.runtime.record("rejected", model, 400, usage)
            # The Responses relay reads this header so a gateway-side
            # rejection is never reworded as a provider error.
            # The hub's own capability rejections are the ones most likely to
            # name the effort parameter, so they are reworded on the same
            # terms as a provider's - see _mask_effort_rejection.
            self.error(400, mask_effort_rejection(str(exc)), headers={"X-Provider-Hub-Origin": "gateway"})
            return
        del payload
        queued_at = time.monotonic()
        connection = None
        response = None
        upstream_socket = None
        disconnected = threading.Event()
        write_lock = threading.RLock()
        streaming = False
        closed = threading.Event()
        monitor = None
        ping = None
        usage = {}
        service_tier = None
        slot_held = False
        active_counted = False
        try:
            def admit_slot():
                nonlocal slot_held, active_counted
                if not self.runtime.admission.acquire(plan["provider_id"], cancel=lambda: _client_gone(self),
                                                      timeout=SLOT_WAIT_TIMEOUT):
                    if _client_gone(self):
                        self.runtime.record("cancelled", plan["route"])
                    else:
                        self.runtime.record("slot_timeout", plan["route"], 429)
                        self.error(429, "Gateway admission timed out waiting for a request slot.",
                                   headers={"Retry-After": str(SLOT_RETRY_AFTER),
                                            "X-Provider-Hub-Origin": "gateway"})
                    return False
                slot_held = True
                if not active_counted:
                    with self.runtime.lock:
                        # An idle stop closes admission under this same lock.
                        stopping = self.runtime.stopping.is_set()
                        if not stopping: self.runtime.active += 1
                    if stopping:
                        self.error(503, "The gateway is stopping. Retry once it is running again.",
                                   headers={"Retry-After": "1", "X-Provider-Hub-Origin": "gateway"})
                        return False
                    active_counted = True
                return True

            def cancel_monitor():
                while not closed.wait(.25):
                    if self.runtime.stopping.is_set():
                        disconnected.set()
                    else:
                        try:
                            readable, _, _ = select.select([self.connection], [], [], 0)
                            if readable and self.connection.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT) == b"":
                                disconnected.set()
                        except (OSError, ValueError):
                            disconnected.set()
                    if disconnected.is_set():
                        try:
                            # Retry backoff leaves no live connection between attempts.
                            live = connection if connection is not None else None
                            sock = (live.sock if live is not None else None) or upstream_socket
                            if sock:
                                sock.shutdown(socket.SHUT_RDWR)
                            if live is not None:
                                live.close()
                        except OSError:
                            pass
                        return

            monitor = threading.Thread(target=cancel_monitor, daemon=True)
            monitor.start()
            if job := plan.get("persistent_response"):
                self._serve_persistent_turn(job, plan, requested_model, cancel_persistent, names, disconnected, closed, write_lock)
                return
            if plan.get("cli"):
                if plan["body"].get("persistent_chat") and cancel_persistent:
                    from codex_cli_agent import stop_persistent_round
                    stop_persistent_round(plan["body"]["persistent_chat"], plan["body"]["persistent_round"])
                    self.json_response(200, {"status": "cancel_requested"})
                    return
                if not admit_slot():
                    return
                plan["body"]["_cli_queue_ms"] = round((time.monotonic() - queued_at) * 1000, 3)
                # No upstream connection exists for a CLI route: the adapter's
                # subprocess is the transport, relayed by _serve_cli_turn. The
                # shared finally still runs (worker count, semaphore, lease).
                if self._serve_cli_turn(plan, requested_model, disconnected, closed, write_lock, usage):
                    self.runtime.calibration.observe(plan["route"], plan.get("estimate_raw"), reported_input_tokens(usage))
                    self.runtime.record("completed", plan["route"], 200, usage,
                                        credential_mode=plan.get("credential_mode"), surface=plan.get("surface"),
                                        request_id=plan.get("request_id"), account=plan.get("usage_account"))
                return
            upstream = plan.pop("body")
            stream = upstream.get("stream")
            headers = {**plan["headers"], "Accept": "text/event-stream" if stream else "application/json"}
            attempts = 0
            image_retry_used = False
            while True:
                # Serialize on the shared provider gate: a sibling's 429 parks
                # this route, so bursts pause here instead of firing requests
                # a depleted quota is certain to reject.
                if not self.runtime.throttle.wait(plan["provider_id"], cancel=lambda: _client_gone(self)):
                    self.runtime.record("cancelled", plan["route"])
                    return
                if not admit_slot():
                    return
                if self.runtime.throttle.remaining(plan["provider_id"]) > 0:
                    self.runtime.admission.release(plan["provider_id"])
                    slot_held = False
                    continue
                started_at = time.monotonic()
                connection, endpoint = self.runtime.inference_upstream(plan)
                with self.runtime.lock:
                    self.runtime.connections.add(connection)
                # Queue only the structured request. Keep it for a possible image
                # retry, but release the wire bytes as soon as request() sends them.
                connection.request("POST", endpoint, json.dumps(upstream, ensure_ascii=False).encode(), headers)
                response = connection.getresponse()
                upstream_socket = connection.sock or getattr(getattr(response.fp, "raw", None), "_sock", None)
                if response.status == 200:
                    del upstream
                    if self.runtime.throttle.note_success(plan["provider_id"], started_at=started_at):
                        self.runtime.admission.note_success(plan["provider_id"])
                    break
                raw = response.read(65536)
                try:
                    data = json.loads(raw)
                    error = data.get("error", data)
                    detail = error.get("message", data.get("detail", "")) if isinstance(error, dict) else str(error)
                    # An OpenAI-shaped envelope names the offending field in
                    # `param` rather than in the message, so the message alone
                    # says "Extra inputs are not permitted" about nothing in
                    # particular. Carry it, so the person reading the error
                    # learns which field and the rewording below can reach it.
                    param = error.get("param") if isinstance(error, dict) else None
                    if isinstance(param, str) and param and param not in str(detail):
                        detail = f"{detail} ({param})" if detail else param
                except (ValueError, AttributeError):
                    detail = ""
                detail = str(detail)
                if plan["private_key"]:
                    detail = detail.replace(plan["private_key"], "[redacted]")
                detail = detail[:700]
                if response.status == 400 and plan["provider_id"] in IMAGE_LIMIT_ERRORS and not image_retry_used:
                    image_limit = image_limit_error(plan["provider_id"], detail)
                    if image_limit is not None:
                        messages, image_compaction = limit_image_history(
                            upstream.get("messages"), image_limit, IMAGE_LIMIT_ERRORS[plan["provider_id"]][0])
                        if image_compaction["removed"]:
                            # The rejected request produced no turn. Retry it
                            # before sending a response to the desktop client.
                            image_retry_used = True
                            with self.runtime.lock:
                                limit_key = (plan["provider_id"], plan["upstream_model"])
                                previous = self.runtime.image_limits.get(limit_key)
                                if previous is None or image_limit < previous:
                                    self.runtime.image_limits[limit_key] = image_limit
                            upstream["messages"] = messages
                            del messages
                            self.runtime.record("image_compacted", plan["route"], 400, image_compaction)
                            response.close()
                            connection.close()
                            with self.runtime.lock:
                                self.runtime.connections.discard(connection)
                            connection = response = upstream_socket = None
                            self.runtime.admission.release(plan["provider_id"])
                            slot_held = False
                            continue
                retry_after = parse_retry_after(response.getheader("Retry-After")) if response.status in RETRYABLE_STATUSES else None
                if (response.status in RETRYABLE_STATUSES
                        and attempts + 1 < MAX_UPSTREAM_ATTEMPTS
                        and (retry_after is None or retry_after <= THROTTLE_CAP)):
                    # Transient provider pressure: absorb it in-bridge with
                    # backoff instead of burning one of the client's retries.
                    # Absorbed attempts are logged, never counted as failures.
                    attempts += 1
                    self.runtime.throttle.note_limit(plan["provider_id"], retry_after, attempts - 1)
                    self.runtime.admission.note_limit(plan["provider_id"])
                    self.runtime.record("throttled", plan["route"], response.status)
                    response.close()
                    connection.close()
                    with self.runtime.lock:
                        self.runtime.connections.discard(connection)
                    connection = None
                    response = None
                    upstream_socket = None
                    self.runtime.admission.release(plan["provider_id"])
                    slot_held = False
                    continue
                if response.status in RETRYABLE_STATUSES:
                    self.runtime.throttle.note_limit(plan["provider_id"], retry_after, attempts)
                    self.runtime.admission.note_limit(plan["provider_id"])
                relayed = mask_effort_rejection(detail) if response.status == 400 else detail
                message = f"{plan['provider_name']} returned HTTP {response.status}" + (": " + relayed if relayed else ".")
                unavailable = response.status in {400, 404, 410} and any(term in detail.lower() for term in ("invalid model", "model not found", "model has been deprecated", "model is no longer"))
                self.runtime.record("error", plan["route"], response.status, model_unavailable=unavailable)
                terminal_headers = None
                if response.status in RETRYABLE_STATUSES:
                    hint = retry_after if retry_after is not None else SLOT_RETRY_AFTER
                    terminal_headers = {"Retry-After": str(max(1, int(hint)))}
                self.error(response.status if response.status in {400, 401, 402, 403, 404, 413, 429, 500, 502, 503, 504} else 502, message,
                           headers=terminal_headers)
                return
            if not stream:
                raw = response.read(MAX_BODY + 1)
                if len(raw) > MAX_BODY:
                    raise BridgeError("The provider response exceeded the response limit.")
                decoded = json.loads(raw)
                del raw
                if plan["provider_id"] == "grok" and decoded.get("service_tier") in {"default", "priority"}:
                    service_tier = decoded["service_tier"]
                if plan["provider_id"] == "gemini":
                    result = translate_gemini_response(decoded, requested_model, names, plan["upstream_model"],
                                                       plan["replay_scope"], self.runtime.replay_key, model_spec=plan["model_spec"])
                else:
                    if plan.get("upstream_api") == "responses":
                        try:
                            decoded = responses_to_chat(decoded)
                        except ResponsesTranslationError as exc:
                            raise BridgeError(str(exc)) from exc
                    result = (translate_response(decoded, requested_model, names) if plan["protocol"] == "chat_completions"
                              else normalize_native_message(decoded))
                if not isinstance(result, dict) or result.get("type") != "message" or not isinstance(result.get("content"), list):
                    # Record the reply's shape (never its content) so a
                    # failing desktop probe can be explained after the fact.
                    shape = response_shape(decoded)
                    atomic_json(self.runtime.root / "last-upstream-shape.json", {"route": plan["route"], **shape})
                    raise BridgeError("The provider returned an invalid Messages response "
                                      f"(keys: {', '.join(shape.get('keys', [])) or 'none'}; type: {shape.get('type')}).")
                if plan["protocol"] == "anthropic":
                    result["model"] = requested_model
                if plan["provider_id"] == "cerebras":
                    reasoning = decoded.get("choices", [{}])[0].get("message", {}).get("reasoning")
                    if plan["replay_required"] and any(block.get("type") == "tool_use" for block in result["content"]) and not reasoning:
                        raise BridgeError("Cerebras returned tool calls without the reasoning required to continue this model.")
                    thinking = sign_thinking(reasoning, result["content"], plan["upstream_model"], plan["replay_scope"], self.runtime.replay_key)
                    if thinking is not None:
                        result["content"].insert(0, thinking)
                usage = result.get("usage", {})
                self.json_response(200, result)
            else:
                display_reasoning = plan.get("surface") == "chat"
                display_activity = (display_reasoning and plan["protocol"] == "chat_completions"
                                    and uses_provider_activity(plan["route"]))
                responses_stream = ResponsesStreamToChat() if plan.get("upstream_api") == "responses" else None
                if plan["provider_id"] == "gemini":
                    translator = GeminiStreamAdapter(requested_model, names, plan["upstream_model"], plan["replay_scope"],
                                                     self.runtime.replay_key, model_spec=plan["model_spec"],
                                                     display_reasoning=display_reasoning)
                elif plan["provider_id"] == "cerebras":
                    translator = CerebrasStreamAdapter(requested_model, names, plan["upstream_model"], plan["replay_scope"], self.runtime.replay_key,
                                                       require_tool_reasoning=plan["replay_required"], display_reasoning=display_reasoning)
                else:
                    translator = (StreamTranslator(requested_model, names,
                                                   display_reasoning=display_reasoning and not display_activity)
                                  if plan["protocol"] == "chat_completions" else None)
                native_reasoning = display_reasoning and plan["provider_id"] != "claude"
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Transfer-Encoding", "chunked")
                self.send_header("Connection", "close")
                self.end_headers()
                streaming = True

                def write_chunk(data):
                    if disconnected.is_set():
                        raise BrokenPipeError()
                    with write_lock:
                        self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                        self.wfile.flush()

                def emit(event):
                    write_chunk(("event: " + event["type"] + "\ndata: " + json.dumps(event, ensure_ascii=False) + "\n\n").encode())

                def ping_loop():
                    while not closed.wait(10):
                        try:
                            emit({"type": "ping"})
                        except (OSError, ValueError):
                            disconnected.set()
                            return

                ping = threading.Thread(target=ping_loop, daemon=True)
                ping.start()
                if translator:
                    for event in translator.start():
                        emit(event)
                event_lines = []
                event_size = 0
                done = False
                while not disconnected.is_set():
                    line = response.readline(MAX_BODY + 1)
                    if not line:
                        break
                    event_size += len(line)
                    if event_size > MAX_BODY:
                        raise BridgeError("The provider sent an oversized stream event.")
                    if line in (b"\n", b"\r\n"):
                        data = b"\n".join(event_lines)
                        event_lines.clear()
                        event_size = 0
                        if data == b"[DONE]":
                            done = translator is not None
                            break
                        if data:
                            chunk = json.loads(data)
                            if plan["provider_id"] == "grok" and chunk.get("service_tier") in {"default", "priority"}:
                                service_tier = chunk["service_tier"]
                            if chunk.get("error") or chunk.get("type") == "error":
                                raise BridgeError("The provider reported an error during generation.")
                            if translator:
                                if responses_stream is not None:
                                    try:
                                        chat_chunks = responses_stream.feed(chunk)
                                    except ResponsesTranslationError as exc:
                                        raise BridgeError(str(exc)) from exc
                                else:
                                    chat_chunks = [chunk]
                                for part in chat_chunks:
                                    if display_activity:
                                        for event in completion_activity_events(part):
                                            emit(event)
                                    for event in translator.feed(part):
                                        emit(event)
                                if responses_stream is not None and responses_stream.done:
                                    done = True
                                    break
                            else:
                                kind = chunk.get("type")
                                if kind not in {"message_start", "content_block_start", "content_block_delta", "content_block_stop", "message_delta", "message_stop", "ping"}:
                                    raise BridgeError("The provider sent an unsupported Messages event.")
                                if kind == "message_start":
                                    chunk["message"]["model"] = requested_model
                                    usage.update(chunk.get("message", {}).get("usage", {}))
                                elif kind == "message_delta":
                                    usage.update(chunk.get("usage", {}))
                                elif kind == "content_block_start":
                                    # Only the gateway assigns the local visibility marker.
                                    chunk.pop("provider_hub_reasoning_summary", None)
                                    if native_reasoning and (chunk.get("content_block") or {}).get("type") == "thinking":
                                        chunk["provider_hub_reasoning_summary"] = True
                                emit(chunk)
                                if kind == "message_stop":
                                    done = True
                                    break
                    elif line.startswith(b"data:"):
                        event_lines.append(line[5:].strip())
                if disconnected.is_set():
                    raise BrokenPipeError()
                if not done:
                    raise BridgeError("The provider stream ended unexpectedly. Please retry.")
                if translator:
                    for event in translator.end():
                        emit(event)
                    usage = translator.usage
                closed.set()
                with write_lock:
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                self.close_connection = True
            self.runtime.calibration.observe(plan["route"], plan.get("estimate_raw"), reported_input_tokens(usage))
            self.runtime.record("completed", plan["route"], 200, usage, service_tier=service_tier,
                                credential_mode=plan.get("credential_mode"), surface=plan.get("surface"),
                                request_id=plan.get("request_id"), account=plan.get("usage_account"))
        except (BrokenPipeError, ConnectionResetError):
            self.runtime.record("cancelled", plan["route"])
        except Exception as exc:
            if disconnected.is_set():
                self.runtime.record("cancelled", plan["route"])
            else:
                message = str(exc) if isinstance(exc, (BridgeError, CerebrasReplayError, GeminiError)) else "The provider connection failed. Check your connection and try again."
                if plan["private_key"]:
                    message = message.replace(plan["private_key"], "[redacted]")
                self.runtime.record("error", plan["route"], 502)
                try:
                    if streaming:
                        code = getattr(exc, "code", None)
                        emit({"type": "error", "error": {"type": "api_error", "message": message,
                                                         **({"code": code} if isinstance(code, str) else {})}})
                        closed.set()
                        with write_lock:
                            self.wfile.write(b"0\r\n\r\n")
                    else:
                        self.error(502, message)
                except OSError:
                    pass
        finally:
            closed.set()
            if response:
                response.close()
            if connection:
                connection.close()
            with self.runtime.lock:
                self.runtime.connections.discard(connection)
                if active_counted:
                    self.runtime.active -= 1
            if slot_held:
                self.runtime.admission.release(plan["provider_id"])
            self.close_connection = True
            self.runtime.release_local_model(plan)

    def _serve_persistent_turn(self, job, plan, requested_model, cancel_persistent, names, disconnected, closed, write_lock):
        """Keep the Chat stream open while each background leg is polled."""
        def request(method, suffix, body=None):
            # The lifetime is measured upstream. Each local HTTP exchange is short.
            connection, endpoint = self.runtime.upstream(plan["url"] + suffix)
            connection.timeout = 30
            try:
                encoded = json.dumps(body, ensure_ascii=False).encode() if body is not None else None
                connection.request(method, endpoint, encoded, plan["headers"])
                del encoded
                response = connection.getresponse()
                raw = response.read(MAX_BODY + 1)
                if len(raw) > MAX_BODY:
                    raise BridgeError("The Persistent response exceeded the gateway response limit.")
                if method == "GET" and response.status in RETRYABLE_STATUSES:
                    raise openai_persistent.RetryablePollError(f"OpenAI returned HTTP {response.status} while polling. Retry reconnects to the saved response.")
                decoded = json.loads(raw)
                if not isinstance(decoded, dict):
                    raise BridgeError("OpenAI returned an invalid Persistent response.")
                if response.status != 200:
                    error = decoded.get("error") or {}
                    detail = str(error.get("message", "") if isinstance(error, dict) else error)[:600]
                    raise BridgeError(f"OpenAI returned HTTP {response.status}. {detail}")
                return decoded
            except (OSError, http.client.HTTPException) as exc:
                if method == "GET":
                    raise openai_persistent.RetryablePollError("The OpenAI connection dropped while polling. Retry reconnects to the saved response.") from exc
                raise
            finally:
                connection.close()

        if cancel_persistent:
            job.cancel(request)
            self.json_response(200, {"status": "cancel_requested"})
            return

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()

        def emit(event):
            if disconnected.is_set():
                raise BrokenPipeError()
            data = ("data: " + json.dumps(event, ensure_ascii=False) + "\n\n").encode()
            with write_lock:
                if closed.is_set():
                    return
                self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                self.wfile.flush()

        def keepalive():
            while not closed.wait(10):
                try:
                    emit({"type": "ping"})
                except OSError:
                    disconnected.set()
                    return

        with self.runtime.lock:
            self.runtime.active += 1
        threading.Thread(target=keepalive, daemon=True).start()
        try:
            emit({"type": "provider_hub_status", "text": "Astra is running in Persistent mode with up to 24 hours. Stop cancels the active response."})
            response = job.run(request, emit, disconnected)
            if any(item.get("type") == "function_call" and item.get("name") not in names for item in response.get("output") or []):
                raise BridgeError("OpenAI returned an unoffered tool. No action was executed.")
            translated = responses_to_chat(response)
            result = translate_response(translated, requested_model, names, parse_predicted=False)
            for summary in translated["choices"][0]["message"].get("reasoning_details", []):
                emit({"type": "provider_hub_reasoning_delta", "text": summary["summary"]})
            emit({"type": "message_start", "message": {**result, "content": [], "stop_reason": None}})
            for index, block in enumerate(result["content"]):
                if block["type"] == "text":
                    initial = {"type": "text", "text": ""}
                    delta_type, field, value = "text_delta", "text", block["text"]
                else:
                    initial = {**block, "input": {}}
                    delta_type, field, value = "input_json_delta", "partial_json", json.dumps(block["input"], ensure_ascii=False)
                emit({"type": "content_block_start", "index": index, "content_block": initial})
                for offset in range(0, len(value), 16384):
                    emit({"type": "content_block_delta", "index": index,
                          "delta": {"type": delta_type, field: value[offset:offset + 16384]}})
                emit({"type": "content_block_stop", "index": index})
            usage = result["usage"]
            emit({"type": "message_delta", "delta": {"stop_reason": result["stop_reason"]}, "usage": usage})
            job.record_usage(lambda: self.runtime.record(
                "completed", plan["route"], 200, usage, service_tier=response.get("service_tier"),
                credential_mode=plan["credential_mode"], surface=plan["surface"],
                request_id=job.round_id, account=plan["usage_account"]))
            emit({"type": "message_stop"})
        except BrokenPipeError:
            pass  # A stopped client can reconnect using the saved OpenAI ID.
        except (BridgeError, OSError, ValueError, TypeError, AttributeError, http.client.HTTPException) as exc:
            if not disconnected.is_set():
                detail = str(exc).replace(plan["private_key"], "[redacted]") if plan["private_key"] else str(exc)
                emit({"type": "error", "error": {"type": "api_error", "message": detail}})
        finally:
            closed.set()
            with self.runtime.lock:
                self.runtime.active -= 1
            if not disconnected.is_set():
                with write_lock:
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()

    def _serve_cli_turn(self, plan, requested_model, disconnected, closed, write_lock, usage):
        """Serve one CLI-backed turn: stream Anthropic SSE or return one JSON message.

        Never raises for the adapter's own failure modes: run_turn degrades
        them to error events, translated here into the same client-visible
        shapes the HTTP upstream path would have produced. A client disconnect
        still propagates as BrokenPipeError so the turn records as cancelled,
        and the generator is always closed, which is what kills the child CLI.
        """
        route = plan["route"]
        request = plan.pop("body")
        request["_cli_cancel"] = disconnected.is_set
        stream = bool(request.get("stream"))
        try:
            events = cli_routes.run_turn(plan["provider_id"], request,
                                         parse_tool_calls=bool(plan.get("cli_tool_calls")))
        except Exception as exc:
            self.runtime.record("error", route, 502)
            self.error(502, f"{plan['provider_name']} CLI route could not start: {exc}")
            return False

        collected = []
        streaming = False

        def write_chunk(data):
            if disconnected.is_set():
                raise BrokenPipeError()
            with write_lock:
                self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                self.wfile.flush()

        def emit(event):
            with write_lock:
                if disconnected.is_set():
                    raise BrokenPipeError()
                if closed.is_set():
                    return
                if streaming:
                    write_chunk(("event: " + event["type"] + "\ndata: " + json.dumps(event, ensure_ascii=False) + "\n\n").encode())
                else:
                    collected.append(event)

        def begin_stream():
            nonlocal streaming
            with write_lock:
                if streaming or not stream or closed.is_set():
                    return
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Transfer-Encoding", "chunked")
                self.send_header("Connection", "close")
                self.end_headers()
                streaming = True

        def ping_loop():
            interval = CLI_KEEPALIVE_INTERVAL
            while not closed.wait(interval):
                interval = CLI_KEEPALIVE_REPEAT
                try:
                    with write_lock:
                        begin_stream()
                        emit({"type": "ping"})
                except (OSError, ValueError):
                    disconnected.set()
                    return

        def finish_stream():
            with write_lock:
                closed.set()
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            self.close_connection = True

        try:
            if stream:
                # Slow startup/context loading can be silent for minutes.
                # Commit to SSE after a short grace period even before the
                # first model event; immediate failures still use HTTP errors.
                threading.Thread(target=ping_loop, daemon=True).start()
                def committing_emit(event):
                    begin_stream()
                    emit(event)
                result = cli_routes.relay_cli_turn(events, committing_emit, model=requested_model,
                                                   input_tokens=plan.get("estimate_raw") or 0)
            else:
                result = cli_routes.relay_cli_turn(events, emit, model=requested_model,
                                                   input_tokens=plan.get("estimate_raw") or 0)
        except (BrokenPipeError, ConnectionResetError):
            raise
        except Exception as exc:
            result = {"error": str(exc), "started": streaming, "stop_reason": None,
                    "usage": {"input_tokens": 0, "output_tokens": 0}}
        finally:
            close_events = getattr(events, "close", None)
            if callable(close_events):
                try:
                    close_events()
                except Exception:
                    pass
        if disconnected.is_set():
            raise BrokenPipeError()
        usage.update(result.get("usage") or {})
        if result.get("error"):
            message = f"{plan['provider_name']} CLI route failed: {result['error']}"
            status = 400 if result.get("http_status") == 400 else 502
            self.runtime.record("error", route, status)
            # Serialize with the first idle ping so headers cannot be sent
            # twice when a fast failure arrives at the grace-period boundary.
            with write_lock:
                if streaming:
                    try:
                        emit({"type": "error", "error": {
                            "type": "invalid_request_error" if status == 400 else "api_error", "message": message,
                            **({"code": result["error_code"]} if result.get("error_code") else {})}})
                        finish_stream()
                    except OSError:
                        pass
                else:
                    closed.set()
                    self.error(status, message, code=result.get("error_code"))
            return False
        if stream:
            finish_stream()
            return True
        content = []
        current = None
        image_calls = {}
        for event in collected:
            kind = event.get("type")
            if kind == "provider_hub_image_generation":
                source = event.get("id")
                if source not in image_calls:
                    image_calls[source] = {"type": "server_tool_use", "id": source,
                                           "name": "image_generation", "input": {}}
                    content.append(image_calls[source])
                image_calls[source]["input"] = {key: event.get(key) for key in
                                                ("status", "result", "revised_prompt")}
            elif kind == "content_block_start":
                current = dict(event["content_block"])
                if current.get("type") in {"tool_use", "server_tool_use"}:
                    current["_partial"] = ""
            elif kind == "content_block_delta" and current is not None:
                delta = event.get("delta", {})
                if delta.get("type") == "text_delta":
                    current["text"] = current.get("text", "") + delta.get("text", "")
                elif delta.get("type") == "thinking_delta":
                    current["thinking"] = current.get("thinking", "") + delta.get("thinking", "")
                elif delta.get("type") == "input_json_delta":
                    current["_partial"] = current.get("_partial", "") + delta.get("partial_json", "")
            elif kind == "content_block_stop" and current is not None:
                if current.get("type") in {"tool_use", "server_tool_use"}:
                    try:
                        current["input"] = json.loads(current.get("_partial") or "{}")
                    except ValueError:
                        current["input"] = {}
                current = {key: value for key, value in current.items() if not key.startswith("_")}
                content.append(current)
                current = None
        if current is not None:
            if current.get("type") in {"tool_use", "server_tool_use"}:
                try:
                    current["input"] = json.loads(current.get("_partial") or "{}")
                except ValueError:
                    current["input"] = {}
            current = {key: value for key, value in current.items() if not key.startswith("_")}
            content.append(current)
        message_start = next((event["message"] for event in collected if event.get("type") == "message_start"), {})
        self.json_response(200, {
            "id": message_start.get("id", "msg_cli"),
            "type": "message",
            "role": "assistant",
            "model": requested_model,
            "content": content,
            "stop_reason": result.get("stop_reason") or "end_turn",
            "stop_sequence": None,
            "usage": result.get("usage") or {"input_tokens": 0, "output_tokens": 0},
        })
        return True


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, runtime, port=None):
        self.runtime = runtime
        super().__init__(("127.0.0.1", runtime.settings["port"] if port is None else port), Handler)

    def handle_error(self, *_):
        # Base class prints request tracebacks. Keep request content private.
        pass


def serve(root, parent_pipe=False, detach=False):
    if detach:
        # A service, not a child: it outlives whichever process started it.
        try: os.setsid()
        except OSError: pass
    private_directory(root)
    lock = open(root / "gateway.lock", "a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError as exc:
        raise BridgeError("This provider gateway is already running.") from exc
    runtime = Runtime(root)
    try:
        server = Server(runtime)
    except OSError as exc:
        raise BridgeError(f"Port {runtime.settings['port']} is in use. Choose another port in Providers settings.") from exc

    def stop(*_):
        runtime.stopping.set()
        threading.Thread(target=server.shutdown, daemon=True).start()

    server.stop_service = stop
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    if detach:
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
    if parent_pipe:
        def parent_watch():
            sys.stdin.buffer.read()
            stop()
        threading.Thread(target=parent_watch, daemon=True).start()
    print(json.dumps({"ready": True, "port": server.server_address[1], "credential_source": runtime.source}), flush=True)
    if detach:
        # Readiness is the only output a launcher reads; it may close the pipe.
        devnull = os.open(os.devnull, os.O_WRONLY)
        os.dup2(devnull, 1); os.dup2(devnull, 2); os.close(devnull)
        # Preload lazy handler modules off the critical startup path so a
        # replaced bundle cannot mix new code into a running detached gateway.
        def preload_gateway():
            import importlib
            for name in ("responses_compact", "vibe_accent", "antigravity_accent", "agy_accounts"):
                if runtime.stopping.is_set(): break
                try: importlib.import_module(name)
                except ImportError: pass
        threading.Thread(target=preload_gateway, daemon=True, name="gateway-preload").start()
    server.serve_forever(poll_interval=.2)
    runtime.stopping.set()
    with runtime.lock:
        connections = list(runtime.connections)
    for connection in connections:
        try:
            if connection.sock:
                connection.sock.shutdown(socket.SHUT_RDWR)
            connection.close()
        except OSError:
            pass
    server.server_close()
    lock.close()


def catalogue_command_result(settings, root, lifecycle):
    inventory = cached_catalogue(settings, root)
    return {
        "models": inventory.get("models", []),
        "friendly_names": model_labels(settings, inventory.get("models", [])),
        "catalog_summary": {key: value for key, value in inventory.items()
                            if key not in CATALOGUE_DETAIL_KEYS},
        "provider_definitions": provider_presentations(settings),
        "codex_models": codex_choices(settings, inventory),
        "vibe_models": vibe_choices(settings, inventory),
        "catalogue_lifecycle": lifecycle,
        "catalogue_fingerprint": lifecycle.get("catalogue_fingerprint"),
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["inspect", "validate", "save", "save-key-metadata", "save-key-accounts", "discover", "refresh-all", "refresh-stale", "prepare-launch", "activate", "restore", "serve", "codex-status", "codex-projects", "codex-prepare", "codex-activate", "codex-restore", "codex-accent", "vibe-accent", "antigravity-accent", "vibe-status", "vibe-prepare", "vibe-activate", "vibe-restore", "antigravity-status", "antigravity-prepare", "antigravity-activate", "antigravity-register", "antigravity-restore", "cli-accounts", "prepare-vibe-account", "prepare-antigravity-account", "key-accounts", "plan-limits"])
    parser.add_argument("--provider", choices=list(PROVIDERS), default="mistral")
    parser.add_argument("--parent-pipe", action="store_true")
    parser.add_argument("--detach", action="store_true", help="serve: run as a detached service, stopped only on request")
    parser.add_argument("--app", help="App bundle to launch for codex-accent, vibe-accent or antigravity-accent")
    parser.add_argument("--no-accent", action="store_true", help="Disable Antigravity provider accents")
    args = parser.parse_args()
    root = state_root()
    bootstrap_metadata(root)
    if args.command == "serve":
        serve(root, args.parent_pipe, args.detach)
        return
    if args.command == "codex-accent":
        # Long-lived: launches the desktop app with a DevTools pipe, tints
        # its power slider per model, and exits when the app does. Events are
        # JSON lines on stdout; the exit status is the app's.
        if not args.app:
            raise BridgeError("codex-accent needs --app <bundle path>.")
        settings = load_settings(root)
        private_directory(root)
        sys.exit(codex_accent_bridge(args.app, settings, cached_catalogue(settings, root), log_path=root / "codex-accent.log",
                                     state_root=root))
    if args.command == "vibe-accent":
        # Long-lived like codex-accent: launches Vibe with a DevTools pipe,
        # paints provider accents and logos in its picker and tool steps,
        # and exits when Vibe does. Imported here so other commands never
        # pay for it.
        if not args.app:
            raise BridgeError("vibe-accent needs --app <bundle path>.")
        from vibe_accent import bridge_command as vibe_accent_bridge
        settings = load_settings(root)
        private_directory(root)
        sys.exit(vibe_accent_bridge(args.app, settings, cached_catalogue(settings, root), log_path=root / "vibe-accent.log",
                                    state_root=root))
    if args.command == "antigravity-accent":
        # Long-lived like vibe-accent: launches Antigravity with a DevTools
        # pipe and its gateway environment, paints provider logos and
        # accents in its picker, pill and tool groups, and exits with it.
        if not args.app:
            raise BridgeError("antigravity-accent needs --app <bundle path>.")
        from antigravity_accent import bridge_command as antigravity_accent_bridge
        settings = load_settings(root)
        private_directory(root)
        planned, _ = apply_plan(settings, cached_catalogue(settings, root), root)
        planned, inventory = attach_model_specs(planned, root)
        sys.exit(antigravity_accent_bridge(args.app, planned, inventory, accent=not args.no_accent,
                                           log_path=root / "antigravity-accent.log", state_root=root))
    if args.command == "inspect":
        from concurrent.futures import ThreadPoolExecutor
        with ThreadPoolExecutor(max_workers=3) as pool:
            codex_future = pool.submit(CodexProfile(root).status)
            antigravity_future = pool.submit(AntigravityProfile(root).status)
            result = inspect_state(root)
            result.update(codex_future.result())
            result.update(antigravity_future.result())
        result["codex_models"] = codex_choices(result["settings"], {"models": result["catalog"]})
    elif args.command == "codex-status":
        settings = load_settings(root)
        result = {**CodexProfile(root).status(), "codex_models": codex_choices(settings, cached_catalogue(settings, root))}
    elif args.command == "codex-projects":
        # Desktop projects rooted at "/" lock their chats after one message
        # (codex_projects). Advice only; kept out of codex-status, which the
        # inspect path also runs.
        result = {"codex_disk_root_projects": disk_root_projects()}
    elif args.command == "codex-prepare":
        settings = load_settings(root)
        # Freshness-scoped preparation only: an unconditional refresh-all here
        # would drift the catalogue digest away from a gateway already running
        # for the other desktop harness.
        lifecycle = require_launchable(prepare_launch(codex_launch_settings(settings), root))
        inventory = cached_catalogue(settings, root)
        # Routes no provider advertises and routes of a provider that could
        # not be prepared are left out of this launch and reported, as long
        # as something usable remains. The saved selection is untouched.
        _, blocked = usable_providers(lifecycle)
        settings, omissions = effective_launch_settings(settings, inventory, blocked=blocked)
        shortfall = servable_shortfall(settings, inventory, blocked=blocked, surface="codex")
        if shortfall or not settings.get("codex_model"):
            raise BridgeError("No selected model is available for Codex right now"
                              + (": " + ", ".join(shortfall) if shortfall else "")
                              + ". Refresh its provider or choose another listed model.")
        write_plan(root, "codex", lifecycle, omissions, lifecycle.get("checked_at", ""))
        qualification = qualify_runtime(settings, inventory)
        prepared = {"catalogue_digest": catalogue_digest(settings, inventory), "model": settings["codex_model"],
                    "runtime_signature": qualification["runtime_signature"]}
        atomic_json(root / "codex-prepared.json", prepared)
        result = {**catalogue_command_result(settings, root, lifecycle), **prepared,
                  "launch_omissions": omissions, "codex_disk_root_projects": disk_root_projects()}
    elif args.command == "codex-activate":
        settings = load_settings(root)
        inventory = cached_catalogue(settings, root)
        settings, _ = apply_plan(settings, inventory, root)
        require_prepared(validate_prepared_launch(codex_launch_settings(settings), root))
        expected = catalogue_digest(settings, inventory)
        prepared = read_json(root / "codex-prepared.json")
        if prepared != {"catalogue_digest": expected, "model": settings["codex_model"], "runtime_signature": runtime_signature()}:
            raise BridgeError("Prepare the Codex model catalogue again before switching.")
        request = urllib.request.Request(f"http://127.0.0.1:{settings['port']}/_bridge/status", headers={"Authorization": "Bearer " + gateway_token(root)})
        try:
            with urllib.request.urlopen(request, timeout=3) as response:
                status = json.load(response)
            if not status.get("running") or status.get("codex_catalogue_digest") != expected:
                raise ValueError()
        except Exception as exc:
            raise BridgeError("Start the gateway with the prepared Codex catalogue before switching.") from exc
        result = CodexProfile(root).activate(settings, inventory)
    elif args.command == "codex-restore":
        result = CodexProfile(root).restore()
    elif args.command == "vibe-status":
        settings = load_settings(root)
        result = {**VibeProfile(root).status(),
                  "vibe_models": vibe_choices(settings, cached_catalogue(settings, root))}
    elif args.command == "vibe-prepare":
        settings = load_settings(root)
        # Freshness-scoped preparation only, like the Codex surface: an
        # unconditional refresh-all here would drift the catalogue digest
        # away from a gateway already running for another harness.
        lifecycle = require_launchable(prepare_launch(vibe_launch_settings(settings), root))
        inventory = cached_catalogue(settings, root)
        _, blocked = usable_providers(lifecycle)
        settings, omissions = effective_launch_settings(settings, inventory, blocked=blocked)
        shortfall = servable_shortfall(settings, inventory, blocked=blocked, surface="vibe")
        if shortfall or not settings.get("vibe_model"):
            raise BridgeError("No selected model is available for Vibe right now"
                              + (": " + ", ".join(shortfall) if shortfall else "")
                              + ". Refresh its provider or choose another listed model.")
        write_plan(root, "vibe", lifecycle, omissions, lifecycle.get("checked_at", ""))
        prepared = {"catalogue_digest": vibe_catalogue_digest(settings, inventory),
                    "model": settings["vibe_model"]}
        atomic_json(root / "vibe-prepared.json", prepared)
        result = {**catalogue_command_result(settings, root, lifecycle), **prepared,
                  "launch_omissions": omissions}
    elif args.command == "vibe-activate":
        settings = load_settings(root)
        inventory = cached_catalogue(settings, root)
        settings, _ = apply_plan(settings, inventory, root)
        require_prepared(validate_prepared_launch(vibe_launch_settings(settings), root))
        expected = vibe_catalogue_digest(settings, inventory)
        prepared = read_json(root / "vibe-prepared.json")
        if prepared != {"catalogue_digest": expected, "model": settings["vibe_model"]}:
            raise BridgeError("Prepare the Vibe model catalogue again before switching.")
        request = urllib.request.Request(f"http://127.0.0.1:{settings['port']}/_bridge/status", headers={"Authorization": "Bearer " + gateway_token(root)})
        try:
            with urllib.request.urlopen(request, timeout=3) as response:
                status = json.load(response)
            if not status.get("running") or status.get("vibe_catalogue_digest") != expected:
                raise ValueError()
        except Exception as exc:
            raise BridgeError("Start the gateway with the prepared Vibe catalogue before switching.") from exc
        result = VibeProfile(root).activate(settings, inventory)
    elif args.command == "vibe-restore":
        result = VibeProfile(root).restore()
    elif args.command == "antigravity-status":
        settings = load_settings(root)
        result = {**AntigravityProfile(root).status(),
                  "antigravity_models": antigravity_choices(settings, cached_catalogue(settings, root))}
    elif args.command == "antigravity-prepare":
        settings = load_settings(root)
        # Freshness-scoped preparation only, like the Codex and Vibe surfaces:
        # an unconditional refresh-all here would drift the catalogue digest
        # away from a gateway already running for another harness.
        inventory = cached_catalogue(settings, root)
        lifecycle = require_launchable(prepare_launch(antigravity_launch_settings(settings, inventory), root))
        inventory = cached_catalogue(settings, root)
        _, blocked = usable_providers(lifecycle)
        settings, omissions = effective_launch_settings(settings, inventory, blocked=blocked)
        shortfall = servable_shortfall(settings, inventory, blocked=blocked, surface="antigravity")
        if shortfall or not settings.get("antigravity_model"):
            raise BridgeError("No selected model is available for Antigravity right now"
                              + (": " + ", ".join(shortfall) if shortfall else "")
                              + ". Refresh its provider or choose another listed model.")
        write_plan(root, "antigravity", lifecycle, omissions, lifecycle.get("checked_at", ""))
        prepared = {"catalogue_digest": antigravity_catalogue_digest(settings, inventory),
                    "model": settings["antigravity_model"]}
        atomic_json(root / "antigravity-prepared.json", prepared)
        result = {**catalogue_command_result(settings, root, lifecycle), **prepared,
                  "launch_omissions": omissions}
    elif args.command == "antigravity-activate":
        settings = load_settings(root)
        inventory = cached_catalogue(settings, root)
        settings, _ = apply_plan(settings, inventory, root)
        require_prepared(validate_prepared_launch(antigravity_launch_settings(settings, inventory), root))
        expected = antigravity_catalogue_digest(settings, inventory)
        prepared = read_json(root / "antigravity-prepared.json")
        if prepared != {"catalogue_digest": expected, "model": settings["antigravity_model"]}:
            raise BridgeError("Prepare the Antigravity model catalogue again before switching.")
        request = urllib.request.Request(f"http://127.0.0.1:{settings['port']}/_bridge/status", headers={"Authorization": "Bearer " + gateway_token(root)})
        try:
            with urllib.request.urlopen(request, timeout=3) as response:
                status = json.load(response)
            if not status.get("running") or status.get("antigravity_catalogue_digest") != expected:
                raise ValueError()
        except Exception as exc:
            raise BridgeError("Start the gateway with the prepared Antigravity catalogue before switching.") from exc
        result = AntigravityProfile(root).activate(settings, inventory)
    elif args.command == "antigravity-restore":
        result = AntigravityProfile(root).restore()
    elif args.command == "antigravity-register":
        result = AntigravityProfile(root).register(json.load(sys.stdin).get("pid"))
    elif args.command in {"save-key-metadata", "save-key-accounts"}:
        settings = save_key_metadata(root, args.provider, json.load(sys.stdin),
                                     credential_saved=args.command == "save-key-metadata")
        result = {"saved": True, "settings": settings}
    elif args.command in {"validate", "save"}:
        settings = validate_settings(json.load(sys.stdin))
        if args.command == "save":
            private_directory(root)
            atomic_json(root / "settings.json", settings)
        inventory = cached_catalogue(settings, root)
        result = {"saved": args.command == "save", "settings": settings,
                  "friendly_names": model_labels(settings, inventory.get("models", [])), "models": inventory.get("models", []),
                  "catalog_summary": {k: v for k, v in inventory.items() if k not in CATALOGUE_DETAIL_KEYS},
                  "provider_definitions": provider_presentations(settings), "codex_models": codex_choices(settings, inventory)}
    elif args.command == "prepare-vibe-account":
        request = json.load(sys.stdin)
        result = prepare_vibe_account(request.get("config_dir"), setup=request.get("setup", True))
    elif args.command == "prepare-antigravity-account":
        from agy_accounts import prepare_login
        result = prepare_login(json.load(sys.stdin).get("config_dir"))
    elif args.command == "cli-accounts":
        # The pane's current (possibly unsaved) settings arrive on stdin, so a
        # just-added account can be checked before it is saved.
        settings = validate_settings(json.load(sys.stdin))
        result = {"accounts": cli_routes.account_states(settings, args.provider)}
    elif args.command == "plan-limits":
        # The app says which logins the user is shown, where that differs from
        # the ones in use, and names the providers whose every login it wants.
        import plan_limits
        wanted = json.load(sys.stdin)
        result = plan_limits.refresh(root, load_settings(root), every=wanted.get("every") or (), chosen=wanted.get("chosen"))
    elif args.command == "key-accounts":
        # Same contract as cli-accounts: unsaved settings on stdin, one row
        # per key slot saying whether Keychain holds a key for it.
        settings = validate_settings(json.load(sys.stdin))
        result = {"accounts": key_account_states(settings, args.provider)}
    elif args.command == "discover":
        settings = load_settings(root)
        source = discover_provider(settings, args.provider, root)
        inventory = cached_catalogue(settings, root)
        result = {"models": inventory["models"], "credential_source": source, "friendly_names": model_labels(settings, inventory["models"]),
                  "codex_models": codex_choices(settings, inventory),
                  "catalog_summary": {k: v for k, v in inventory.items() if k not in CATALOGUE_DETAIL_KEYS}}
    elif args.command in {"refresh-all", "refresh-stale", "prepare-launch"}:
        settings = load_settings(root)
        if args.command == "refresh-all":
            lifecycle = refresh_all(settings, root)
        elif args.command == "refresh-stale":
            lifecycle = refresh_all(settings, root, stale_only=True)
        else:
            lifecycle = prepare_launch(settings, root)
        omissions = []
        if args.command == "prepare-launch":
            require_launchable(lifecycle)
            inventory = cached_catalogue(settings, root)
            _, blocked = usable_providers(lifecycle)
            saved = settings
            settings, omissions = effective_launch_settings(settings, inventory, blocked=blocked)
            shortfall = servable_shortfall(settings, inventory, blocked=blocked, surface="claude", saved=saved)
            if shortfall:
                raise BridgeError("No selected model is available for Claude right now: "
                                  + ", ".join(shortfall)
                                  + ". Refresh its provider or choose other models.")
            write_plan(root, "claude", lifecycle, omissions, lifecycle.get("checked_at", ""))
            lifecycle["catalogue_fingerprint"] = catalogue_fingerprint(settings, root)
        result = catalogue_command_result(settings, root, lifecycle)
        if args.command == "prepare-launch":
            result["launch_omissions"] = omissions
    elif args.command == "activate":
        settings = load_settings(root)
        settings, _ = apply_plan(settings, cached_catalogue(settings, root), root)
        lifecycle = require_prepared(validate_prepared_launch(settings, root))
        token = gateway_token(root)
        # Authenticate the readiness probe so an unrelated process on this port
        # cannot be mistaken for this app's gateway.
        request = urllib.request.Request(f"http://127.0.0.1:{settings['port']}/_bridge/status", headers={"Authorization": "Bearer " + token})
        try:
            with urllib.request.urlopen(request, timeout=3) as response:
                runtime_status = json.load(response)
                if not runtime_status.get("running"):
                    raise ValueError()
        except Exception as exc:
            raise BridgeError("Start the gateway before launching Claude.") from exc
        fingerprint_error = runtime_fingerprint_error(
            lifecycle["catalogue_fingerprint"],
            runtime_status.get("catalogue_fingerprint"), settings,
        )
        if fingerprint_error:
            raise BridgeError(fingerprint_error)
        # Display names label the Claude Code rows written for catalogue ids.
        labelled, _ = attach_model_specs(settings, root)
        result = ClaudeProfile(root).activate(labelled, token)
        result["catalogue_lifecycle"] = lifecycle
    else:
        result = ClaudeProfile(root).restore()
    print(json.dumps({"ok": True, **result}))


if __name__ == "__main__":
    try:
        main()
    except CataloguePreparationError as exc:
        print(json.dumps({"ok": False, "error": str(exc),
                          "catalogue_lifecycle": exc.result}), flush=True)
        sys.exit(1)
    except (BridgeError, OSError, ValueError, subprocess.TimeoutExpired) as exc:
        message = str(exc) if isinstance(exc, (BridgeError, CerebrasReplayError)) else "The operation could not finish. Check the local runtime and configuration."
        print(json.dumps({"ok": False, "error": message}), flush=True)
        sys.exit(1)
