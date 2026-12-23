"""Chat's client-neutral catalogue and per-conversation account selection.

Presentation comes from the shared TaskWraith-compatible branding contract.
Selections never change the provider settings used by either desktop client.

A provider may offer two credential sources at once (hub_config.chat_sources):
the active one, whose rows carry bare account ids as they always have, and a
second one, whose rows carry ``<source>:<id>`` so a saved chat keeps naming
the login it ran on.
"""
from __future__ import annotations

import hashlib
import json

from branding import resolve_presentation
from cli_routes import native_context_limits, native_context_spec
from codex_catalogue import choices as codex_choices
from hub_config import (CHAT_SOURCE_LABELS, chat_extra_source, chat_sources, claude_routes, cli_account_dir,
                        connection_signature, split_chat_account)
from model_names import friendly_model_name
from ollama_lifecycle import canonical_model, with_runtime_context
from effort_map import display_effort_modes
from fast_models import route_speeds, speed_options
from openai_persistent import EFFORT as PERSISTENT_EFFORT, supported as persistent_supported


def native_search_available(spec, connection, provider):
    if provider == "mistral" and connection.get("credential_mode") == "vibe":
        # Vibe runs the search, whichever model asks, and a catalogue saved
        # before it could (23 Dec 2026) does not say so.
        from vibe_cli_agent import searches
        return searches()
    return spec.get("web_search") is True and (connection.get("credential_mode") == "cli" or provider == "openrouter")


def _folder_accounts(provider, mode):
    return mode == "cli" or (provider == "mistral" and mode == "vibe")


def chat_connection(settings, provider, account="", expected_scope=None):
    source, account = split_chat_account(account)
    connections = settings.get("providers") or {}
    if provider not in connections:
        raise ValueError("This provider is no longer configured.")
    connection = dict(connections[provider])
    if source is not None:
        if source not in chat_sources(connection, provider):
            raise ValueError("This account's credential source is no longer offered in Chat. "
                             "Choose a model/account for a new chat.")
        connection["credential_mode"] = source
    mode = connection.get("credential_mode")
    folder_accounts = _folder_accounts(provider, mode)
    field = "cli_account" if folder_accounts else "key_account"
    rows = connection.get("cli_accounts" if folder_accounts else "key_accounts") or []
    if account and (not (folder_accounts or mode == "keychain") or
                    account not in {row["id"] for row in rows}):
        raise ValueError("This account is no longer configured. Choose a model/account for a new chat.")
    connection[field] = account or None
    selected = {**settings, "providers": {**connections, provider: connection}}
    directory = cli_account_dir(selected, provider) if folder_accounts else None
    identity = [connection_signature(provider, connection), mode, account, directory]
    scope = hashlib.sha256(json.dumps(identity, separators=(",", ":")).encode()).hexdigest()[:32]
    if expected_scope is not None and expected_scope != scope:
        raise ValueError("This connection changed. Choose the model/account again to start a fresh chat.")
    return selected, connection, directory, scope


def chat_choices(settings):
    """One row per route and account, on every credential source Chat offers.

    The active source lists the launcher-enabled routes, as the picker always
    has. A second source has no tick list of its own, so it lists every model
    its catalogue holds; the picker's search narrows it.
    """
    specs = settings.get("_model_specs") or {}
    inventory = {"models": list({spec["id"]: spec for spec in specs.values()}.values())}
    selected = list(dict.fromkeys([*claude_routes(settings).values(),
                                  *(row["id"] for row in codex_choices(settings, inventory))]))
    native = {}
    # The second source is on by default, so it is often not set up; only one
    # that actually lists models labels its provider's rows with their source.
    extras = {}
    for provider, sources in (settings.get("_chat_source_specs") or {}).items():
        connection = (settings.get("providers") or {}).get(provider) or {}
        extra = chat_extra_source(connection, provider)
        if extra and sources.get(extra):
            extras[provider] = extra
    paired = set(extras)
    mistral = (settings.get("providers") or {}).get("mistral") or {}
    vibe_specs = settings.get("_vibe_chat_specs")
    if vibe_specs is not None and mistral.get("credential_mode") != "vibe":
        selected.extend(route for route in specs if route.startswith("mistral/"))
    rows = _rows(settings, specs, selected, native=native, paired=paired)
    vibe_rows = []
    for account in sorted(vibe_specs or {}, key=lambda account: account != (mistral.get("cli_account") or "")):
        account_specs = vibe_specs[account]
        vibe_rows.extend(_rows(settings, account_specs, list(account_specs), source="vibe", only="mistral",
                               account_filter=account))
    if mistral.get("credential_mode") == "vibe":
        rows.extend(vibe_rows)
    for provider, extra in extras.items():
        if provider == "mistral" and extra == "vibe" and vibe_specs is not None:
            continue
        sources = settings["_chat_source_specs"][provider]
        rows.extend(_rows(settings, sources[extra], list(sources[extra]), source=extra, only=provider,
                          native=native, paired=paired))
    if mistral.get("credential_mode") != "vibe":
        rows.extend(vibe_rows)
    return rows


