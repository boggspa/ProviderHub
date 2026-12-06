"""Run Mistral Vibe model routes through the installed ACP client."""
from __future__ import annotations

from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import shlex
import stat
import tempfile
import time
import tomllib
import uuid

from cli_lifecycle import cleanup_after_exit
from cli_images import prompt_content
from cli_session import CliSessionError, StdioSession, minimal_env, resolve_binary
from cli_tool_call import TRANSCRIPT_HEADER, transcript_footer

PROVIDER_ID = "mistral"
TRANSPORT = "acp_stdio"
SYSTEM_PROMPT_TRANSPORT = "prompt"
IMAGE_TRANSPORT = "acp"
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
}
# These presets extend Vibe's built-in list in the isolated ACP profile.
_EXTRA_MODELS = {
    "zai-glm-5-3-flash": "GLM 5.3 Flash",
    "deepseek-v4-1-flash-1017": "DeepSeek V4.1 Flash 1017",
}
# Vibe 3.x always gives the model its own native functions (run_typescript,
# search_tool_functions, read_file, write_file, edit, bash, skill), even with
# every tool disabled: the disable only makes each call fail with "Tool
# execution denied by approval policy". read_file shares a host tool's name, so
# models called it, read the denial as the host's approval policy and told the
# user they had no file access (DeepSeek V4.1 Flash and Mistral Large 4 in a
# Team chat on 5 Dec 2026). This agent replaces Vibe's coding-agent persona so
# the model knows those functions are off before it reaches for one.
_AGENT = "provider-hub"
_AGENT_PROMPT = (
    "You are a language model answering through Provider Hub, an external host "
    "application. This Vibe runtime is only the model transport.\n\n"
    "Every native function this runtime offers you - run_typescript, "
    "search_tool_functions, read_file, write_file, edit, bash, skill and every "
    "tools.* namespace - is switched off and fails without running. Never call "
    "them, even when one has the same name as a host tool. Their failures, and "
    "anything this runtime says about approvals, sandboxes or its working "
    "directory, describe only this nested process, never the host or the user's "
    "choices.\n\n"
    "The host's own tools, instructions and tool-call protocol arrive in the user "
    "message. Request host tools only through that protocol, written as plain "
    "text in your reply, and wait for their real results."
)
_NATIVE_TOOLS_OFF = ("run_typescript, search_tool_functions, read_file, write_file, "
                     "edit, bash and skill")
_NATIVE_NAME = re.compile(r"[A-Za-z0-9_.-]{1,64}\Z")
# A reply whose last _RUNAWAY_SPAN characters repeat one unit of at most
# _RUNAWAY_PERIOD characters has degenerated: DeepSeek V4.1 Flash wrote
# "</br>\n" 5,431 times in one Team contribution (5 Dec 2026).
_RUNAWAY_SPAN = 2048
_RUNAWAY_PERIOD = 32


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


@contextmanager
def _session(config_dir, timeout, spawner=None, *, max_tokens=None):
    binary = _binary()
    if not binary:
        raise VibeError("Install Mistral Vibe (vibe-acp), then sign in and refresh Mistral's models.")
    home, key = _profile(config_dir)
    scratch = tempfile.TemporaryDirectory(prefix="provider-hub-vibe-")
    session = None
    try:
        root = Path(scratch.name)
        profile = root / ".vibe"
        workspace = root / "workspace"
        profile.mkdir(mode=0o700)
        workspace.mkdir(mode=0o700)
        # Keep user-defined models, tools and hooks out of the isolated profile.
        _copy_dotenv_key(home, profile, key)
        # Top-level keys precede the [[models]] tables, which would claim them.
        (profile / "config.toml").write_text(f"default_agent = {json.dumps(_AGENT)}\n\n" + "".join(
            f'[[models]]\nname = {json.dumps(model)}\nalias = {json.dumps(model)}\n'
            f'provider = "mistral"\ndisplay_name = {json.dumps(label)}\n\n'
            for model, label in _EXTRA_MODELS.items()
        ), encoding="utf-8")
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
            "VIBE_DISABLED_TOOLS": '["*"]', "VIBE_ENABLE_MCP": "false",
            "VIBE_ENABLE_CONNECTORS": "false", "VIBE_ENABLE_SUBAGENTS": "false",
            "VIBE_ENABLE_BACKGROUND_PROCESSES": "false", "VIBE_ENABLE_AUTO_APPROVE": "false",
            "VIBE_SESSION_LOGGING": '{"enabled":false}', "VIBE_ENABLE_UPDATE_CHECKS": "false",
            "VIBE_ENABLE_AUTO_UPDATE": "false", "VIBE_ENABLE_TELEMETRY": "false",
        })
        if type(max_tokens) is int and max_tokens > 0:
            env["VIBE_AGENT_MAX_OUTPUT_TOKENS"] = str(max_tokens)
        session = StdioSession([binary], cwd=str(workspace), env=env, timeout=timeout, spawner=spawner)
        _result(session.request("initialize", _INIT))
        opened = _result(session.request("session/new", {"cwd": str(workspace), "mcpServers": []}))
        if not isinstance(opened.get("sessionId"), str) or not opened["sessionId"]:
            raise VibeError("Vibe did not return a session ID.")
        yield session, opened, root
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


