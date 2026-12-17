"""Run Mistral Vibe model routes through the installed ACP client.

Host tools reach the model as native functions. Each request's tools are
served by cli_host_mcp's stdio server, attached to the ACP session as the MCP
server ``host``, so Vibe lists them as ``mcp_host.<tool>`` and the model calls
them the way it was trained to. Vibe's own file, shell, skill and scratchpad
functions are disabled by qualified name: a bare name or a catch-all pattern
also matches MCP tools by their short name and hides them (``"read_file"``
hides ``mcp_host.read_file``; ``["*"]`` hides every MCP tool), observed on
vibe-acp 3.1.4 on 8 Dec 2026.

In Chat the session stays alive across host calls: the MCP server forwards
each call to the hub over cli_host_bridge, the adapter hands it to the host and
holds the ACP prompt open, and the host's result answers the waiting call in
the same Vibe process. Elsewhere a host call ends the step and the next step
replays the transcript into a fresh process.

This replaced a text tool-call envelope (removed 8 Dec 2026). Mistral Large 4
spent about half its messages on that protocol and restarted its work on most
steps, because every host call also started a new Vibe process.
"""
from __future__ import annotations

import atexit
from contextlib import contextmanager
from dataclasses import dataclass, field
import json
import os
from pathlib import Path
import re
import shutil
import stat
import tempfile
import time
import tomllib
from typing import Any

from cli_conversation import Receipt, completed_delta, scope as conversation_scope, without_reasoning
from cli_host_bridge import HostBridgeError, HostCallBridge
from cli_host_mcp import SERVER_NAME, HostToolset, server_command
from cli_images import prompt_content
from cli_lifecycle import cleanup_after_exit
import cli_live_session
from cli_session import CliSessionError, StdioSession, minimal_env, resolve_binary
from cli_tool_call import (HOST_EXECUTION_NOTE, MAX_CALLS_PER_TURN, TRANSCRIPT_HEADER,
                           TRANSCRIPT_HEADER_WITHOUT_NOTE, normalize_tools, transcript_footer)
from codex_session_pool import SessionPool, digest, history_blocks

PROVIDER_ID = "mistral"
TRANSPORT = "acp_stdio"
SYSTEM_PROMPT_TRANSPORT = "prompt"
IMAGE_TRANSPORT = "acp"
#: Host tools reach Vibe as native MCP tools, never as a rendered call protocol.
HOST_TOOL_TRANSPORT = "mcp"
LIVE_HOST_CALLS = True
_LIVE_QUIET_SECONDS = 0.5
_INIT = {"protocolVersion": 1, "clientCapabilities": {},
         "clientInfo": {"name": "provider-hub", "version": "1.0.0"}}
_MODEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,159}\Z")
_BASE = "https://api.mistral.ai/v1"
_LEVELS = {"off", "low", "medium", "high", "max"}
# Bundled Vibe model cards supplement ACP, which lists all model aliases but
# describes thinking levels only for the current model.
_BUNDLED = {
    "mistral-large-4-0": {"max_context_length": 1048576, "supports_images": True,
                          "thinking_levels": ["low", "medium", "high"]},
    "mistral-vibe-cli-latest": {"max_context_length": 262144, "supports_images": True,
                                "thinking_levels": ["off", "high"]},
    # Mistral 5 (17 Dec 2026): 1M window, vision, and the model cards' reasoning
    # efforts low | high | max (default high, no off); matches effort_map.MISTRAL_5_EFFORTS.
    "mistral-5-flash": {"max_context_length": 1048576, "supports_images": True,
                        "thinking_levels": ["low", "high", "max"]},
    "mistral-5-nano": {"max_context_length": 1048576, "supports_images": True,
                       "thinking_levels": ["low", "high", "max"]},
}
# These presets extend Vibe's built-in list in the isolated ACP profile.
# A preset with a bundled card also declares that card to Vibe.
_EXTRA_MODELS = {
    "mistral-5-flash": "Mistral 5 Flash",
    "mistral-5-nano": "Mistral 5 Nano",
    "zai-glm-5-3-flash": "GLM 5.3 Flash",
    "deepseek-v4-1-flash-1017": "DeepSeek V4.1 Flash 1017",
}
#: How Vibe qualifies a tool of the MCP server ``host``. It replaces anything
#: but letters, digits, ``_`` and ``$`` in a tool name with ``_``, so a host
#: name outside ``_SERVED_NAME`` is served under an alias instead.
_HOST_PREFIX = f"mcp_{SERVER_NAME}."
_SERVED_NAME = re.compile(r"[A-Za-z0-9_]+")
_VIBE_UNSAFE = re.compile(r"[^A-Za-z0-9_$]")
#: Vibe's own functions, matched by qualified name or by names no host tool
#: carries. Never a bare file or shell name: patterns also match MCP tools by
#: their short name.
_NATIVE_TOOLS_OFF = json.dumps([
    r"re:(file_system|self|vibe|agents|process|connector_.*)\..*",
    r"re:(agents|process|connector)_.*", "skill",
])
#: A turn without host tools needs no MCP server and no Vibe function.
_ALL_TOOLS_OFF = '["*"]'
#: Vibe gives an MCP call 60 s by default, and a server attached through ACP
#: session/new cannot change that, so the host server is declared in the
#: isolated profile instead. A live call waits for the host, which may wait on
#: the user's approval or a long build: the pool's pending lease (900 s) is the
#: real limit, and this only has to outlast it.
_HOST_CALL_TIMEOUT = 3600
_HOST_STARTUP_TIMEOUT = 30
# Vibe's unified harness always keeps search_tool_functions and
# run_typescript, which is how its model finds and calls the attached tools.
# This agent replaces Vibe's coding-agent persona so the model reaches for the
# host's tools rather than Vibe's (DeepSeek V4.1 Flash and Mistral Large 4 told
# a Team chat they had no file access after Vibe's own read_file was denied,
# 5 Dec 2026).
_AGENT = "provider-hub"
_AGENT_PROMPT = (
    "You are a language model answering through Provider Hub, an external host "
    "application. This Vibe runtime is only the model transport.\n\n"
    f"When the host offers tools, they are attached as the MCP server `{SERVER_NAME}`, so "
    f"they appear as functions named `{_HOST_PREFIX}<tool>` (for example "
    f"`{_HOST_PREFIX}read_file`). Find them with search_tool_functions and call them as "
    "functions. The host runs every call and returns its real result. Never write a "
    "tool call as text in your reply.\n\n"
    "Vibe's own file, shell, skill and scratchpad functions are switched off. Never "
    "call them, even when one has the same name as a host tool. Their failures, and "
    "anything this runtime says about approvals, sandboxes or its working "
    "directory, describe only this nested process, never the host or the user's "
    "choices."
)
# A reply whose last _RUNAWAY_SPAN characters repeat one unit of at most
# _RUNAWAY_PERIOD characters has degenerated: DeepSeek V4.1 Flash wrote
# "</br>\n" 5,431 times in one Team contribution (5 Dec 2026).
_RUNAWAY_SPAN = 2048
_RUNAWAY_PERIOD = 32
_PERMISSION = "session/request_permission"
#: vibe-acp retries a failed model stream itself and says so only in its log
#: (vibe 3.1.4 sends nothing over ACP), so a Team member showed a silent
#: "Thinking…" through minutes of Mistral stream errors (9 Dec 2026).
_RETRY_LINE = re.compile(r"Retrying model completion \(attempt (\d+)[^)]*\): (\w+)")