def _rows(settings, specs, candidates, *, source=None, only=None, native=None, paired=frozenset(), account_filter=None):
    # Per-account native limits, read once per (provider, folder) per listing.
    native = {} if native is None else native
    rows, seen = [], set()
    for alias in candidates:
        spec = specs.get(alias)
        if not spec:
            continue
        route = spec.get("id") or alias
        if route in seen:
            continue
        seen.add(route)
        provider = spec.get("provider_id") or route.split("/", 1)[0]
        if only is not None and provider != only:
            continue
        connection = (settings.get("providers") or {}).get(provider)
        if not connection or connection.get("protocol") == "agent_session":
            continue
        if (provider == "mistral" and source is None and connection.get("credential_mode") == "vibe"
                and settings.get("_vibe_chat_specs") is not None):
            continue
        labelled = provider in paired or provider == "mistral"
        if source is not None:
            connection = {**connection, "credential_mode": source}
        mode = connection.get("credential_mode")
        folder_accounts = _folder_accounts(provider, mode)
        field = "cli_account" if folder_accounts else "key_account"
        accounts = [{"id": "", "label": "Default"}]
        if folder_accounts or mode == "keychain":
            accounts += connection.get("cli_accounts" if folder_accounts else "key_accounts") or []
        accounts.sort(key=lambda a: a["id"] != (connection.get(field) or ""))
        model = spec.get("model_id") or route.split("/", 1)[-1]
        overrides = settings.get("branding_overrides") or {}
        labels = (overrides.get(provider) or {}).get("modelLabels") or {}
        label = (labels.get(model) or labels.get(route) or (spec.get("display_name") if provider == "mistral" else None)
                 or friendly_model_name(spec.get("canonical_id") or model))
        presentation = resolve_presentation(provider, model, overrides, supplied_label=label)
        connection_presentation = resolve_presentation(provider, overrides=overrides)
        label = presentation.get("modelLabel") or spec.get("display_name") or model
        efforts = list(spec.get("effort_modes") or []) if mode == "vibe" else display_effort_modes(spec)
        speeds = route_speeds(provider, spec, model)
        for account in accounts:
            if account_filter is not None and account["id"] != account_filter:
                continue
            identifier = mode + ":" + account["id"] if source is not None or provider == "mistral" else account["id"]
            _, _, directory, scope = chat_connection(settings, provider, identifier)
            account_spec = spec
            if provider == "ollama":
                # The window the daemon loaded the model with, once a turn
                # has seen it; Chat compacts to this, not the declared maximum.
                account_spec = with_runtime_context(
                    spec, (settings.get("_ollama_runtime_contexts") or {}).get(canonical_model(model)))
            account_speeds = speeds
            account_efforts = efforts
            if mode == "cli":
                # The gateway's frozen specs follow the active account at its
                # start; each login shows the window its own cards allow now.
                key = (provider, directory)
                if key not in native:
                    native[key] = native_context_limits(provider, config_dir=directory)
                account_spec = native_context_spec(provider, model, spec, limits=native[key].get(model) or {})
                if provider == "codex":
                    # Each plan's own card lists the speeds it may use.
                    tier_key = ("tiers", directory)
                    if tier_key not in native:
                        try:
                            from codex_cli_agent import native_service_tiers
                            native[tier_key] = native_service_tiers(directory or None)
                        except Exception:  # noqa: BLE001 - fall back to the frozen spec
                            native[tier_key] = {}
                    if model in native[tier_key]:
                        account_speeds = speed_options(provider, model, source="cli",
                                                       native_tiers=native[tier_key][model])
            if provider == "codex" and persistent_supported(model):
                if mode == "cli":
                    from codex_cli_agent import has_persistent_effort
                    if has_persistent_effort(model, directory):
                        account_efforts = [*efforts, PERSISTENT_EFFORT]
                else:
                    account_efforts = [*efforts, PERSISTENT_EFFORT]
            account_label = account["label"] + (" · " + CHAT_SOURCE_LABELS.get(mode, mode) if labelled else "")
            rows.append({"id": route + "|" + identifier, "route": route, "label": label,
                         "provider": presentation["displayProvider"], "account": identifier,
                         "accountLabel": account_label, "source": mode, "scope": scope,
                         "efforts": account_efforts, "speeds": account_speeds,
                         "context": account_spec.get("runtime_context") or account_spec.get("context"),
                         "max_output": spec.get("max_output"), "supportsTools": spec.get("tools") is not False,
                         "supportsWebSearch": native_search_available(spec, connection, provider),
                         "vision": spec.get("vision"),
                         "presentation": presentation, "connectionPresentation": connection_presentation})
    return rows