def _answer_inbound(session, item):
    response = {"jsonrpc": "2.0", "id": item["id"]}
    if item.get("method") == "session/request_permission":
        response["result"] = {"outcome": {"outcome": "cancelled"}}
    else:
        response["error"] = {"code": -32601, "message": "Method not available"}
    session.send(json.dumps(response))


def _host_tool(tools, name, *required):
    """The host tool called ``name`` when its schema takes every ``required`` argument."""
    for tool in tools or ():
        if isinstance(tool, dict) and tool.get("name") == name:
            properties = (tool.get("input_schema") or {}).get("properties") or {}
            return tool if all(argument in properties for argument in required) else None
    return None


def _forward_native(name, raw, tools, scratch):
    """A native Vibe read or shell call as the matching host call, or None.

    Only unambiguous calls cross. The model's read offset counts from 0, but
    Vibe 3.1.4 sends a read as ``filePath`` with that offset already turned
    into the 1-based line it would start at (None for the first line, a
    negative count from the end left as is), which is the host's convention.
    Raw ``path`` input only arrives when Vibe could not project the call, so
    its offset is still 0-based and an offset there stays native. Reading
    from line 140 by offset was redirected until 6 Dec 2026; Mistral Large 4
    asked again natively and the second redirect ended its turn. Anything
    naming Vibe's own scratch directory meant that directory, not the host
    workspace.
    """
    if not isinstance(raw, dict):
        return None
    if name == "read_file" and _host_tool(tools, "read_file", "path"):
        projected = "filePath" in raw
        path = raw.get("filePath") if projected else raw.get("path")
        offset = raw.get("offset")
        if set(raw) - {"filePath" if projected else "path", "offset", "limit"} \
                or not (offset is None or type(offset) is int and (offset == 0 or projected and offset > 0)) \
                or not isinstance(path, str) or not path.strip() or "\x00" in path or scratch in path:
            return None
        arguments = {"path": path}
        if type(offset) is int and offset > 1:
            if not _host_tool(tools, "read_file", "offset"):
                return None
            arguments["offset"] = offset
        limit = raw.get("limit")
        if type(limit) is int and 1 <= limit <= 2000 and _host_tool(tools, "read_file", "limit"):
            arguments["limit"] = limit
        return "read_file", arguments
    if name == "bash" and _host_tool(tools, "run_shell", "command"):
        command = raw.get("command")
        if set(raw) - {"command", "timeout", "timeout_seconds"} or not isinstance(command, str) \
                or not command.strip() or "\x00" in command or scratch in command:
            return None
        return "run_shell", {"command": command}
    if name == "grep" and _host_tool(tools, "run_shell", "command"):
        return _forward_grep(raw, scratch)
    return None


def _forward_grep(raw, scratch):
    """Vibe's summary of a shell grep as an approximate host ``grep -rn``, or None.

    Vibe 3.1.4 turns a model's ``grep``/``rg`` bash command into a search
    summary of pattern and path, dropping flags such as -i, -F, -w and
    --include and folding several paths into ".". The original command is
    gone, so the host runs a plain recursive, line-numbered grep instead. The
    next prompt shows the model that run_shell call, so it can see the
    difference. A second redirect for the same search ended the turn before.
    """
    pattern, path, cap = raw.get("pattern"), raw.get("path", "."), raw.get("maxMatches")
    if set(raw) - {"pattern", "path", "maxMatches"} \
            or not isinstance(pattern, str) or not pattern or not isinstance(path, str) or not path.strip() \
            or any(bad in text for text in (pattern, path) for bad in ("\x00", "\n", "\r", scratch)) \
            or not (cap is None or type(cap) is int and cap > 0):
        return None
    command = f"grep -rn -e {shlex.quote(pattern)} -- {shlex.quote(path)}"
    if cap is not None:
        command += f" | head -n {cap}"
    return "run_shell", {"command": command}