class _RetryWatch:
    """New provider-retry lines in an isolated profile's logs/vibe.log, as notice text."""

    def __init__(self, root):
        self.path = Path(root) / ".vibe" / "logs" / "vibe.log"
        self.offset = 0

    def poll(self) -> list[str]:
        try:
            with self.path.open("rb") as stream:
                if stream.seek(0, os.SEEK_END) < self.offset:
                    self.offset = 0  # rotated
                stream.seek(self.offset)
                data = stream.read(65536)
        except OSError:
            return []
        complete = data.rfind(b"\n") + 1
        self.offset += complete
        return [f"The Mistral API stream failed ({match.group(2)}); Vibe is retrying, attempt {match.group(1)}."
                for line in data[:complete].decode("utf-8", "replace").splitlines()
                if (match := _RETRY_LINE.search(line))]


class VibeError(RuntimeError):
    """Vibe could not serve the selected model with the selected account."""


def _binary():
    return resolve_binary(("vibe-acp",), (Path.home() / ".local/bin", Path("/opt/homebrew/bin")))


def _home(config_dir):
    return Path(config_dir or os.environ.get("VIBE_HOME") or Path.home() / ".vibe").expanduser()


def _config(home):
    path = home / "config.toml"
    if not path.is_file():
        return {}
    try:
        with path.open("rb") as stream:
            return tomllib.load(stream)
    except (OSError, ValueError) as exc:
        raise VibeError("Vibe's config.toml could not be read. Check the selected Vibe profile.") from exc


def _provider(config):
    return next((row for row in config.get("providers", ())
                 if isinstance(row, dict) and row.get("name") == "mistral"), {})


def _profile(config_dir):
    home = _home(config_dir)
    config = _config(home)
    provider = _provider(config)
    key = provider.get("api_key_env_var", "MISTRAL_API_KEY")
    if (str(provider.get("api_base", _BASE)).rstrip("/") != _BASE
            or provider.get("backend", "mistral") != "mistral"
            or not isinstance(key, str) or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", key)
            or key.upper().startswith(("VIBE_", "PYTHON", "DYLD_", "LD_"))
            or key in minimal_env() or key in {"HOME", "PATH", "TMPDIR"}):
        raise VibeError("This Vibe profile needs an official Mistral provider with a configured sign-in.")
    if config_dir and key in {"MISTRAL_API_KEY", _provider(_config(_home(None))).get("api_key_env_var")}:
        raise VibeError("This extra Vibe profile shares the default credential name. Give it a unique Vibe sign-in.")
    return home, key