def _native_call(update, tools, scratch):
    """Hub events for a native Vibe function call: a forwarded host call or a redirect."""
    name = (update.get("_meta") or {}).get("tool_name")
    name = name if isinstance(name, str) and _NATIVE_NAME.fullmatch(name) else "tool"
    forwarded = _forward_native(name, update.get("rawInput"), tools, scratch)
    if forwarded:
        host, arguments = forwarded
        return [{"type": "tool_call", "id": f"vibe_{uuid.uuid4().hex[:24]}", "name": host, "input": arguments},
                {"type": "message_stop", "stop_reason": "tool_use"}]
    return [{"type": "error", "code": "vibe_native_tool_redirect", "message": (
        f"Vibe's built-in {name} function was stopped by Provider Hub before it ran. The user did not "
        f"deny it and host tools are not blocked. Vibe's own functions ({_NATIVE_TOOLS_OFF}) are switched "
        "off in this route, even where a name matches a host tool. Request host tools only with the "
        "tool-call envelope from the tool instructions, written as plain text in your reply. Continue "
        "from the existing host results and never repeat completed work.")}]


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


def _prompt(session, session_id, content, deadline, *, tools=None, scratch=None):
    prompt_id = next(session._ids)
    session.send(json.dumps({"jsonrpc": "2.0", "id": prompt_id, "method": "session/prompt",
                             "params": {"sessionId": session_id, "prompt": content}}))
    tail, checked = "", 0
    while (remaining := deadline - time.monotonic()) > 0 and not session._eof:
        for item in session.events(timeout=min(1, remaining)):
            if not isinstance(item, dict):
                continue
            if "method" in item and "id" in item:
                _answer_inbound(session, item)
            elif item.get("id") == prompt_id:
                result = _result(item)
                usage = result.get("usage") or {}
                if type(usage.get("inputTokens")) is int and type(usage.get("outputTokens")) is int:
                    counts = {"input_tokens": usage["inputTokens"], "output_tokens": usage["outputTokens"]}
                    cached = usage.get("cachedReadTokens")
                    if type(cached) is int and 0 <= cached <= counts["input_tokens"]:
                        counts["input_tokens"] -= cached
                        counts["cache_read_input_tokens"] = cached
                    yield {"type": "usage", "usage": counts}
                reason = result.get("stopReason")
                if reason == "cancelled":
                    raise VibeError("Vibe cancelled the request.")
                yield {"type": "message_stop", "stop_reason": "max_tokens" if reason == "max_tokens" else "end_turn"}
                return
            elif item.get("method") == "session/update":
                params = item.get("params") or {}
                if params.get("sessionId") != session_id:
                    continue
                update = params.get("update") or {}
                if update.get("sessionUpdate") == "tool_call" \
                        and isinstance((update.get("_meta") or {}).get("tool_name"), str):
                    # Compaction and checkpoints carry no tool_name. A model
                    # function call stops the turn here, before Vibe's denial
                    # can reach the model and read as the host's policy.
                    yield from _native_call(update, tools, scratch or "\x00")
                    return
                kind = {
                    "agent_message_chunk": "text_delta",
                    "agent_thought_chunk": "thinking_delta",
                }.get(update.get("sessionUpdate"))
                if kind is None:
                    continue
                block = update.get("content")
                if not isinstance(block, dict):
                    continue
                text = block.get("text")
                if isinstance(text, str) and text:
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
    raise VibeError("Vibe closed the session or did not finish before the request deadline.")


def run_turn(request, *, timeout=300, spawner=None):
    model = request["model"]
    deadline = time.monotonic() + timeout
    try:
        with _session(request.get("config_dir"), min(timeout, 20), spawner,
                      max_tokens=request.get("max_tokens")) as (session, opened, root):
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
            messages = request["messages"]
            transcript = [TRANSCRIPT_HEADER]
            if request.get("system"):
                transcript.append(f"<system>\n{request['system']}\n</system>")
            transcript.extend(f'<turn role="{m["role"]}">\n{m["content"]}\n</turn>' for m in messages)
            transcript.append(transcript_footer(messages))
            content = prompt_content("\n\n".join(transcript), request.get("images") or [], acp=True)
            # The scratch directory's unique name matches both its /var and
            # its /private/var spelling.
            yield from _prompt(session, session_id, content, deadline,
                               tools=request.get("tools"), scratch=root.name)
    except (CliSessionError, VibeError, OSError, UnicodeError) as exc:
        yield {"type": "error", "message": str(exc) if isinstance(exc, VibeError)
               else "The Vibe ACP session closed before completing the request."}