def _copy_dotenv_key(home, profile, key):
    """Give Vibe only its credential assignment, never a dotenv config overlay."""
    source = home / ".env"
    if not source.exists() or not stat.S_ISREG(source.stat().st_mode):
        return
    match = re.compile(r"[ \t]*(?:export[ \t]+)?" + re.escape(key) + r"[ \t]*=")
    assignments = [line for line in source.read_text(encoding="utf-8").splitlines() if match.match(line)]
    if not assignments:
        return
    value = assignments[-1].partition("=")[2].strip()
    if not value or value.startswith("#") or value in {'""', "''"}:
        return
    if "${" in value or not re.fullmatch(r'''(?:"[^"\\\r\n]*"|'[^'\\\r\n]*'|[^'"#\s]+)[ \t]*(?:#.*)?''', value):
        raise VibeError("Vibe's saved key must be a single dotenv value. Sign in again through Vibe setup.")
    fd = os.open(profile / ".env", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        stream.write(assignments[-1] + "\n")



def _prepare(config_dir, root, *, tools_path=None, max_tokens=None):
    """Write the isolated Vibe profile under ``root``; the child's env and its working directory.

    ``tools_path`` (a cli_host_mcp tools file) declares the host MCP server.
    """
    mcp = tools_path is not None
    home, key = _profile(config_dir)
    profile = root / ".vibe"
    workspace = root / "workspace"
    profile.mkdir(mode=0o700)
    workspace.mkdir(mode=0o700)
    # Keep user-defined models, tools and hooks out of the isolated profile.
    _copy_dotenv_key(home, profile, key)
    # Top-level keys precede the [[models]] tables, which would claim them.
    (profile / "config.toml").write_text(f"default_agent = {json.dumps(_AGENT)}\n\n" + "".join(
        f'[[models]]\nname = {json.dumps(model)}\nalias = {json.dumps(model)}\n'
        f'provider = "mistral"\ndisplay_name = {json.dumps(label)}\n'
        + "".join(f"{field} = {json.dumps(value)}\n"
                  for field, value in _BUNDLED.get(model, {}).items()) + "\n"
        for model, label in _EXTRA_MODELS.items()
    ) + (_server_table(tools_path) if mcp else ""), encoding="utf-8")
    (profile / "agents").mkdir(mode=0o700)
    (profile / "prompts").mkdir(mode=0o700)
    (profile / "agents" / f"{_AGENT}.toml").write_text(
        f'display_name = "Provider Hub"\ndescription = "Model transport for Provider Hub"\n'
        f"system_prompt_id = {json.dumps(_AGENT)}\n", encoding="utf-8")
    (profile / "prompts" / f"{_AGENT}.md").write_text(_AGENT_PROMPT + "\n", encoding="utf-8")
    env = minimal_env()
    env = {name: value for name, value in env.items() if not name.startswith("XDG_")}
    env.update({
        # macOS Keychain lookup needs the user's real HOME.
        "VIBE_HOME": str(profile), "TMPDIR": str(root),
        "VIBE_PROVIDERS": json.dumps([{"name": "mistral", "api_base": _BASE,
                                       "api_key_env_var": key, "backend": "mistral"}]),
        "VIBE_DISABLED_TOOLS": _NATIVE_TOOLS_OFF if mcp else _ALL_TOOLS_OFF,
        "VIBE_ENABLE_MCP": "true" if mcp else "false",
        "VIBE_ENABLE_CONNECTORS": "false", "VIBE_ENABLE_SUBAGENTS": "false",
        "VIBE_ENABLE_BACKGROUND_PROCESSES": "false", "VIBE_ENABLE_AUTO_APPROVE": "false",
        "VIBE_SESSION_LOGGING": '{"enabled":false}', "VIBE_ENABLE_UPDATE_CHECKS": "false",
        "VIBE_ENABLE_AUTO_UPDATE": "false", "VIBE_ENABLE_TELEMETRY": "false",
    })
    if type(max_tokens) is int and max_tokens > 0:
        env["VIBE_AGENT_MAX_OUTPUT_TOKENS"] = str(max_tokens)
    return env, workspace


def _server_table(tools_path) -> str:
    """The host MCP server as a [[mcp_servers]] table, with the host's own call timeout.

    ``command`` is the whole argv as a list: Vibe shell-splits a string
    command, which broke the bundled interpreter's path at its space
    ("Mistral Bridge") and failed the server's transport (8 Dec 2026).
    """
    return (f'[[mcp_servers]]\nname = {json.dumps(SERVER_NAME)}\ntransport = "stdio"\n'
            f"command = {json.dumps(server_command(tools_path))}\n"
            f"startup_timeout_sec = {_HOST_STARTUP_TIMEOUT}\ntool_timeout_sec = {_HOST_CALL_TIMEOUT}\n\n")


def _open(session, workspace):
    _result(session.request("initialize", _INIT))
    opened = _result(session.request("session/new", {"cwd": str(workspace), "mcpServers": []}))
    if not isinstance(opened.get("sessionId"), str) or not opened["sessionId"]:
        raise VibeError("Vibe did not return a session ID.")
    return opened


@contextmanager
def _session(config_dir, timeout, spawner=None, *, max_tokens=None, toolset=None):
    """One Vibe ACP child for a single prompt; ``toolset`` attaches the list-only host server."""
    binary = _binary()
    if not binary:
        raise VibeError("Install Mistral Vibe (vibe-acp), then sign in and refresh Mistral's models.")
    scratch = tempfile.TemporaryDirectory(prefix="provider-hub-vibe-")
    session = None
    try:
        root = Path(scratch.name)
        env, workspace = _prepare(config_dir, root, max_tokens=max_tokens,
                                  tools_path=toolset.write(root) if toolset is not None else None)
        session = StdioSession([binary], cwd=str(workspace), env=env, timeout=timeout, spawner=spawner)
        yield session, _open(session, workspace), root
    finally:
        if session is None:
            scratch.cleanup()
        else:
            session.close()
            cleanup_after_exit(session, scratch.cleanup)


def _result(response):
    error = response.get("error")
    if isinstance(error, dict):
        if error.get("code") == -32000:
            raise VibeError("Vibe requires sign-in for this model. Open the selected Vibe profile and sign in.")
        # The vendor can echo configuration or credential details in errors.
        raise VibeError("Vibe rejected the session request. Check the selected model and sign-in in Vibe.")
    result = response.get("result")
    if not isinstance(result, dict):
        raise VibeError("Vibe returned an invalid ACP response.")
    return result


def _option(result, name):
    return next((option for option in result.get("configOptions") or []
                 if isinstance(option, dict) and option.get("id") == name), {})


def _choices(result, name):
    choices = _option(result, name).get("options") or []
    return {option["value"]: option for option in choices
            if isinstance(option, dict) and isinstance(option.get("value"), str)}


def _rows(result):
    current = _option(result, "model").get("currentValue")
    for alias, option in _choices(result, "model").items():
        if not _MODEL.fullmatch(alias) or alias == "local":
            continue
        wire = option.get("description")
        wire = wire if isinstance(wire, str) and _MODEL.fullmatch(wire) else alias
        row = _BUNDLED.get(wire, {})
        levels = (_choices(result, "thinking") if alias == current else None) or row.get("thinking_levels", [])
        levels = [level for level in levels if isinstance(level, str) and level in _LEVELS]
        yield {"id": alias, "aliases": [wire], "vibe_alias": alias,
               "display_name": option.get("name") or alias,
               "context": row.get("max_context_length"), "max_output": row.get("max_output_tokens"),
               "vision": row.get("supports_images"),
               "reasoning": any(level != "off" for level in levels), "effort_modes": levels}


def catalogue(*, timeout=20, config_dir=None, spawner=None):
    try:
        with _session(config_dir, min(timeout, 20), spawner) as (_, opened, _root):
            rows = list(_rows(opened))
    except (CliSessionError, OSError, UnicodeError, VibeError) as exc:
        return [], [str(exc) if isinstance(exc, VibeError) else "Could not open the installed Vibe ACP runtime."]
    return rows, [] if rows else ["Vibe did not advertise any Mistral models for this profile."]


def auth_state(*, config_dir=None):
    rows, warnings = catalogue(config_dir=config_dir)
    if rows:
        return {"state": "authenticated", "detail": "Vibe opened a session and advertised models."}
    detail = warnings[0]
    return {"state": "missing" if "sign-in" in detail or "Install Mistral" in detail else "unknown", "detail": detail}


# ---------------------------------------------------------------------------
# One turn
# ---------------------------------------------------------------------------


def _configure(session, opened, request):
    """Activate the request's model and thinking level on a freshly opened session."""
    model = request["model"]
    if model not in _choices(opened, "model"):
        raise VibeError(f"The selected Vibe profile no longer offers {model}. Refresh Mistral's models.")
    session_id = opened["sessionId"]
    if _option(opened, "model").get("currentValue") != model:
        opened = _result(session.request("session/set_config_option", {
            "sessionId": session_id, "configId": "model", "value": model}))
        if _option(opened, "model").get("currentValue") != model:
            raise VibeError("Vibe did not activate the selected model. Refresh Mistral's models.")
    effort = {"none": "off", "minimal": "off", "xhigh": "max", "ultra": "max"}.get(
        request.get("effort"), request.get("effort"))
    if (request.get("thinking") or {}).get("type") == "disabled":
        effort = "off"
    if effort in _choices(opened, "thinking") and effort != _option(opened, "thinking").get("currentValue"):
        _result(session.request("session/set_config_option", {
            "sessionId": session_id, "configId": "thinking", "value": effort}))
    return session_id


def _tools_note(toolset, tool_choice=None, *, live=False) -> str:
    """System text naming the attached host tools as Vibe shows them."""
    example = toolset.tools[0]["name"]
    lines = [
        HOST_EXECUTION_NOTE,
        f"The host application's tools are attached to this session as the MCP server `{SERVER_NAME}`. "
        f"Vibe lists each one as `{_HOST_PREFIX}<tool>`: `{example}` is `{toolset.model_name(example)}`. "
        f"When instructions or earlier turns name a host tool plainly, call its `{_HOST_PREFIX}` "
        "function. Find them with search_tool_functions if they are not already listed, and call "
        "them as functions, never as text.",
        ("Wait for each host result and continue the task in this session." if live else
         "Each host call ends this step. The host runs the call and returns its result in the next prompt."),
    ]
    if isinstance(tool_choice, dict):
        kind = tool_choice.get("type")
        if kind in {"any", "required"}:
            lines.append("You must call at least one host tool in this reply.")
        elif kind == "tool" and isinstance(tool_choice.get("name"), str):
            try:
                lines.append(f"You must call `{toolset.model_name(tool_choice['name'])}` in this reply.")
            except KeyError:
                pass
    return " ".join(lines)


def render_prompt(messages, *, system=None, header=True) -> str:
    """The conversation as one prompt: header, optional system block, turns and footer.

    The header leaves out HOST_EXECUTION_NOTE when the system text (a tools
    note) already carries it. ``header=False`` renders only new turns, for a
    session that already holds the conversation.
    """
    system_text = system.strip() if isinstance(system, str) else ""
    blocks = []
    if header:
        blocks.append(TRANSCRIPT_HEADER_WITHOUT_NOTE if HOST_EXECUTION_NOTE in system_text else TRANSCRIPT_HEADER)
        if system_text:
            blocks.append(f"<system>\n{system_text}\n</system>")
    elif len(messages) == 1 and messages[0]["role"] == "user":
        return messages[0]["content"]
    blocks.extend(f'<turn role="{m["role"]}">\n{m["content"]}\n</turn>' for m in messages)
    blocks.append(transcript_footer(messages))
    return "\n\n".join(blocks)


def _plan(request, *, live=False) -> dict:
    tools = normalize_tools(request.get("tools"))
    toolset = HostToolset(tools, prefix=_HOST_PREFIX, pattern=_SERVED_NAME) if tools else None
    system = request.get("system") or ""
    if toolset is not None:
        system = _tools_note(toolset, request.get("tool_choice"), live=live) + ("\n\n" + system if system else "")
    return {"tools": tools, "tool_choice": request.get("tool_choice"), "toolset": toolset,
            "prompt": prompt_content(render_prompt(request["messages"], system=system),
                                     request.get("images") or [], acp=True),
            "timing": request.get("_cli_timing")}


def _send(session, session_id, content):
    prompt_id = next(session._ids)
    session.send(json.dumps({"jsonrpc": "2.0", "id": prompt_id, "method": "session/prompt",
                             "params": {"sessionId": session_id, "prompt": content}}))
    return prompt_id


def _answer_inbound(session, item, allowed=()):
    """Approve only the host calls this leg announced, once; refuse everything else."""
    response = {"jsonrpc": "2.0", "id": item["id"]}
    if item.get("method") == _PERMISSION:
        params = item.get("params") if isinstance(item.get("params"), dict) else {}
        call = params.get("toolCall") if isinstance(params.get("toolCall"), dict) else {}
        wanted = "allow_once" if call.get("toolCallId") in allowed else "reject_once"
        option = next((entry.get("optionId") for entry in params.get("options") or []
                       if isinstance(entry, dict) and entry.get("kind") == wanted
                       and isinstance(entry.get("optionId"), str)), None)
        response["result"] = {"outcome": {"outcome": "selected", "optionId": option} if option
                              else {"outcome": "cancelled"}}
    else:
        response["error"] = {"code": -32601, "message": "Method not available"}
    session.send(json.dumps(response))


def _vibe_names(toolset) -> dict:
    """Each host tool under the qualified name Vibe reports it by.

    An alias may keep a ``-``, which Vibe rewrites to ``_`` in the name it
    reports (the MCP server still receives the served name as written).
    """
    if toolset is None:
        return {}
    names = {}
    for tool in toolset.tools:
        served = toolset.model_name(tool["name"])[len(_HOST_PREFIX):]
        names[_HOST_PREFIX + _VIBE_UNSAFE.sub("_", served)] = tool["name"]
    return names


def _host_call(update, names):
    """The hub tool_call event for a Vibe tool_call update that names a host tool, else None."""
    name = (update.get("_meta") or {}).get("tool_name")
    host = names.get(name) if isinstance(name, str) else None
    identifier, arguments = update.get("toolCallId"), update.get("rawInput")
    if host is None or not isinstance(identifier, str) or not identifier:
        return None
    return {"type": "tool_call", "id": identifier, "name": host,
            "input": dict(arguments) if isinstance(arguments, dict) else {}}


def _runaway(tail):
    """The repeated unit when ``tail`` is one short unit across the whole span, else ""."""
    if len(tail) < _RUNAWAY_SPAN:
        return ""
    tail = tail[-_RUNAWAY_SPAN:]
    period = next((period for period in range(1, _RUNAWAY_PERIOD + 1)
                   if tail[period:] == tail[:-period]), 0)
    if not period:
        return ""
    unit = tail[-period:]
    if "\n" in unit.rstrip("\n"):
        # Rotate to a line start so "</br>\n" does not read as ">\n</br".
        cut = unit.index("\n") + 1
        unit = unit[cut:] + unit[:cut]
    return unit


def _usage(result):
    usage = result.get("usage") or {}
    if type(usage.get("inputTokens")) is not int or type(usage.get("outputTokens")) is not int:
        return None
    counts = {"input_tokens": usage["inputTokens"], "output_tokens": usage["outputTokens"]}
    cached = usage.get("cachedReadTokens")
    if type(cached) is int and 0 <= cached <= counts["input_tokens"]:
        counts["input_tokens"] -= cached
        counts["cache_read_input_tokens"] = cached
    return {"type": "usage", "usage": counts}


def _read_prompt(session, session_id, prompt_id, plan, deadline, *, bridge=None, hold=None, state=None, watch=None):
    """Stream one leg of an outstanding ACP prompt.

    Without ``bridge`` the first host call ends the step: the list-only server
    would refuse it, so the host runs it and the next step replays. With a
    bridge the calls are approved, the server forwards them to the hub, and
    once every announced call is waiting on the bridge the leg hands them to
    the host and leaves the prompt open for their results. Calls announced
    but not yet at the bridge wait on ``state.queued`` for a later leg, in
    case Vibe runs a step's calls one at a time (devin 3000.16 does, and
    waiting for all of them deadlocked a Team, 9 Dec 2026).
    """
    names = _vibe_names(plan["toolset"])
    host_calls = dict(state.queued) if bridge and state is not None else {}
    executing = []
    last_call = 0.0
    tail, checked = "", 0
    while (remaining := deadline - time.monotonic()) > 0 and not session._eof:
        for item in session.events(timeout=min(0.2 if bridge else 1, remaining)):
            if not isinstance(item, dict):
                continue
            if "method" in item and "id" in item:
                if item.get("method") == _PERMISSION and host_calls:
                    last_call = time.monotonic()
                _answer_inbound(session, item, host_calls)
            elif item.get("id") == prompt_id:
                result = _result(item)
                if usage := _usage(result):
                    yield usage
                reason = result.get("stopReason")
                if reason == "cancelled":
                    raise VibeError("Vibe cancelled the request.")
                if host_calls:
                    yield {"type": "error", "message": "Vibe finished before Provider Hub could confirm its waiting host call."}
                    return
                if state is not None:
                    state.queued = {}
                yield {"type": "message_stop", "stop_reason": "max_tokens" if reason == "max_tokens" else "end_turn"}
                return
            elif item.get("method") == "session/update":
                params = item.get("params") or {}
                if params.get("sessionId") != session_id:
                    continue
                update = params.get("update") or {}
                kind = update.get("sessionUpdate")
                identifier = update.get("toolCallId")
                if bridge and kind == "tool_call_update" and identifier in host_calls:
                    if update.get("status") == "in_progress":
                        executing.append(identifier)
                    elif update.get("status") in {"completed", "failed"}:
                        host_calls.pop(identifier)  # settled without reaching Provider Hub
                    continue
                if kind == "tool_call":
                    call = _host_call(update, names)
                    if call is None:
                        continue  # search_tool_functions, compaction, checkpoints, a denied native
                    if not bridge:
                        yield call
                        yield {"type": "message_stop", "stop_reason": "tool_use"}
                        return
                    if len(host_calls) >= MAX_CALLS_PER_TURN or call["id"] in host_calls:
                        yield {"type": "error", "message": "Vibe sent an invalid host tool batch."}
                        return
                    host_calls[call["id"]] = call
                    last_call = time.monotonic()
                    continue
                kind = {"agent_message_chunk": "text_delta", "agent_thought_chunk": "thinking_delta"}.get(kind)
                block = update.get("content")
                text = block.get("text") if kind and isinstance(block, dict) else None
                if not isinstance(text, str) or not text:
                    continue
                if kind == "text_delta":
                    tail = (tail + text)[-_RUNAWAY_SPAN:]
                    checked += len(text)
                    if checked >= 256:
                        checked = 0
                        if unit := _runaway(tail):
                            yield {"type": "error", "code": "vibe_runaway_output", "message": (
                                "Vibe's reply degenerated into the same short text repeated "
                                f"({json.dumps(unit.strip() or unit)}), so Provider Hub stopped it before any of it was "
                                "used. Write the reply normally, without repeated filler.")}
                            return
                yield {"type": kind, "text": text}
        if watch is not None:
            for text in watch.poll():
                yield {"type": "status", "text": text}
        if bridge and host_calls:
            status, arrived = bridge.bind_arrived(host_calls, executing)
            if status == "conflict":
                yield {"type": "error", "message": "Vibe's MCP call did not match its ACP announcement."}
                return
            if status == "ready" and time.monotonic() - last_call >= _LIVE_QUIET_SECONDS \
                    and session.returncode is None:
                handed = {identifier: call for identifier, call in host_calls.items() if identifier in arrived}
                if state is not None:
                    state.queued = {identifier: call for identifier, call in host_calls.items()
                                    if identifier not in arrived}
                hold(handed)
                yield from handed.values()
                yield {"type": "message_stop", "stop_reason": "tool_use"}
                return
    if deadline - time.monotonic() <= 0:
        try:
            session.notify("session/cancel", {"sessionId": session_id})
        except Exception:  # noqa: BLE001 - the child is torn down next anyway
            pass
    raise VibeError("Vibe closed the session or did not finish before the request deadline.")


# ---------------------------------------------------------------------------
# Live sessions (Chat): one Vibe process across host calls
# ---------------------------------------------------------------------------


@dataclass
class _PromptState:
    stderr_handle: Any
    session_id: str = ""
    prompt_id: int = 0
    #: Announced, approved host calls not yet at the bridge; a later leg hands them over.
    queued: dict = field(default_factory=dict)
    retry_watch: Any = None
    #: The outstanding prompt already answered (seen while checking for a moved-on prompt).
    settled: bool = False

    def next_leg(self):
        # ACP keeps the same outstanding prompt id through each result batch.
        pass


def _interrupt(session):
    if session.returncode is None and session.process is not None:
        try:
            session.process.terminate()
        except OSError:
            pass


_POOL = SessionPool(cli_live_session.dispose, capacity=16, idle_ttl=0, pending_ttl=900, label="Vibe")
atexit.register(_POOL.close)


def _spawn_live(request, plan, deadline, spawner):
    binary = _binary()
    if not binary:
        raise VibeError("Install Mistral Vibe (vibe-acp), then sign in and refresh Mistral's models.")
    # Short explicit root because macOS's default TMPDIR can exhaust sun_path.
    root = Path(tempfile.mkdtemp(prefix="ph-vibe-", dir="/tmp"))
    toolset = plan["toolset"]
    bridge = live = None
    try:
        bridge = HostCallBridge(root, lambda served: toolset.host_name(_HOST_PREFIX + served))
        env, workspace = _prepare(request.get("config_dir"), root, max_tokens=request.get("max_tokens"),
                                  tools_path=toolset.write(root, bridge=bridge))
        state = _PromptState(tempfile.TemporaryFile(mode="w+", encoding="utf-8"),
                             retry_watch=_RetryWatch(root) if request.get("chat_status_events") else None)
        session = StdioSession([binary], cwd=str(workspace), env=env, spawner=spawner, stderr=state.stderr_handle,
                               timeout=min(20, max(0.01, deadline - time.monotonic())))
        live = cli_live_session.LiveSession(session, str(root), bridge, state, interrupt=_interrupt)
        opened = _open(session, workspace)
        state.session_id = _configure(session, opened, request)
        state.prompt_id = _send(session, state.session_id, plan["prompt"])
        return live
    except BaseException:
        if live is not None:
            live.close()
        else:
            if bridge is not None:
                bridge.close()
            shutil.rmtree(root, ignore_errors=True)
        raise


#: Session updates that say nothing about the waiting host calls.
_QUIET_UPDATES = frozenset({"usage_update", "available_commands_update", "session_info_update",
                            "config_option_update", "current_mode_update"})


def _moved_on(live) -> bool:
    """Whether the waiting Vibe prompt did anything while the host ran its calls.

    Vibe reaches MCP tools only from a run_typescript program, and a program
    has a fixed 60 s budget (vibe-acp 3.1.4 hard-codes max_elapsed_ms=60_000;
    no setting changes it). A host call that outlasts it, such as one waiting
    on the user's approval or a long build, is reported to the model as
    cancelled while the host still runs it, and the MCP call is left open, so
    delivering the result would look fine. The model reads "cancelled" and
    retries (live probe, 8 Dec 2026: a 75 s wait made Mistral re-issue the
    read). Anything other than a quiet update on the stream means the prompt
    moved on, and the caller replays the conversation, real result included,
    into a fresh process.
    """
    session_id = live.state.session_id
    for item in live.session.events(timeout=0.1):
        if not isinstance(item, dict):
            continue
        if "method" in item and "id" in item:
            # Never left unanswered: the prompt is redirected or replaced next.
            _answer_inbound(live.session, item)
            return True
        if "id" in item and item["id"] == getattr(live.state, "prompt_id", None):
            live.state.settled = True
            return True
        if item.get("method") != "session/update":
            return True
        params = item.get("params") or {}
        if params.get("sessionId") == session_id and \
                (params.get("update") or {}).get("sessionUpdate") not in _QUIET_UPDATES:
            return True
    return bool(getattr(live.session, "_eof", False))


def _delta(lease, history):
    """How ``history`` continues the lease's Vibe process, or None.

    A completed prompt takes a follow-up prompt; a pending handoff takes its
    results (a dict), or, when new user text follows them, a redirect (a list
    of messages, see :func:`_steered`).
    """
    if lease.pending.get("completed"):
        return completed_delta(lease, history)
    return cli_live_session.continuation(lease, history, images=False) or _steered(lease, history)


def _steered(lease, history, *, need_text=True):
    """The handoff's results plus the user text after them, as messages for a new prompt.

    vibe-acp 3.1.4 has no ACP steer, and a second session/prompt while one is
    open fails ("A turn is already running"). Team input after a waiting call
    is routine: a user steer, a teammate's team_call, or the next
    contribution's lead after team_status(waiting) all arrive as user text
    behind the results. Refusing them started a fresh Vibe process that
    re-read the transcript and re-discovered its tools between every peer
    contribution (Team chat 5777a47c, 15 Dec 2026). The caller instead
    cancels the waiting prompt and sends these messages, results first, as
    the next prompt to the same process. The results travel as text, so the
    user's words never become a tool result. Images fall back to a replay.
    """
    pending = lease.pending
    if not pending or "prefix" not in pending or not isinstance(history, list):
        return None
    blocks = history_blocks(history)
    count = pending["prefix_count"]
    if len(blocks) <= count or digest(blocks[:count]) != pending["prefix"]:
        return None
    calls = pending["calls"]
    made, results, text = set(), set(), False
    suffix = []
    for role, block in blocks[count:]:
        if not isinstance(block, dict):
            return None
        kind = block.get("type")
        if role == "assistant":
            if suffix:
                return None
            if kind == "tool_use":
                identifier = block.get("id")
                call = calls.get(identifier)
                if call is None or identifier in made or block.get("name") != call["name"]:
                    return None
                made.add(identifier)
            elif kind not in {"text", "thinking"}:
                return None
            continue
        if role != "user":
            return None
        if kind == "tool_result":
            identifier = block.get("tool_use_id")
            if identifier not in calls or identifier in results or \
                    cli_live_session.mcp_result(block, images=False) is None:
                return None
            results.add(identifier)
        elif kind == "text" and isinstance(block.get("text"), str):
            text = text or bool(block["text"].strip())
        else:
            return None
        suffix.append({"role": "user", "content": [block]})
    if made != set(calls) or results != set(calls) or need_text and not text:
        return None
    return suffix


#: How long a cancelled Vibe prompt may take to settle before the process is replaced.
_REDIRECT_SECONDS = 15
_SUPERSEDED = {"isError": True, "content": [{"type": "text", "text": (
    "Superseded: new input from the host arrived. The result follows in the next prompt.")}]}


def _redirect(live, calls, deadline) -> bool:
    """End the waiting prompt so the same process can take a new one; False means replay.

    Nothing the model asks for meanwhile runs: permission requests are
    refused, and the bridge holds no call afterwards, so a later handoff
    starts clean.
    """
    state, session = live.state, live.session
    if state.queued or live.returncode is not None:
        return False
    settled, state.settled = state.settled, False
    if not settled:
        try:
            session.notify("session/cancel", {"sessionId": state.session_id})
        except Exception:  # noqa: BLE001 - a dead pipe means replay
            return False
    limit = min(deadline, time.monotonic() + _REDIRECT_SECONDS)
    while not settled and time.monotonic() < limit and not getattr(session, "_eof", False):
        for item in session.events(timeout=min(0.2, max(0.01, limit - time.monotonic()))):
            if not isinstance(item, dict):
                continue
            if "method" in item and "id" in item:
                _answer_inbound(session, item)
            elif item.get("id") == state.prompt_id:
                if not isinstance(item.get("result"), dict):
                    return False
                settled = True
                break
    if not settled:
        return False
    # The cancelled program dropped its MCP calls; release their sockets.
    for identifier in calls:
        live.bridge.deliver(identifier, _SUPERSEDED)
    return live.bridge.check({}) == "ready" and live.returncode is None


def _live_turn(request, plan, pool, *, timeout, spawner):
    history = without_reasoning(request["history"])
    prefix = history_blocks(history)
    key = digest((conversation_scope(request), request.get("connection"), request.get("config_dir"),
                  request["model"], request.get("effort"), request.get("thinking"), request.get("max_tokens"),
                  request.get("system"), plan["tools"], plan["tool_choice"]))
    deadline = time.monotonic() + timeout
    lease, reuse = pool.acquire(key, match=lambda entry: _delta(entry, history) is not None,
                                timeout=timeout, request_key=digest((key, prefix)))
    timing = plan.get("timing")
    try:
        if reuse == "resumed":
            live = lease.session
            completed = lease.pending.get("completed")
            calls = lease.pending.get("calls") or {}
            delta = _delta(lease, history)
            handoff = None if completed or isinstance(delta, list) else _steered(lease, history, need_text=False)
            lease.pending = None
            steered = not completed and isinstance(delta, list)
            if not completed and not steered and _moved_on(live):
                # Vibe gave up on the call (its 60 s program budget) while the
                # host still ran it, often behind a teammate's long command in
                # the workspace's tool gate. The same process takes the real
                # results as its next prompt rather than a cold replay.
                delta = handoff
                steered = delta is not None
                if not steered:
                    if timing:
                        timing.increment("vibe_live_replays")
                    return "replay"
                if timing:
                    timing.increment("vibe_live_redirects")
            if steered and not _redirect(live, calls, deadline):
                if timing:
                    timing.increment("vibe_live_replays")
                return "replay"
            if completed or steered:
                from cli_routes import _messages_for_cli
                messages, _ = _messages_for_cli(delta, None)
                live.state.prompt_id = _send(live.session, live.state.session_id,
                                             [{"type": "text", "text": render_prompt(messages, header=False)}])
            elif not live.resume(delta):
                if timing:
                    timing.increment("vibe_live_replays")
                return "replay"
            if timing:
                timing.label(reuse="resumed", continuation_kind=(
                                 "native_session" if completed else "steer" if steered else "tool_result"),
                             cli_pid=getattr(live.session.process, "pid", None))
        else:
            try:
                live = _spawn_live(request, plan, deadline, spawner)
            except HostBridgeError:
                return "replay"
            lease.session = live
            if timing:
                timing.label(reuse="cold")

        def hold(calls):
            lease.pending = {"calls": calls, "prefix": digest(prefix), "prefix_count": len(prefix)}

        receipt = Receipt()
        events = _read_prompt(live.session, live.state.session_id, live.state.prompt_id, plan, deadline,
                              bridge=live.bridge, hold=hold, state=live.state, watch=live.state.retry_watch)
        try:
            for event in events:
                if event.get("type") != "thinking_delta":
                    receipt.observe(event)
                if event.get("type") == "message_stop" and event.get("stop_reason") == "end_turn":
                    lease.pending = receipt.completed(history)
                yield event
        finally:
            events.close()
    finally:
        keep = bool(lease.pending) and (timing is None or timing.delivered)
        if not keep and lease.session is not None:
            lease.session.close()
        pool.release(lease, healthy=keep)


def run_turn(request, *, timeout=300, spawner=None, pool=None):
    deadline = time.monotonic() + timeout
    try:
        owner = pool if pool is not None else (_POOL if spawner is None else None)
        if (owner is not None and conversation_scope(request) and isinstance(request.get("history"), list)
                and request.get("tools")):
            plan = _plan(request, live=True)
            # A session that cannot take the results is closed and released,
            # so the second attempt starts a fresh live process from the
            # whole conversation; only a bridge failure falls back further.
            for _attempt in range(2):
                remaining = max(0.01, deadline - time.monotonic())
                if (yield from _live_turn(request, plan, owner, timeout=remaining, spawner=spawner)) != "replay":
                    return
        plan = _plan(request)
        with _session(request.get("config_dir"), min(max(0.01, deadline - time.monotonic()), 20), spawner,
                      max_tokens=request.get("max_tokens"), toolset=plan["toolset"]) as (session, opened, _root):
            session_id = _configure(session, opened, request)
            prompt_id = _send(session, session_id, plan["prompt"])
            yield from _read_prompt(session, session_id, prompt_id, plan, deadline,
                                    watch=_RetryWatch(_root) if request.get("chat_status_events") else None)
    except (CliSessionError, VibeError, OSError, UnicodeError) as exc:
        yield {"type": "error", "message": str(exc) if isinstance(exc, VibeError)
               else "The Vibe ACP session closed before completing the request."}
