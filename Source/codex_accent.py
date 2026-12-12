"""Codex provider accents for pickers, activity and sidebar spinners.

The ChatGPT desktop app paints its model picker's power slider with
app-wide design tokens (``--color-chart-blue`` up to 26.1103; the slider's
fill ``--color-accent`` and its title ``--color-text-accent`` since 26.1106);
its model records carry no
colour, and it offers no per-model theming hook. This module gives Hub and
native Codex models their accents without touching the app bundle: the app is started
as a child of the worker with Chromium's ``--remote-debugging-pipe`` switch,
and a small watcher script is injected into its windows over that pipe.

The pipe is a pair of file descriptors only this helper holds, so nothing
listens on a port. The watcher reads the app's model labels and child-panel
headers and sets CSS custom properties on the picker and conversation panes.
Sidebar spinners receive their owning root task's accent from bounded,
read-only queries of Codex's local model and spawn-edge metadata.
Ultra, which the app paints with its
purple token, takes a more saturated cut of the same provider hue instead;
native Codex keeps #705AFF. Its word gets a shimmer sweep in both cases.
With the Codex tab's banner switch on,
the same stylesheet also hides the app's ChatGPT usage banners, the
server-sent ones (the referral upsell among them) included. With its
composer switch on, the watcher also keeps the composer's send button usable
for hub routes once the ChatGPT plan's usage is exhausted: the app decodes
the plan's usage status through the global ``JSON.parse``, and the watcher
reports the core limit as still allowing sends.

The pipe is also the app's lifeline: Electron quits when it closes. So the
helper ignores termination signals, never lets a failed status write or a
malformed message end it, and hands the app a launch-services-like
environment and detached stdio so nothing of the hub's reaches it.
"""
from __future__ import annotations

import fcntl
import json
import math
import os
import plistlib
import re
import select
import signal
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

from codex_catalogue import project_codex

PROPERTY = "--color-chart-blue"
# ChatGPT 26.1106 moved the power slider's fill to the app's accent token
# and its effort title (and the Fast toggle) to the accent's text token.
# The picker sets these beside PROPERTY so older and newer builds both tint.
PICKER_PROPERTIES = ("--color-accent", "--color-text-accent")
NATIVE_CODEX_ACCENT = "#705AFF"
_HEX = re.compile(r"^#[0-9A-Fa-f]{6}$")
THEME_ATTRIBUTE = "data-provider-hub-theme"
ACCENT_PROPERTY = "--provider-hub-accent"
# The activity shimmer's gray takes the model's hue: its base colour becomes
# the app's own gray, at its own lightness, with this much OKLCH chroma in
# the accent's hue, which the watcher publishes on the root in degrees. An
# accent with less chroma than the floor is a gray itself and lends none.
HUE_PROPERTY = "--provider-hub-hue"
SHIMMER_CHROMA = "0.07"
SHIMMER_HUE_FLOOR = 0.03
# The app's loading shimmer. This is the Codex chrome around the transcript
# — a task row's meta cell while it loads, a subagent row's status, the
# composer's permissions pill while its options arrive — and not the running
# turn's own labels, which shimmer through a hashed CSS module instead.
# ChatGPT 26.1111's running tool labels use the cadenced shimmer, a hashed
# CSS-module class ("cadencedShimmer-<hash>", the sweep and highlight spans
# are "cadencedShimmerSweep-"/"-Highlight-" and do not match the dash form)
# that derives its tones from the same --loading-shimmer-foreground knob.
ACTIVITY_SHIMMER = ':is(.loading-shimmer-pure-text,.loading-shimmer,[class*="cadencedShimmer-"])'
# The glyph that leads a settled tool-call row ("Ran commands", "Read files,
# ran commands") takes the accent too. That row keeps no shimmer once the
# call lands, so it is found by the two names the app wrote by hand: the
# header is a Tailwind *named group*, which the app's own stylesheet leans on
# for its hover and focus states, and the glyph inside it is handed to a
# lone display:contents slot. That slot's class pair occurs twice in the
# whole bundle, and both are this slot.
ACTIVITY_HEADER = '[class~="group/activity-header"]'
ACTIVITY_SLOT = 'span[class~="contents"]'
# Desktop has placed the muted grey on either the glyph or its slot. Keep
# explicitly coloured glyphs in the latter slot out of the override.
ACTIVITY_GLYPH_GREY = "text-text/60"
# ChatGPT 26.1111 dropped the slot: each tool renders its own icon, an svg
# with "shrink-0 text-text/60", as the first child of the row's label span
# (an inline-flex span directly inside the header). Seen in the bundle's
# renderAgentActivityIcon callbacks and the label component they feed.
ACTIVITY_ICON = "shrink-0"
# ChatGPT 26.1111 (bundle 461952 hFwT, 248411 umSm) moved the built-in tool
# rows' grey off the glyph: exec/read/search/edit icons are bare svgs
# ("shrink-0" or "icon-xs shrink-0", no colour class) and the grey is a
# "text-tertiary" wrapper the icon crossfade component draws around them, a
# `span.contents` when settled or an `span.inline-grid` while an alternate
# animation can play. The wrapper sits first in the label span directly
# under the header, so the wrapper itself is painted and the icon inherits.
ACTIVITY_WRAPPER_GREY = "text-tertiary"
ACTIVITY_WRAPPER = (f':is(span[class~="contents"],span[class~="inline-grid"])'
                    f'[class~="{ACTIVITY_WRAPPER_GREY}"]')
# ChatGPT 26.1120 (bundle 407859: EtR0 b/L, gSvk B, IgqH Z) draws a group's
# header ("Explored 4 files, ran 2 commands") with the same wrapper, three
# spans down: label span > summary span > icon row > wrapper. Some tools'
# icons also keep a grey of their own inside the wrapper (dynamic tools'
# "shrink-0 text-text/60", "icon-xs shrink-0 text-secondary", an app's
# "shrink-0 text-tertiary" fallback), which an inherited accent cannot beat.
ACTIVITY_WRAPPED_GREYS = ("text-text/60", "text-secondary", "text-tertiary")
# These are the app shell's authored tab hooks, shared by right and bottom
# panels. Tab IDs distinguish conversation panes from browser/file tabs;
# the main composer lives outside all such panels.
TAB_PANEL_SELECTOR = '[role="tabpanel"][data-app-shell-tab-panel-controller]'
CHILD_PANEL_SELECTOR = (TAB_PANEL_SELECTOR + ':is([data-tab-id^="sidechat:"],'
                        '[data-tab-id^="sidechat-loading:"],[data-tab-id^="subagents:"])')
# The selected subagent's header has no composer when it is read-only. Its
# trailing metadata span shows the model and optional localised effort.
# These layout utilities come from the shared subagent header component,
# not hashed module names or the user's transcript text.
SUBAGENT_MODEL_SELECTOR = ('div[class~="h-12"][class~="border-b"][class~="border-strong"]'
                           ' > span[class~="max-w-1/2"][class~="text-tertiary"]')
# The current shell renders subagent-detail through headerRows. Its metadata
# span remains distinctive, but the header no longer owns a border or height.
SUBAGENT_DETAIL_SELECTOR = ('div[class~="h-full"][class~="items-center"][class~="px-4"]'
                            ' > span[class~="max-w-1/2"][class~="text-tertiary"]'
                            '[class~="select-none"]')
# Authored sidebar action hooks, observed in ChatGPT 26.917.62051. The row
# key is local:<thread UUID>; a remote host may use the same key, so its host
# and kind must agree before consulting the local database.
SIDEBAR_ROW = "data-app-action-sidebar-thread-row"
SIDEBAR_ID = "data-app-action-sidebar-thread-id"
SIDEBAR_HOST = "data-app-action-sidebar-thread-host-id"
SIDEBAR_KIND = "data-app-action-sidebar-thread-kind"
SIDEBAR_MARK = "data-provider-hub-sidebar"
SIDEBAR_ACCENT_PROPERTY = "--provider-hub-sidebar-accent"
SIDEBAR_SPINNER = ('[role="status"][class~="text-text/70"] > '
                   '[class~="motion-safe:animate-spin"] > svg')
_THREAD_ID = re.compile(r"^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$")
_SIDEBAR_LIMIT = 256
# Ultra: the app paints its top level (the popover's title, the slider's
# fill gradient, the pill's Ultra layer) with one purple token. On the
# picker and the pill that token is given the model's Ultra hue instead,
# and the elements carrying the word are marked for the sweep.
ULTRA_PROPERTY = "--color-chart-purple"
ULTRA_ACCENT_PROPERTY = "--provider-hub-ultra"
ULTRA_MARK = "data-provider-hub-ultra"
# The Ultra hue is the accent with its OKLCH chroma raised by this factor
# (clamped to the sRGB gamut) and its lightness moved away from the surface
# by this much: up on a dark theme, down on a light one. Many accents
# already sit at the gamut edge for their lightness, so the lightness step
# is what keeps "more intense" visible for every provider.
ULTRA_CHROMA_GAIN = 1.5
ULTRA_LIGHTNESS_SHIFT = 0.05
ULTRA_SWEEP = "3.2s"
# The ChatGPT usage banner ("You're out of Codex and Work usage", and the
# per-model "out of usage" variant) is the app's generic banner, an <aside>
# with utility classes only, no role and localised text. What both share is
# the gauge icon, whose path starts with this; nothing else in the app puts
# that icon inside an <aside>.
USAGE_BANNER_ICON = "M10.8343 12.0693"
# Server-sent usage banners (the usage status's `rate_limit_upsell`: "You're
# out of Codex and Work usage", the "Get 250 credits" referral upsell) carry
# the server's copy, and while sending is blocked the app draws them, like
# its own banners, in a recovery layout with no icon. That layout is shared
# with ChatGPT chat's hard-block notices, so the watcher marks the usage
# banners by the component that rendered them instead.
USAGE_MARK = "data-provider-hub-usage-banner"
_LAUNCH_SWITCH = "--remote-debugging-pipe"
_APP_ORIGIN = "app://-/"
_AUTO_ATTACH = {"autoAttach": True, "waitForDebuggerOnStart": False, "flatten": True}
# What launchd hands a LaunchServices launch, and nothing of the hub's own
# process: no provider keys, no NODE_OPTIONS, no ELECTRON_* or CODEX_* knobs.
_ENVIRONMENT_KEYS = ("HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TZ",
                     "__CF_USER_TEXT_ENCODING", "XPC_FLAGS", "XPC_SERVICE_NAME", "SSH_AUTH_SOCK", "SECURITYSESSIONID")
_LAUNCHD_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"


def accent_map(settings: dict, inventory: dict, *, by_route: bool = False) -> dict:
    """Composer label (or exact route) -> accent for every published model.

    Labels are the display names the hub itself projects into the Codex
    catalogue, so the watcher can match them exactly. Accents come from the
    projected catalogue's presentation, which already applies the hub's
    branding overrides and model brand rules (an Ollama-hosted Qwen keeps
    the Qwen hue). Child panel headers show routing IDs instead of composer
    labels, so their lookup uses the same presentation with ``by_route``.
    """
    entries = {entry.get("id"): entry for entry in inventory.get("models", []) if isinstance(entry, dict)}
    accents = {}
    for model in project_codex(settings, inventory)["models"]:
        presentation = (entries.get(model["slug"]) or {}).get("presentation") or {}
        colour = presentation.get("accent")
        if isinstance(colour, str) and _HEX.match(colour):
            accents[model["slug"] if by_route else model["display_name"]] = colour.upper()
    return accents


def route_label_map(settings: dict, inventory: dict) -> dict:
    """Catalogue slug -> composer label for every published model.

    ChatGPT 26.1120 names the selected model by slug on the composer pill
    and the picker (``data-model-selection-label``) while its visible name
    is rewritten (the "GPT-" prefix dropped), so the watcher resolves the
    slug to the label :func:`accent_map` keyed its colour by.
    """
    return {model["slug"]: model["display_name"] for model in project_codex(settings, inventory)["models"]
            if isinstance(model.get("slug"), str) and isinstance(model.get("display_name"), str)}


def native_codex_labels(inventory: dict, cache_path: Path | None = None) -> list[str]:
    """Native picker names, including models omitted from the Hub catalogue.

    The desktop can keep showing its first-party models beside Hub routes.
    Its own metadata cache supplies those names without an API call. Keep
    the Codex provider's inventory as a fallback when the cache is absent or
    being rewritten. Matching punctuation is handled by the watcher, since
    the UI renders e.g. ``GPT-6-Astra`` as ``GPT-6 Astra``.
    """
    labels = set()
    for entry in inventory.get("models", []):
        if not isinstance(entry, dict):
            continue
        route = entry.get("id")
        if not isinstance(route, str) or not route.startswith("codex/"):
            continue
        for label in (route.removeprefix("codex/"), entry.get("display_name"), entry.get("advertised_name")):
            if isinstance(label, str) and label.strip():
                labels.add(label.strip())
    try:
        payload = json.loads((cache_path or Path.home() / ".codex" / "models_cache.json").read_text(encoding="utf-8"))
        models = payload.get("models", []) if isinstance(payload, dict) else []
        if isinstance(models, list):
            for model in models:
                if not isinstance(model, dict):
                    continue
                for field in ("slug", "display_name"):
                    label = model.get(field)
                    if isinstance(label, str) and label.strip():
                        labels.add(label.strip())
    except (OSError, ValueError):
        pass
    return sorted(labels)


class SidebarAccents:
    """Read model/parent metadata for sidebar IDs, never transcripts or titles.

    Spawn edges are authoritative: a child uses its root parent's model even
    if the child runs through a different provider. Missing parents, cycles,
    unknown models, unavailable databases and schema drift leave stock grey.
    Reads are bounded and short-lived so this optional feature cannot hold up
    the worker which owns the desktop's lifetime.
    """

    def __init__(self, routes: dict, native_labels=(), config_home: Path | None = None):
        self.routes = {_label_key(key): value.upper() for key, value in routes.items()
                       if isinstance(value, str) and _HEX.fullmatch(value)}
        self.native = {re.sub(r"[-\s]+", " ", _label_key(label)) for label in native_labels}
        self.home = Path(config_home) if config_home is not None else Path(
            os.environ.get("CODEX_HOME", str(Path.home() / ".codex")))

    def __call__(self, identifiers) -> dict:
        if not isinstance(identifiers, list):
            return {}
        requested = {value for value in identifiers[:_SIDEBAR_LIMIT]
                     if isinstance(value, str) and _THREAD_ID.fullmatch(value)}
        if not requested:
            return {}
        connection = None
        try:
            candidates = [(int(match.group(1)), path) for path in self.home.glob("state_*.sqlite")
                          if (match := re.fullmatch(r"state_(\d+)\.sqlite", path.name))]
            if not candidates:
                return {}
            # Only the newest schema is authoritative; never fall back to a
            # stale older database if a future schema cannot be understood.
            database = max(candidates)[1].resolve()
            connection = sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=0.05)
            deadline = time.monotonic() + 0.2
            connection.set_progress_handler(lambda: int(time.monotonic() > deadline), 1000)
            connection.execute("BEGIN")
            records = {}
            pending = requested
            for _ in range(32):
                placeholders = ",".join("?" for _ in pending)
                rows = connection.execute(
                    "SELECT t.id, t.model, e.parent_thread_id FROM threads t "
                    "LEFT JOIN thread_spawn_edges e ON e.child_thread_id=t.id "
                    f"WHERE t.id IN ({placeholders})", tuple(pending)).fetchall()
                records.update({row[0]: (row[1], row[2]) for row in rows})
                pending = {parent for _, _, parent in rows if isinstance(parent, str)
                           and _THREAD_ID.fullmatch(parent) and parent not in records}
                if not pending:
                    break
            result = {}
            for identifier in requested:
                current, seen = identifier, set()
                while current in records and current not in seen:
                    seen.add(current)
                    model, parent = records[current]
                    if parent is not None:
                        current = parent
                        continue
                    if not isinstance(model, str):
                        break
                    key = _label_key(model)
                    colour = self.routes.get(key)
                    native_key = re.sub(r"[-\s]+", " ", key.removeprefix("codex/"))
                    if not colour and native_key in self.native:
                        colour = NATIVE_CODEX_ACCENT
                    if colour:
                        result[identifier] = colour
                    break
            return result
        except (OSError, sqlite3.Error):
            return {}
        finally:
            if connection is not None:
                connection.close()


class ChildAccents(SidebarAccents):
    """Resolve selected children by their own saved model, without spawn edges."""

    def __call__(self, identifiers) -> dict:
        if not isinstance(identifiers, list):
            return {}
        requested = {value for value in identifiers[:32]
                     if isinstance(value, str) and _THREAD_ID.fullmatch(value)}
        if not requested:
            return {}
        connection = None
        try:
            candidates = [(int(match.group(1)), path) for path in self.home.glob("state_*.sqlite")
                          if (match := re.fullmatch(r"state_(\d+)\.sqlite", path.name))]
            if not candidates:
                return {}
            database = max(candidates)[1].resolve()
            connection = sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=0.05)
            deadline = time.monotonic() + 0.2
            connection.set_progress_handler(lambda: int(time.monotonic() > deadline), 1000)
            placeholders = ",".join("?" for _ in requested)
            rows = connection.execute(f"SELECT id, model FROM threads WHERE id IN ({placeholders})",
                                      tuple(requested)).fetchall()
            result = {}
            for identifier, model in rows:
                if not isinstance(model, str):
                    continue
                key = _label_key(model)
                colour = self.routes.get(key)
                native_key = re.sub(r"[-\s]+", " ", key.removeprefix("codex/"))
                if not colour and native_key in self.native:
                    colour = NATIVE_CODEX_ACCENT
                if colour:
                    result[identifier] = colour
            return result
        except (OSError, sqlite3.Error):
            return {}
        finally:
            if connection is not None:
                connection.close()


def _srgb_to_oklch(colour: str) -> tuple[float, float, float]:
    channels = [int(colour[i:i + 2], 16) / 255 for i in (1, 3, 5)]
    r, g, b = (c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in channels)
    l = (0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b) ** (1 / 3)
    m = (0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b) ** (1 / 3)
    s = (0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b) ** (1 / 3)
    lightness = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
    a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
    b2 = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
    return lightness, math.hypot(a, b2), math.atan2(b2, a)


def _oklch_to_srgb(lightness: float, chroma: float, hue: float) -> tuple[float, float, float]:
    a, b = chroma * math.cos(hue), chroma * math.sin(hue)
    l = (lightness + 0.3963377774 * a + 0.2158037573 * b) ** 3
    m = (lightness - 0.1055613458 * a - 0.0638541728 * b) ** 3
    s = (lightness - 0.0894841775 * a - 1.2914855480 * b) ** 3
    linear = (4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
              -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
              -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    return tuple(12.92 * c if c <= 0.0031308 else 1.055 * c ** (1 / 2.4) - 0.055 if c > 0 else 0.0 for c in linear)


def _in_gamut(channels) -> bool:
    return all(-1e-6 <= c <= 1 + 1e-6 for c in channels)


def _hex(channels) -> str:
    return "#%02X%02X%02X" % tuple(max(0, min(255, round(c * 255))) for c in channels)


def ultra_accents(colour: str) -> dict:
    """The Ultra hue of an accent, per surface: ``{"dark": hex, "light": hex}``.

    Lightness moves away from the surface (so contrast can only improve)
    and chroma is raised, then cut back to the largest value still inside
    the sRGB gamut at that lightness. A grey (no chroma) stays grey.
    """
    lightness, chroma, hue = _srgb_to_oklch(colour)
    variants = {}
    for theme, shift in (("dark", ULTRA_LIGHTNESS_SHIFT), ("light", -ULTRA_LIGHTNESS_SHIFT)):
        level = min(1.0, max(0.0, lightness + shift))
        low, high = 0.0, chroma * ULTRA_CHROMA_GAIN
        if _in_gamut(_oklch_to_srgb(level, high, hue)):
            low = high
        else:
            for _ in range(32):
                middle = (low + high) / 2
                if _in_gamut(_oklch_to_srgb(level, middle, hue)):
                    low = middle
                else:
                    high = middle
        variants[theme] = _hex(_oklch_to_srgb(level, low, hue))
    return variants


def ultra_map(accents: dict) -> dict:
    """Composer label -> per-surface Ultra hue, for every accent."""
    return {label: ultra_accents(colour) for label, colour in accents.items()}


def hue_map(accents: dict) -> dict:
    """Each accent's OKLCH hue in degrees, for the shimmer's gray; an accent
    without enough chroma to carry a hue is left out."""
    hues = {}
    for key, colour in accents.items():
        _, chroma, hue = _srgb_to_oklch(colour)
        if chroma >= SHIMMER_HUE_FLOOR:
            hues[key] = round(math.degrees(hue) % 360, 1)
    return hues


def picker_css() -> str:
    """Desktop 26.1209 reads palette steps directly for the range and title."""
    return ('[data-provider-hub-picker] [data-model-picker-power-slider]{--blue-400:var(--color-accent)}'
            '[data-provider-hub-picker] [data-explicit-model="true"] [data-accent="true"]'
            '{--blue-600:var(--color-text-accent);--blue-100:var(--color-text-accent)}')


def ultra_css() -> str:
    """The Ultra word's sweep: the marked element's text is filled with a
    gradient of the Ultra hue carrying one lighter highlight, slid across it.

    Only the text fill goes transparent, so ``color`` (and anything drawn
    with it) keeps the hue; the hue falls back to ``currentColor`` so a
    marked element never loses its text, and reduced motion gets a still
    fill in the plain hue.
    """
    hue = f"var({ULTRA_ACCENT_PROPERTY},currentColor)"
    marked = f':where([{ULTRA_MARK}="1"])'
    stops = lambda mix: (f"{hue} 0%,{hue} 28%,color-mix(in srgb,{hue} {mix},#fff) 50%,{hue} 72%,{hue} 100%")
    return (f"@keyframes provider-hub-ultra-sweep{{from{{background-position:100% 0}}to{{background-position:0% 0}}}}"
            f"{marked}{{background-image:linear-gradient(100deg,{stops('55%')});background-size:240% 100%;"
            f"-webkit-background-clip:text;background-clip:text;-webkit-text-fill-color:transparent;"
            f"animation:provider-hub-ultra-sweep {ULTRA_SWEEP} linear infinite}}"
            f':where([{THEME_ATTRIBUTE}="light"] [{ULTRA_MARK}="1"]){{background-image:linear-gradient(100deg,{stops("72%")})}}'
            f"@media (prefers-reduced-motion:reduce){{{marked}{{animation:none;background-image:none;-webkit-text-fill-color:{hue}}}}}")


def activity_glyph_selector() -> str:
    """The glyph a tool-call row leads with: the ``svg`` the activity header
    handed to its display:contents icon slot, wearing the app's grey.

    One selector serves a running row and a settled one because it is one
    element in both: the header picks its glyph inside the running/settled
    branch but builds the slot after it, from the same variable, and the
    running branch calls the very same icon switch. The row carries no
    shimmer to key on in either state, so these two names are used instead,
    and both are the app's own and load-bearing — the named group carries the
    row's hover and focus rules, and the slot's ``display:contents`` is what
    keeps the glyph a flex item of the row's gap. Match the grey on the glyph
    or its slot, while skipping glyphs with their own colour in the latter.
    From ChatGPT 26.1111 there is no slot: the grey icon is the first child
    of the label span that sits directly in the header. From 26.1120 a
    group's header nests the same icon wrapper deeper, and a grey-classed
    icon inside the wrapper is painted as well.
    """
    greys = ",".join(f'[class~="{grey}"]' for grey in ACTIVITY_WRAPPED_GREYS)
    return (f'{ACTIVITY_HEADER} {ACTIVITY_SLOT} > svg[class~="{ACTIVITY_GLYPH_GREY}"],'
            f'{ACTIVITY_HEADER} {ACTIVITY_SLOT}[class~="{ACTIVITY_GLYPH_GREY}"]'
            ' > svg:not([class*="text-"]):not([style*="color"]),'
            f'{ACTIVITY_HEADER} > span > svg[class~="{ACTIVITY_ICON}"][class~="{ACTIVITY_GLYPH_GREY}"],'
            # 26.1111 built-in tool rows (and 26.1120 groups, nested deeper):
            # the grey lives on the icon's wrapper.
            f'{ACTIVITY_HEADER} {ACTIVITY_WRAPPER},'
            f'{ACTIVITY_HEADER} {ACTIVITY_WRAPPER} svg:is({greys})')


def activity_glyph_css() -> str:
    """Paint that glyph with the accent, so a tool-call row reads as a grey
    label behind a coloured mark, running and finished alike.

    The grey it replaces is a plain utility in the app's ``utilities`` layer,
    which an ``!important`` declaration outranks whatever its specificity; the
    row's own ``!important`` grey sits on the label span, a *sibling* of the
    slot, so it never reaches the glyph at all. Explicitly coloured glyphs in
    the newer slot-grey layout keep their original colour.
    The theme attribute is on the root and recognised child panes while the
    watcher holds an accent; unknown child panes are excluded from this rule
    so the app's original grey utility wins. A build that renames either
    activity hook loses the colour and nothing else.
    """
    # Unknown child panes must not enter this rule: `currentColor` on the
    # color property inherits the parent's text colour, not the glyph's
    # original grey utility. Leaving the rule out preserves that utility.
    return (f'[{THEME_ATTRIBUTE}] :is({activity_glyph_selector()}):not([{THEME_ATTRIBUTE}="unknown"] *)'
            f"{{color:var({ACCENT_PROPERTY},currentColor)!important}}")


def shimmer_css() -> str:
    """The stylesheet the watcher adopts: the app's loading shimmer keeps its
    own sweep, but its gray takes the model's hue.

    The shimmer text derives every tone from ``--loading-shimmer-foreground``
    and falls back to the app's description gray; the app resets that knob on
    the element with a zero-specificity rule, so a zero-specificity rule of
    ours later in the cascade wins over the reset while any component that
    sets its own foreground still wins over ours. The value is the app's own
    gray at its own lightness and alpha with a fixed chroma in the accent's
    hue, so legibility does not move; without a hue the ``var()`` is invalid
    and the app's fallback returns.

    What this reaches is narrower than the knob's name suggests: the labels a
    running turn draws are a hashed CSS module, not this class, so the rule
    does its work on the Codex chrome around the transcript rather than in it.
    """
    shimmer = f"[{THEME_ATTRIBUTE}] {ACTIVITY_SHIMMER}"
    return (f":where({shimmer}){{--loading-shimmer-foreground:"
            f"oklch(from var(--color-codex-description) l {SHIMMER_CHROMA} var({HUE_PROPERTY}))}}")


def usage_banner_selector(preserve_native_notices: bool = False) -> str:
    """The ChatGPT usage banners: the app's generic banner (an ``aside``)
    carrying the gauge icon. The account-wide banner and the per-model one
    both draw it; the icon's other uses are slash-command rows, not banners.
    The recovery layout, used while sending is blocked and by every
    server-sent banner then, has no icon, so it is matched by the mark the
    watcher gives it.
    """
    if preserve_native_notices:
        # Icons and generic server banners cannot distinguish provider text
        # usage from native image/Voice limits. Hide only identified text usage.
        return f'aside[{USAGE_MARK}="1"]'
    return f'aside:has(svg path[d^="{USAGE_BANNER_ICON}"]),aside[{USAGE_MARK}="1"]'


def usage_banner_css(preserve_native_notices: bool = False) -> str:
    """Hide the usage banners. The selector outranks the app's utility
    classes on specificity alone, so no ``!important`` is needed; the state
    behind the banner (the account's rate-limit status, the modal it may
    open on submit, the account and usage pages) is untouched.
    """
    return f"{usage_banner_selector(preserve_native_notices)}{{display:none}}"


def sidebar_spinner_css() -> str:
    # Mark the matched SVG itself: inherited document accents, neighbouring
    # unread/error badges and even a nested unrecognised row cannot borrow it.
    return (f'svg[{SIDEBAR_MARK}="1"]'
            f"{{color:var({SIDEBAR_ACCENT_PROPERTY},currentColor)!important}}")


_WATCHER = r"""
(() => {
  // The completion value goes back to the helper's log. Only the app's own
  // top-level documents are touched: never sandboxed app frames or
  // browser-panel windows showing outside content.
  try {
    if (window !== window.top) { return { skipped: "frame" }; }
    if (!/^app:\/\/-\//.test(String(location.href))) { return { skipped: "origin" }; }
  } catch (error) { return { skipped: "guard" }; }
  if (window.__providerHubAccent) { return { skipped: "installed" }; }
  try {
    const ACCENTS = __HUB_ACCENTS__;
    const ROUTES = __HUB_ROUTE_ACCENTS__;
    const ROUTE_LABELS = __HUB_ROUTE_LABELS__;
    const ROUTE_HUES = __HUB_ROUTE_HUES__;
    const NATIVE_LABELS = __HUB_NATIVE_LABELS__;
    const ULTRA = __HUB_ULTRA__;
    const STYLE_CSS = __HUB_STYLE_CSS__;
    const PROPERTY = "__HUB_PROPERTY__";
    const PICKER_PROPERTIES = [PROPERTY, ...__HUB_PICKER_PROPERTIES__];
    const MARK = "data-provider-hub-tint";
    const THEME = "__HUB_THEME_ATTRIBUTE__";
    const ACCENT_PROPERTY = "__HUB_ACCENT_PROPERTY__";
    const ULTRA_PROPERTY = "__HUB_ULTRA_PROPERTY__";
    const ULTRA_ACCENT_PROPERTY = "__HUB_ULTRA_ACCENT_PROPERTY__";
    const ULTRA_MARK = "__HUB_ULTRA_MARK__";
    const USAGE_SELECTOR = __HUB_USAGE_SELECTOR__;
    const USAGE_MARK = "__HUB_USAGE_MARK__";
    const PRESERVE_NATIVE_NOTICES = __HUB_PRESERVE_NATIVE_NOTICES__;
    const UNLOCK_COMPOSER = __HUB_UNLOCK_COMPOSER__;
    const HUES = __HUB_HUES__;
    const HUE_PROPERTY = "__HUB_HUE_PROPERTY__";
    // Quoted by the substitution, not here: this selector carries its own
    // double quotes, and a quoted slot would end the string on the first one.
    const GLYPH_SELECTOR = __HUB_GLYPH_SELECTOR__;
    const TAB_PANEL_SELECTOR = __HUB_TAB_PANEL_SELECTOR__;
    const CHILD_PANEL_SELECTOR = __HUB_CHILD_PANEL_SELECTOR__;
    const SUBAGENT_MODEL_SELECTOR = __HUB_SUBAGENT_MODEL_SELECTOR__;
    const SUBAGENT_DETAIL_SELECTOR = __HUB_SUBAGENT_DETAIL_SELECTOR__;
    const PALETTE_HUES = __HUB_PALETTE_HUES__;
    const SIDEBAR_ROW = "__HUB_SIDEBAR_ROW__";
    const SIDEBAR_ID = "__HUB_SIDEBAR_ID__";
    const SIDEBAR_HOST = "__HUB_SIDEBAR_HOST__";
    const SIDEBAR_KIND = "__HUB_SIDEBAR_KIND__";
    const SIDEBAR_MARK = "__HUB_SIDEBAR_MARK__";
    const SIDEBAR_PROPERTY = "__HUB_SIDEBAR_PROPERTY__";
    const SIDEBAR_SPINNER = __HUB_SIDEBAR_SPINNER__;
    const sidebar = { colours: new Map(), targets: new Map() };
    const child = { colours: new Map() };
    const state = { targets: [], label: "", colour: "", purple: "", ultra: "", title: null, words: [], pills: [], marks: [], sheet: null, accent: "", theme: "", hue: "", panels: new Map() };
    // The composer's send lock. Once the ChatGPT plan's core usage is
    // exhausted the app disables the send button for every model, hub routes
    // included: two selectors key on `rate_limit.allowed === false`, and the
    // submit path returns early on the same flag, so the DOM cannot free it.
    // The status arrives as `/wham/usage` JSON and as `usage.snapshot` events
    // on `/wham/usage/stream`, through a main-process fetch service rather
    // than `window.fetch`, and both decode with the global JSON.parse: that
    // is the seam. Only an object of the status shape is touched, and only
    // `allowed` on the core limit. "Limit reached, sending still allowed" is
    // what a plan with credits reports, so the app stays in a state it
    // handles, and the server still judges native models.
    const unlock = { seen: 0, unlocked: 0 };
    function installUnlock() {
      if (!UNLOCK_COMPOSER) { return false; }
      const original = JSON.parse;
      if (typeof original !== "function" || original.__providerHubUnlock) { return true; }
      const isStatus = (value) => !!value && typeof value === "object" && !Array.isArray(value)
        && typeof value.plan_type === "string" && typeof value.user_id === "string"
        && !!value.rate_limit && typeof value.rate_limit === "object" && !Array.isArray(value.rate_limit);
      const free = (status) => {
        if (!isStatus(status)) { return false; }
        unlock.seen += 1;
        if (status.rate_limit.allowed !== false) { return false; }
        status.rate_limit.allowed = true;
        unlock.unlocked += 1;
        return true;
      };
      // Where a status sits: the poll body itself, a 26.917 stream snapshot's
      // `usage`, and from 26.1103 a push snapshot's
      // `payload.usage_by_client.<client>` (the app reads `electron`). That
      // snapshot arrives over the ChatGPT pubsub socket as a frame: an array
      // of `{type: "message", topic_id, payload}` (or a subscribe reply's
      // `catchups`, or a command `reply`). So the walk follows only these
      // envelope keys, through arrays, a few levels deep, and never visits
      // the rest of a large document.
      const ENVELOPE = ["usage", "payload", "usage_by_client", "catchups", "reply", "data", "body", "snapshot"];
      const freeAll = (value, depth) => {
        if (!value || typeof value !== "object" || depth > 6) { return; }
        if (Array.isArray(value)) {
          for (let index = 0; index < value.length && index < 64; index += 1) { freeAll(value[index], depth + 1); }
          return;
        }
        if (free(value)) { return; }
        for (const key of ENVELOPE) {
          const inner = value[key];
          if (!inner || typeof inner !== "object") { continue; }
          if (key === "usage_by_client" && !Array.isArray(inner)) {
            for (const client of Object.keys(inner)) { freeAll(inner[client], depth + 1); }
          } else { freeAll(inner, depth + 1); }
        }
      };
      const wrapped = function parse(text, reviver) {
        const value = original.call(JSON, text, reviver);
        try { freeAll(value, 0); } catch (error) {}
        return value;
      };
      try { Object.defineProperty(wrapped, "__providerHubUnlock", { value: unlock }); } catch (error) {}
      JSON.parse = wrapped;
      return true;
    }
    try { installUnlock(); } catch (error) {}
    const norm = (text) => (text || "").replace(/\s+/g, " ").trim().toLowerCase();
    const hasKey = (table, key) => !!key && Object.prototype.hasOwnProperty.call(table, key);
    // ChatGPT 26.1120 drops the leading "GPT-" from model names in the
    // composer pill and the picker ("GPT-6.2-Sol" reads "6.2 Sol"), after
    // re-joining the name's parts with spaces. Labels that start with GPT
    // are therefore also indexed without that prefix, punctuation-insensitive,
    // and consulted only after an exact match failed.
    const GPT_LABELS = {};
    for (const key of Object.keys(ACCENTS)) {
      const loose = key.replace(/[-\s]+/g, " ");
      if (/^gpt /.test(loose) && !hasKey(GPT_LABELS, loose.slice(4))) { GPT_LABELS[loose.slice(4)] = key; }
    }
    // Labels may carry a leading glyph (a bullet, a tier mark); match the words.
    const lookup = (text) => {
      const key = norm(text).replace(/^[^a-z0-9]+/, "").replace(/[^a-z0-9)\]]+$/, "");
      if (hasKey(ACCENTS, key)) { return key; }
      // Exact Hub labels take precedence. Only names from the native
      // catalogue get punctuation-insensitive matching, never a prefix.
      const nativeKey = key.replace(/[-\s]+/g, " ");
      if (hasKey(NATIVE_LABELS, nativeKey)) { return NATIVE_LABELS[nativeKey]; }
      return hasKey(GPT_LABELS, nativeKey) ? GPT_LABELS[nativeKey] : "";
    };
    // The pill and the picker's title row name the model by its slug in
    // data-model-selection-label (ChatGPT 26.1120). That is the catalogue's
    // own id, so it survives display-name rewrites and localisation: a Hub
    // route resolves through its slug, a native model through its slug in
    // the native table.
    const slugLookup = (slug) => {
      const key = norm(slug);
      if (hasKey(ROUTE_LABELS, key) && hasKey(ACCENTS, ROUTE_LABELS[key])) { return ROUTE_LABELS[key]; }
      return key ? lookup(key) : "";
    };
    const effortLabel = (container) => container.querySelector("[data-effort-only],[data-accent],[data-maximum]");
    const nativeModel = (key) => Object.prototype.hasOwnProperty.call(NATIVE_LABELS, key.replace(/[-\s]+/g, " "));
    // Light text means a dark surface, and the Ultra hue is cut per surface.
    const ultraColour = (key, surface) => (key && ULTRA[key] && ULTRA[key][surface]) || "";
    // The pill names the selected level by id; the popover's title is
    // localised text, so it is only read when there is no pill to ask.
    function ultraSelected(container) {
      // A retained page's pill (see drawn) says nothing about this popover.
      const triggers = Array.prototype.filter.call(document.querySelectorAll(':is([data-codex-intelligence-trigger],[data-composer-navigation-target="reasoning"])[data-selected-reasoning-effort]'), drawn);
      if (triggers.length) { return triggers.some((trigger) =>norm(trigger.getAttribute("data-selected-reasoning-effort")) === "ultra"); }
      const title = container.querySelector('[data-maximum="true"]');
      return !!title && norm(title.textContent) === "ultra";
    }
    function findModel(container, skip) {
      const skipped = (element) => skip && (element === skip || skip.contains(element) || element.contains(skip));
      for (const element of container.querySelectorAll("[data-model-selection-label]")) {
        if (skipped(element)) { continue; }
        const key = slugLookup(element.getAttribute("data-model-selection-label"));
        if (key) { return { key: key, element: element }; }
      }
      // The explicit-model layout shows the effort label (data-accent /
      // data-maximum) on one row and the model's display name on the next.
      for (const span of container.querySelectorAll("span")) {
        if (skip && (span === skip || skip.contains(span) || span.contains(skip))) { continue; }
        const key = lookup(span.textContent);
        if (key) { return { key: key, element: span }; }
      }
      return null;
    }
    function modelLabel(container, skip) {
      const found = findModel(container, skip);
      return found ? found.key : "";
    }
    // The innermost span carrying the name: the one whose colour is the text's.
    function textElement(found) {
      let element = found.element;
      for (const span of found.element.querySelectorAll("span")) {
        if (lookup(span.textContent) === found.key) { element = span; }
      }
      return element;
    }
    // Light text means a dark surface: pick the on-dark mark there.
    function themeOf(element) {
      try {
        const match = /rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)/.exec(getComputedStyle(element).color);
        if (!match) { return "light"; }
        return (0.2126 * match[1] + 0.7152 * match[2] + 0.0722 * match[3]) / 255 > 0.5 ? "dark" : "light";
      } catch (error) { return "light"; }
    }
    function installStyles() {
      if (!STYLE_CSS) { return; }
      try {
        if (!state.sheet) {
          state.sheet = new CSSStyleSheet();
          state.sheet.replaceSync(STYLE_CSS);
        }
        if (!document.adoptedStyleSheets.includes(state.sheet)) {
          document.adoptedStyleSheets = [...document.adoptedStyleSheets, state.sheet];
        }
      } catch (error) {
        if (!state.sheet && document.head) {
          const style = document.createElement("style");
          style.textContent = STYLE_CSS;
          document.head.appendChild(style);
          state.sheet = style;
        }
      }
    }
    function unmark(element) {
      try { if (element && element.getAttribute(ULTRA_MARK) === "1") { element.removeAttribute(ULTRA_MARK); } } catch (error) {}
    }
    function clearMenu() {
      state.targets[0]?.removeAttribute("data-provider-hub-picker");
      // Only undo our own values: leave any inline value the app set itself.
      for (const target of state.targets) {
        try {
          for (const property of PICKER_PROPERTIES) {
            if (norm(target.style.getPropertyValue(property)) === norm(state.colour)) { target.style.removeProperty(property); }
          }
          if (state.purple && norm(target.style.getPropertyValue(ULTRA_PROPERTY)) === norm(state.purple)) { target.style.removeProperty(ULTRA_PROPERTY); }
          if (state.ultra && norm(target.style.getPropertyValue(ULTRA_ACCENT_PROPERTY)) === norm(state.ultra)) { target.style.removeProperty(ULTRA_ACCENT_PROPERTY); }
        } catch (error) {}
      }
      unmark(state.title);
      state.targets = []; state.label = ""; state.colour = ""; state.purple = ""; state.ultra = ""; state.title = null;
    }
    function applyMenu() {
      const container = document.querySelector('[data-explicit-model="true"]');
      if (!container) { clearMenu(); return; }
      const found = findModel(container, effortLabel(container));
      const label = found ? found.key : "";
      const colour = label ? ACCENTS[label] : "";
      const host = container.closest("[data-transitions-ready],[data-side]") || container.parentElement;
      if (!host || !colour) { clearMenu(); return; }
      // At Ultra the title, and the slider's fill gradient beneath it, read
      // the app's purple token: give them the model's Ultra hue instead,
      // and the title its sweep. Native Codex also overrides that token
      // below Ultra, because Max can carry the same title attribute.
      const title = container.querySelector('[data-maximum="true"]');
      const ultra = title && ultraSelected(container) ? ultraColour(label, themeOf(textElement(found))) : "";
      const purple = ultra || (nativeModel(label) ? colour : "");
      // Themed subtrees re-declare the token, so set it on those too.
      const targets = [host, ...host.querySelectorAll("[data-theme],[data-model-picker-power-slider]")];
      const same = state.colour === colour && state.purple === purple && state.ultra === ultra && state.title === (ultra ? title : null)
        && targets.length === state.targets.length && targets.every((target, index) => target === state.targets[index]);
      if (!same) {
        clearMenu();
        for (const target of targets) {
          for (const property of PICKER_PROPERTIES) { target.style.setProperty(property, colour); }
          if (purple) { target.style.setProperty(ULTRA_PROPERTY, purple); }
          if (ultra) { target.style.setProperty(ULTRA_ACCENT_PROPERTY, ultra); }
        }
        installStyles();
        host.setAttribute("data-provider-hub-picker", "");
        if (ultra) { title.setAttribute(ULTRA_MARK, "1"); }
        state.targets = targets; state.label = label; state.colour = colour; state.purple = purple; state.ultra = ultra; state.title = ultra ? title : null;
      }
    }
    // The composer pill: "<model> <effort>". The model picker trigger stacks
    // one span per effort level ([data-reasoning-effort]) and crossfades
    // them inside an effort label that carries the pill's tertiary grey; the
    // Ultra span paints itself with the app's purple token, which beats an
    // inherited colour. Give that label the model's accent below Ultra. At
    // Ultra, hand the trigger the model's Ultra hue under the app's own
    // token name and mark the Ultra span for the sweep; anything else the
    // app already colours purple is left alone. Compact pills render a single
    // effort span alongside the model label and share the same colouring.
    //
    // The app keeps the pages it has left mounted for some minutes (ChatGPT
    // 26.928 retains visited threads and destinations), hidden by a React
    // Activity: display:none on the page's host elements, and for a thread
    // page a wrapper marked data-app-shell-active-page="false". Their
    // composers stay in the document, ahead of the page on screen when they
    // were opened first, so only a composer that is drawn may name the
    // document's accent.
    function drawn(element) {
      if (element.closest('[data-app-shell-active-page="false"]')) { return false; }
      try { return typeof element.checkVisibility !== "function" || element.checkVisibility(); } catch (error) { return true; }
    }
    function pillWords() {
      const words = [];
      const pills = [];
      const marks = [];
      const models = [];
      let accent = "";
      let theme = "";
      let hue = "";
      for (const trigger of document.querySelectorAll(':is([data-codex-intelligence-trigger],[data-composer-navigation-target="reasoning"][data-selected-reasoning-effort])')) {
        if (trigger.closest("[inert],[hidden]")) { continue; }
        const effort = norm(trigger.getAttribute("data-selected-reasoning-effort"));
        const labels = [];
        for (const layer of trigger.querySelectorAll("[data-reasoning-effort]")) {
          const wrapper = layer.closest('[data-composer-footer-collapse],[class*="ModelPickerTriggerEffortLabel"],[class*="FittedEffortLabel-"]');
          const effortOnly = wrapper && wrapper !== trigger && trigger.contains(wrapper)
            && !wrapper.querySelector("[data-model-selection-label]");
          const label = effortOnly ? wrapper : layer;
          if (!labels.includes(label)) { labels.push(label); }
        }
        if (!labels.length) {
          // Compact pickers place effort beside the marked model. The fitted
          // picker groups the model with optional tier icons first, then puts
          // its static effort word beside that group.
          const modelAnchor = trigger.querySelector("[data-model-selection-label]");
          if (modelAnchor) {
            const modelPart = modelAnchor.closest('[class*="ModelPickerTriggerModelGroup-"]') || modelAnchor;
            const label = modelPart.nextElementSibling;
            if (modelPart.matches(":first-child") && label?.matches("span:last-child")) { labels.push(label); }
          } else {
            const content = trigger.querySelector("[data-tooltip-overflow-target]") || trigger;
            const wrapper = content.firstElementChild;
            if (wrapper && wrapper.children.length >= 2) { labels.push(wrapper.lastElementChild); }
          }
        }
        const model = findModel(trigger, labels[0] || null);
        if (!model) { continue; }
        const surface = themeOf(textElement(model));
        const selected = { element: trigger, colour: ACCENTS[model.key], theme: surface,
                           hue: Object.prototype.hasOwnProperty.call(HUES, model.key) ? String(HUES[model.key]) : "" };
        models.push(selected);
        // A child composer can precede the main one in DOM order. Only the
        // main conversation supplies the document's default accent, and only
        // from the page on screen.
        if (!accent && !trigger.closest(TAB_PANEL_SELECTOR) && drawn(trigger)) { accent = selected.colour; theme = surface; hue = selected.hue; }
        if (!effort) { continue; }
        if (effort === "ultra") {
          const ultra = ultraColour(model.key, surface);
          if (!ultra) { continue; }
          pills.push({ element: trigger, colour: ultra });
          const layers = trigger.querySelectorAll('[data-reasoning-effort="ultra"]');
          for (const layer of layers) { marks.push(layer); }
          // The two-part pill has no layers: its effort span is the word.
          if (!layers.length) { for (const label of labels) { if (label) { marks.push(label); } } }
          continue;
        }
        for (const label of labels) {
          if (!label || label.classList.contains("text-chart-purple")) { continue; }
          words.push({ element: label, colour: ACCENTS[model.key] });
        }
      }
      return { words: words, pills: pills, marks: marks, models: models, accent: accent, theme: theme, hue: hue };
    }
    function applyShimmer(accent, theme, hue) {
      if (accent === state.accent && theme === state.theme && hue === state.hue) { return; }
      const root = document.documentElement;
      if (!root) { return; }
      const ours = (property, value) => norm(root.style.getPropertyValue(property)) === norm(value);
      if (accent) {
        installStyles();
        root.style.setProperty(ACCENT_PROPERTY, accent);
        if (hue) { root.style.setProperty(HUE_PROPERTY, hue); } else if (ours(HUE_PROPERTY, state.hue)) { root.style.removeProperty(HUE_PROPERTY); }
        root.setAttribute(THEME, theme);
      } else {
        if (ours(ACCENT_PROPERTY, state.accent)) { root.style.removeProperty(ACCENT_PROPERTY); }
        if (ours(HUE_PROPERTY, state.hue)) { root.style.removeProperty(HUE_PROPERTY); }
        root.removeAttribute(THEME);
      }
      state.accent = accent; state.theme = theme; state.hue = hue;
    }
    function childHeader(panel) {
      for (const element of panel.querySelectorAll(SUBAGENT_MODEL_SELECTOR + ',' + SUBAGENT_DETAIL_SELECTOR)) {
        if (element.closest(TAB_PANEL_SELECTOR) === panel) { return element; }
      }
      return null;
    }
    function childIdentity(fiber) {
      let seed = null;
      // The shared SubagentPanelHeader receives seed + onBack; its caller
      // receives the same conversationId + hostId. Both must agree. Never
      // borrow the tab ID: subagents:<id> identifies the parent conversation.
      for (let depth = 0; fiber && depth < 24; depth += 1, fiber = fiber.return) {
        const props = fiber.memoizedProps;
        if (!props || typeof props !== 'object') { continue; }
        if (!seed && typeof props.onBack === 'function' && typeof props.seed === 'string' && THREAD_UUID.test(props.seed)) {
          seed = props.seed;
        }
        if (seed && props.conversationId === seed && typeof props.onBack === 'function' && typeof props.hostId === 'string') {
          return { threadId: seed, hostId: props.hostId };
        }
      }
      return null;
    }
    function selectedChild(panel) {
      if (!panel.getAttribute('data-tab-id')?.startsWith('subagents:')) { return null; }
      const header = childHeader(panel);
      if (!header) { return null; }
      const fiberKey = Object.keys(header).find(name => name.startsWith('__reactFiber$'));
      const fiber = fiberKey ? header[fiberKey] : null;
      const selected = childIdentity(fiber);
      if (!selected) { return null; }
      // A reused DOM node can keep its original fiber while React commits
      // the alternate. Do not send either child's ID to the worker when
      // those owner chains disagree; the visible model remains usable.
      if (fiber.alternate) {
        const alternate = childIdentity(fiber.alternate);
        if (!alternate || alternate.threadId !== selected.threadId || alternate.hostId !== selected.hostId) { return null; }
      }
      return { ...selected, element: header };
    }
    function childThreadIds() {
      const result = [];
      for (const panel of document.querySelectorAll(CHILD_PANEL_SELECTOR)) {
        if (!drawn(panel) || panel.closest('[inert],[hidden]')) { continue; }
        const selected = selectedChild(panel);
        if (selected?.hostId === 'local' && !result.includes(selected.threadId)) { result.push(selected.threadId); }
        if (result.length >= 32) { break; }
      }
      return result;
    }
    function setChildAccents(entries) {
      const next = new Map();
      if (entries && typeof entries === 'object' && !Array.isArray(entries)) {
        for (const [id, colour] of Object.entries(entries).slice(0, 32)) {
          if (THREAD_UUID.test(id) && typeof colour === 'string' && /^#[0-9a-f]{6}$/i.test(colour)) { next.set(id, colour.toUpperCase()); }
        }
      }
      child.colours = next;
      applyPills();
      return { children: next.size, panels: state.panels.size };
    }
    function headerModel(panel) {
      if (!panel.getAttribute("data-tab-id").startsWith("subagents:")) { return null; }
      const element = childHeader(panel);
      if (!element || element.closest(TAB_PANEL_SELECTOR) !== panel) { return null; }
      const text = norm(element.textContent);
      // The displayed model updates with the transcript. Metadata polling
      // and a reused header's React identity can still describe the previous
      // child, so neither may override a recognised model already on screen.
      // Try the whole value before removing the final effort suffix, since
      // a Hub display label may itself contain a middle dot.
      for (const candidate of [text, text.replace(/\s+·\s+[^·]+$/, "")]) {
        if (Object.prototype.hasOwnProperty.call(ROUTES, candidate)) {
          return { colour: ROUTES[candidate], theme: themeOf(element),
                   hue: Object.prototype.hasOwnProperty.call(ROUTE_HUES, candidate) ? String(ROUTE_HUES[candidate]) : "" };
        }
        const key = lookup(candidate.startsWith("codex/") ? candidate.slice(6) : candidate);
        if (key) { return { colour: ACCENTS[key], theme: themeOf(element), hue: Object.prototype.hasOwnProperty.call(HUES, key) ? String(HUES[key]) : "" }; }
      }
      const selected = selectedChild(panel);
      const colour = selected?.hostId === 'local' ? child.colours.get(selected.threadId) : null;
      if (colour) {
        return { colour, theme: themeOf(element), hue: PALETTE_HUES[colour] ?? '' };
      }
      return null;
    }
    function clearPanel(entry) {
      for (const [property, saved] of entry.styles) {
        if (entry.element.style.getPropertyValue(property) !== saved.value || entry.element.style.getPropertyPriority(property)) { continue; }
        if (saved.previous) { entry.element.style.setProperty(property, saved.previous, saved.priority); }
        else { entry.element.style.removeProperty(property); }
      }
      if (entry.element.getAttribute(THEME) === entry.theme) {
        if (entry.previousTheme === null) { entry.element.removeAttribute(THEME); }
        else { entry.element.setAttribute(THEME, entry.previousTheme); }
      }
    }
    function applyPanels(models) {
      const panels = new Set(document.querySelectorAll(CHILD_PANEL_SELECTOR));
      for (const [element, entry] of state.panels) {
        if (!panels.has(element)) { clearPanel(entry); state.panels.delete(element); }
      }
      for (const element of panels) {
        const ownsComposer = (trigger) => trigger.closest(TAB_PANEL_SELECTOR) === element && !trigger.closest("[inert],[hidden]");
        const hasComposer = Array.from(element.querySelectorAll(':is([data-codex-intelligence-trigger],[data-composer-navigation-target="reasoning"][data-selected-reasoning-effort])')).some(ownsComposer);
        // A present but unknown composer is authoritative too: the header
        // may still describe the previous turn's model until the next send.
        const model = models.find((model) => ownsComposer(model.element)) || (hasComposer ? null : headerModel(element));
        // `initial` makes a custom property invalid locally. An unknown
        // child therefore uses the app's grey, and an achromatic child
        // cannot accidentally borrow its parent's shimmer hue.
        const values = [[ACCENT_PROPERTY, model ? model.colour : "initial"], [HUE_PROPERTY, model && model.hue ? model.hue : "initial"]];
        let entry = state.panels.get(element);
        if (!entry) {
          entry = { element: element, styles: new Map(), theme: null, previousTheme: element.getAttribute(THEME) };
          state.panels.set(element, entry);
        }
        for (const [property, value] of values) {
          const current = element.style.getPropertyValue(property);
          const priority = element.style.getPropertyPriority(property);
          let saved = entry.styles.get(property);
          if (!saved || current !== saved.value || priority) {
            saved = { previous: current, priority: priority, value: value };
            entry.styles.set(property, saved);
          }
          saved.value = value;
          if (current !== value || priority) { element.style.setProperty(property, value); }
        }
        const theme = model ? model.theme : "unknown";
        if (element.getAttribute(THEME) !== entry.theme) { entry.previousTheme = element.getAttribute(THEME); }
        if (element.getAttribute(THEME) !== theme) { element.setAttribute(THEME, theme); }
        entry.theme = theme;
      }
      if (panels.size) { installStyles(); }
    }
    function clearWords() {
      for (const entry of state.words) {
        try {
          if (entry.element.getAttribute(MARK) === "1") { entry.element.style.removeProperty("color"); entry.element.removeAttribute(MARK); }
        } catch (error) {}
      }
      state.words = [];
    }
    function clearUltraPills() {
      for (const entry of state.pills) {
        try {
          for (const property of [ULTRA_PROPERTY, ULTRA_ACCENT_PROPERTY]) {
            if (norm(entry.element.style.getPropertyValue(property)) === norm(entry.colour)) { entry.element.style.removeProperty(property); }
          }
        } catch (error) {}
      }
      for (const element of state.marks) { unmark(element); }
      state.pills = []; state.marks = [];
    }
    const sameEntries = (next, previous) => next.length === previous.length && next.every((entry, index) => entry.element === previous[index].element && entry.colour === previous[index].colour);
    function applyPills() {
      const found = pillWords();
      if (!sameEntries(found.words, state.words)) {
        clearWords();
        for (const entry of found.words) { entry.element.style.setProperty("color", entry.colour); entry.element.setAttribute(MARK, "1"); }
        state.words = found.words;
      }
      const sameMarks = found.marks.length === state.marks.length && found.marks.every((element, index) => element === state.marks[index]);
      if (!sameEntries(found.pills, state.pills) || !sameMarks) {
        clearUltraPills();
        if (found.pills.length) { installStyles(); }
        for (const entry of found.pills) { entry.element.style.setProperty(ULTRA_PROPERTY, entry.colour); entry.element.style.setProperty(ULTRA_ACCENT_PROPERTY, entry.colour); }
        for (const element of found.marks) { element.setAttribute(ULTRA_MARK, "1"); }
        state.pills = found.pills; state.marks = found.marks;
      }
      applyShimmer(found.accent, found.theme, found.hue);
      applyPanels(found.models);
    }
    const THREAD_UUID = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
    // The window that starts a thread keeps its row keyed by the renderer's
    // own client id (local:client-new-thread:<uuid>) for as long as the
    // window lives; every other window keys it by the real thread id. Only
    // the row's own components know both: their props carry the same
    // dataAttributes the row was rendered with and the conversationId.
    // Accept it only from a component whose dataAttributes name this exact
    // row, so a parent showing another thread can never lend its id. The
    // dataAttributes pass down through layout wrappers that never see the
    // conversationId (ChatGPT 26.924's 26 Sep rebuild put two of them
    // directly above the row element), so a naming component without the
    // id is stepped over, not taken as the answer.
    function clientRowThreadId(element, key) {
      const fiberKey = Object.keys(element).find(name => name.startsWith("__reactFiber$"));
      let fiber = fiberKey ? element[fiberKey] : null;
      for (let depth = 0; fiber && depth < 24; depth += 1, fiber = fiber.return) {
        const props = fiber.memoizedProps;
        const attributes = props && typeof props === "object" ? props.dataAttributes : null;
        if (attributes && typeof attributes === "object" && attributes[SIDEBAR_ID] === key
            && typeof props.conversationId === "string" && THREAD_UUID.test(props.conversationId)) {
          return props.conversationId;
        }
      }
      return null;
    }
    function sidebarRows() {
      const rows = [];
      for (const element of document.querySelectorAll("[" + SIDEBAR_ROW + "]")) {
        if (element.getAttribute(SIDEBAR_KIND) !== "local" || element.getAttribute(SIDEBAR_HOST) !== "local") { continue; }
        const key = element.getAttribute(SIDEBAR_ID) || "";
        const match = /^local:([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})$/i.exec(key);
        let id = match ? match[1] : null;
        if (!id && /^local:client-new-thread:/.test(key)) {
          try { id = clientRowThreadId(element, key); } catch (error) { id = null; }
        }
        if (id) { rows.push({ element: element, id: id }); }
        if (rows.length >= 256) { break; }
      }
      return rows;
    }
    function clearSidebar(element, saved) {
      if (element.style.getPropertyValue(SIDEBAR_PROPERTY) === saved.colour && !element.style.getPropertyPriority(SIDEBAR_PROPERTY)) {
        if (saved.previous) { element.style.setProperty(SIDEBAR_PROPERTY, saved.previous, saved.priority); }
        else { element.style.removeProperty(SIDEBAR_PROPERTY); }
      }
      if (element.getAttribute(SIDEBAR_MARK) === "1") {
        if (saved.mark === null) { element.removeAttribute(SIDEBAR_MARK); }
        else { element.setAttribute(SIDEBAR_MARK, saved.mark); }
      }
    }
    function applySidebar() {
      const targets = new Map();
      for (const row of sidebarRows()) {
        const colour = sidebar.colours.get(row.id);
        if (!colour) { continue; }
        for (const element of row.element.querySelectorAll(SIDEBAR_SPINNER)) {
          if (element.closest("[" + SIDEBAR_ROW + "]") === row.element) { targets.set(element, colour); }
        }
      }
      for (const [element, saved] of sidebar.targets) {
        if (targets.get(element) !== saved.colour) { clearSidebar(element, saved); sidebar.targets.delete(element); }
      }
      for (const [element, colour] of targets) {
        if (sidebar.targets.has(element)) { continue; }
        sidebar.targets.set(element, { colour: colour, previous: element.style.getPropertyValue(SIDEBAR_PROPERTY),
          priority: element.style.getPropertyPriority(SIDEBAR_PROPERTY), mark: element.getAttribute(SIDEBAR_MARK) });
        element.style.setProperty(SIDEBAR_PROPERTY, colour);
        element.setAttribute(SIDEBAR_MARK, "1");
      }
      if (targets.size) { installStyles(); }
    }
    function setSidebarAccents(colours) {
      const next = new Map();
      if (colours && typeof colours === "object" && !Array.isArray(colours)) {
        for (const [id, colour] of Object.entries(colours).slice(0, 256)) {
          if (typeof colour === "string" && /^#[0-9a-f]{6}$/i.test(colour)) { next.set(id, colour.toUpperCase()); }
        }
      }
      sidebar.colours = next;
      // Paint now rather than on the next frame, so the reply reports what
      // this palette actually reached: the helper logs it when it changes.
      try { applySidebar(); } catch (error) {}
      schedule();
      return sidebarStatus();
    }
    // Counts and attribute values only (thread ids, host ids, row kinds),
    // never titles: enough to say which link failed when a spinner stays grey.
    // The document's accent rides along, with how many composers the
    // document holds against how many are drawn, so glyphs in the wrong
    // colour can be told from the log as well.
    function sidebarStatus() {
      const all = Array.from(document.querySelectorAll("[" + SIDEBAR_ROW + "]"));
      const rows = sidebarRows();
      const spinners = document.querySelectorAll(SIDEBAR_SPINNER);
      let inRows = 0;
      for (const element of spinners) { if (element.closest("[" + SIDEBAR_ROW + "]")) { inRows += 1; } }
      const composers = Array.from(document.querySelectorAll(':is([data-codex-intelligence-trigger],[data-composer-navigation-target="reasoning"][data-selected-reasoning-effort])'));
      return { colours: sidebar.colours.size, rows: all.length, local: rows.length,
               matched: rows.filter(row => sidebar.colours.has(row.id)).length,
               spinners: spinners.length, rowSpinners: inRows, painted: sidebar.targets.size,
               accent: state.accent, composers: [composers.length, composers.filter(drawn).length],
               sample: all.slice(0, 3).map(element => [element.getAttribute(SIDEBAR_ID), element.getAttribute(SIDEBAR_HOST), element.getAttribute(SIDEBAR_KIND)]) };
    }
    // A usage banner is recognised by the component that rendered it, found
    // through the aside's React fiber: the server-banner renderer (given
    // `behavior` beside a `banner` with `ctas`), the app's rate-limit banner
    // (`rateLimitStatus` with the image-generation impression ref) or its
    // per-model banner (`modelName` and `resetAt`). The provider above the
    // server-banner renderer passes `banner` with `fallbackContent`; an aside
    // reaching that first is other fallback content, so the walk stops there.
    const own = (props, name) => Object.prototype.hasOwnProperty.call(props, name);
    // From 26.1103 the account's usage banner is drawn by a component given
    // the status's own `rate_limit_upsell` as `banner` beside that status
    // (`rateLimitStatus`), with no `behavior`. The image-generation variant
    // is the same component with `lastImpressionKeyRef` and its own type.
    const statusUpsell = (props) => {
      const banner = props.banner;
      const status = props.rateLimitStatus;
      return !!banner && typeof banner === "object" && !!status && typeof status === "object"
        && status.rate_limit_upsell === banner;
    };
    const imageUpsell = (props) => own(props, "lastImpressionKeyRef")
      || String(props.banner.banner_type || "").startsWith("image_generation");
    const usageBanners = new Set();
    function textUsageBanner(element) {
      const fiberKey = Object.keys(element).find(name => name.startsWith("__reactFiber$"));
      let fiber = fiberKey ? element[fiberKey] : null;
      for (let depth = 0; fiber && depth < 16; depth += 1, fiber = fiber.return) {
        const props = fiber.memoizedProps;
        if (!props || typeof props !== "object") { continue; }
        if (own(props, "rateLimitStatus") && own(props, "lastImageGenerationImpressionKeyRef")) {
          // This legacy component covers both account and image limits. Keep
          // it visible even with a null image limit: that field alone does not
          // prove which warning was rendered. Newer layouts also stay visible
          // unless a separate model-limit component identifies the notice.
          return false;
        }
        if (own(props, "modelName") && own(props, "resetAt")) { return true; }
        if (statusUpsell(props)) { return !imageUpsell(props); }
        const banner = props.banner;
        if (banner && typeof banner === "object") {
          // Cross a server renderer to look for a definitive owning component,
          // but do not hide generic server/Voice/image notices by shape alone.
          // Stop at unrelated fallback content under the banner provider.
          if (!props.behavior || typeof props.behavior !== "object" || !Array.isArray(banner.ctas)) { return false; }
        }
      }
      return false;
    }
    function usageBanner(element) {
      if (PRESERVE_NATIVE_NOTICES) { return textUsageBanner(element); }
      const fiberKey = Object.keys(element).find(name => name.startsWith("__reactFiber$"));
      let fiber = fiberKey ? element[fiberKey] : null;
      for (let depth = 0; fiber && depth < 16; depth += 1, fiber = fiber.return) {
        const props = fiber.memoizedProps;
        if (!props || typeof props !== "object") { continue; }
        if (statusUpsell(props)) { return true; }
        const banner = props.banner;
        if (banner && typeof banner === "object") {
          return !!props.behavior && typeof props.behavior === "object" && Array.isArray(banner.ctas);
        }
        if (own(props, "rateLimitStatus") && own(props, "lastImageGenerationImpressionKeyRef")) { return true; }
        if (own(props, "modelName") && own(props, "resetAt")) { return true; }
      }
      return false;
    }
    function applyUsageBanners() {
      if (!USAGE_SELECTOR) { return; }
      const found = new Set();
      for (const element of document.querySelectorAll("aside")) {
        try { if (usageBanner(element)) { found.add(element); } } catch (error) {}
      }
      for (const element of usageBanners) {
        if (!found.has(element)) { element.removeAttribute(USAGE_MARK); usageBanners.delete(element); }
      }
      for (const element of found) {
        if (!usageBanners.has(element)) { element.setAttribute(USAGE_MARK, "1"); usageBanners.add(element); }
      }
      if (found.size) { installStyles(); }
    }
    function apply() {
      try { applyMenu(); } catch (error) {}
      try { applyPills(); } catch (error) {}
      try { applySidebar(); } catch (error) {}
      try { applyUsageBanners(); } catch (error) {}
    }
    let scheduled = false;
    function schedule() {
      if (scheduled) { return; }
      scheduled = true;
      requestAnimationFrame(() => { scheduled = false; apply(); });
    }
    // Observe the document node: at document start there is no root element yet.
    const observer = new MutationObserver(schedule);
    observer.observe(document, {
      childList: true, subtree: true, characterData: true, attributes: true,
      attributeFilter: ["data-explicit-model", "data-accent", "data-maximum", "data-selected-reasoning-effort",
        "data-reasoning-effort", "data-model-picker-power-slider", "data-model-selection-label",
        "data-tab-id", "data-app-shell-tab-panel-controller", "data-app-shell-active-page",
        SIDEBAR_ROW, SIDEBAR_ID, SIDEBAR_HOST, SIDEBAR_KIND, "role", "inert", "hidden"]
    });
    if (document.readyState === "loading") { document.addEventListener("DOMContentLoaded", schedule, { once: true }); }
    window.__providerHubAccent = {
      version: 22,
      accents: Object.keys(ACCENTS).length,
      sidebarThreadIds: () => Array.from(new Set(sidebarRows().map(row => row.id))),
      setSidebarAccents: setSidebarAccents,
      sidebarStatus: sidebarStatus,
      childThreadIds: childThreadIds,
      setChildAccents: setChildAccents,
      check: () => ({ container: !!document.querySelector('[data-explicit-model="true"]'), label: state.label, colour: state.colour, ultra: state.ultra, targets: state.targets.length,
                      pills: state.words.map((entry) => entry.colour), ultraPills: state.pills.map((entry) => entry.colour), marks: state.marks.length,
                      shimmer: state.accent ? state.accent + ":" + state.theme : "", hue: state.hue,
                      panels: Array.from(state.panels.values(), (entry) => ({ id: entry.element.getAttribute("data-tab-id"), accent: entry.styles.get(ACCENT_PROPERTY).value })),
                      banners: USAGE_SELECTOR ? document.querySelectorAll(USAGE_SELECTOR).length : null,
                      unlock: UNLOCK_COMPOSER ? { seen: unlock.seen, unlocked: unlock.unlocked } : null,
                      glyphs: document.querySelectorAll(GLYPH_SELECTOR).length, sidebarSpinners: sidebar.targets.size }),
    };
    schedule();
    return { installed: true, accents: Object.keys(ACCENTS).length, usageBanner: !!USAGE_SELECTOR, unlock: UNLOCK_COMPOSER, ready: document.readyState };
  } catch (error) {
    return { error: String(error && error.message ? error.message : error) };
  }
})();
"""


def _label_key(label: str) -> str:
    return " ".join(label.split()).lower()


def watcher_script(accents: dict, property_name: str = PROPERTY, hide_usage_banner: bool = False,
                   native_labels=(), route_accents: dict | None = None, unlock_composer: bool = False,
                   preserve_native_notices: bool = False, route_labels: dict | None = None) -> str:
    table = {_label_key(label): colour for label, colour in accents.items()}
    routes = {_label_key(route): colour for route, colour in (route_accents or {}).items()}
    # Slug -> composer label, for the picker's data-model-selection-label.
    # Only labels the accent table knows are kept.
    slugs = {_label_key(route): _label_key(label) for route, label in (route_labels or {}).items()
             if isinstance(route, str) and isinstance(label, str) and _label_key(label) in table}
    native = {}
    for label in native_labels:
        key = _label_key(label)
        if key:
            native[re.sub(r"[-\s]+", " ", key)] = key
            table.setdefault(key, NATIVE_CODEX_ACCENT)
    ultras = ultra_map(table)
    # Native Codex keeps the requested violet at every effort, including
    # Ultra; its animated highlight supplies the distinction at the top.
    for key in table:
        if re.sub(r"[-\s]+", " ", key) in native and table[key].upper() == NATIVE_CODEX_ACCENT:
            ultras[key] = {"dark": NATIVE_CODEX_ACCENT, "light": NATIVE_CODEX_ACCENT}
    palette_hues = {colour.upper(): str(hue) for colour, hue in
                    hue_map({value: value for value in [*table.values(), *routes.values()]}).items()}
    css = picker_css() + shimmer_css() + activity_glyph_css() + ultra_css() + sidebar_spinner_css() + (usage_banner_css(preserve_native_notices) if hide_usage_banner else "")
    return (_WATCHER.replace("__HUB_ACCENTS__", json.dumps(table, ensure_ascii=False))
            .replace("__HUB_ROUTE_ACCENTS__", json.dumps(routes, ensure_ascii=False))
            .replace("__HUB_ROUTE_LABELS__", json.dumps(slugs, ensure_ascii=False))
            .replace("__HUB_ROUTE_HUES__", json.dumps(hue_map(routes)))
            .replace("__HUB_PALETTE_HUES__", json.dumps(palette_hues))
            .replace("__HUB_NATIVE_LABELS__", json.dumps(native, ensure_ascii=False))
            .replace("__HUB_ULTRA__", json.dumps(ultras, ensure_ascii=False))
            .replace("__HUB_STYLE_CSS__", json.dumps(css))
            .replace("__HUB_USAGE_SELECTOR__", json.dumps(usage_banner_selector(preserve_native_notices) if hide_usage_banner else ""))
            .replace("__HUB_USAGE_MARK__", USAGE_MARK)
            .replace("__HUB_PRESERVE_NATIVE_NOTICES__", json.dumps(bool(preserve_native_notices)))
            .replace("__HUB_UNLOCK_COMPOSER__", json.dumps(bool(unlock_composer)))
            .replace("__HUB_HUES__", json.dumps(hue_map(table)))
            .replace("__HUB_HUE_PROPERTY__", HUE_PROPERTY)
            .replace("__HUB_GLYPH_SELECTOR__", json.dumps(activity_glyph_selector()))
            .replace("__HUB_TAB_PANEL_SELECTOR__", json.dumps(TAB_PANEL_SELECTOR))
            .replace("__HUB_CHILD_PANEL_SELECTOR__", json.dumps(CHILD_PANEL_SELECTOR))
            .replace("__HUB_SUBAGENT_MODEL_SELECTOR__", json.dumps(SUBAGENT_MODEL_SELECTOR))
            .replace("__HUB_SUBAGENT_DETAIL_SELECTOR__", json.dumps(SUBAGENT_DETAIL_SELECTOR))
            .replace("__HUB_SIDEBAR_ROW__", SIDEBAR_ROW)
            .replace("__HUB_SIDEBAR_ID__", SIDEBAR_ID)
            .replace("__HUB_SIDEBAR_HOST__", SIDEBAR_HOST)
            .replace("__HUB_SIDEBAR_KIND__", SIDEBAR_KIND)
            .replace("__HUB_SIDEBAR_MARK__", SIDEBAR_MARK)
            .replace("__HUB_SIDEBAR_PROPERTY__", SIDEBAR_ACCENT_PROPERTY)
            .replace("__HUB_SIDEBAR_SPINNER__", json.dumps(SIDEBAR_SPINNER))
            .replace("__HUB_THEME_ATTRIBUTE__", THEME_ATTRIBUTE)
            .replace("__HUB_ACCENT_PROPERTY__", ACCENT_PROPERTY)
            .replace("__HUB_ULTRA_ACCENT_PROPERTY__", ULTRA_ACCENT_PROPERTY)
            .replace("__HUB_ULTRA_PROPERTY__", ULTRA_PROPERTY)
            .replace("__HUB_ULTRA_MARK__", ULTRA_MARK)
            .replace("__HUB_PICKER_PROPERTIES__", json.dumps(list(PICKER_PROPERTIES)))
            .replace("__HUB_PROPERTY__", property_name))


def executable_path(app_path: Path) -> Path:
    """The binary inside an .app bundle, from its Info.plist."""
    info = app_path / "Contents" / "Info.plist"
    try:
        with info.open("rb") as stream:
            name = plistlib.load(stream).get("CFBundleExecutable")
    except (OSError, ValueError) as exc:
        raise ValueError(f"Cannot read {info.name}; is this an app bundle?") from exc
    if not isinstance(name, str) or not name:
        raise ValueError("The app bundle does not name its executable.")
    binary = app_path / "Contents" / "MacOS" / name
    if not os.access(binary, os.X_OK):
        raise ValueError("The app's executable is missing or not runnable.")
    return binary


def child_environment(app_path: Path | None = None) -> dict:
    """The environment a LaunchServices launch would give the app.

    Only the login session's basics pass through, with launchd's PATH, plus
    the bundle's own ``LSEnvironment`` entries (which a direct spawn would
    otherwise drop). Nothing from the hub's process reaches the app.
    """
    environment = {key: os.environ[key] for key in _ENVIRONMENT_KEYS if key in os.environ}
    environment["PATH"] = _LAUNCHD_PATH
    if app_path is not None:
        try:
            with (app_path / "Contents" / "Info.plist").open("rb") as stream:
                extra = plistlib.load(stream).get("LSEnvironment") or {}
        except (OSError, ValueError):
            extra = {}
        if isinstance(extra, dict):
            environment.update({key: str(value) for key, value in extra.items() if isinstance(key, str)})
    return environment


class DevToolsPipe:
    """NUL-delimited JSON over the two descriptors Chromium's pipe uses.

    The browser reads commands from its fd 3 and writes responses and
    events to its fd 4; this end holds the other side of each pipe.
    """

    def __init__(self, read_fd: int, write_fd: int):
        self.read_fd = read_fd
        self.write_fd = write_fd
        self.buffer = b""
        self.next_id = 0

    def send(self, method: str, params: dict | None = None, session_id: str | None = None) -> int:
        self.next_id += 1
        message = {"id": self.next_id, "method": method, "params": params or {}}
        if session_id:
            message["sessionId"] = session_id
        data = json.dumps(message).encode() + b"\0"
        while data:
            written = os.write(self.write_fd, data)
            data = data[written:]
        return self.next_id

    def poll(self, timeout: float) -> list[dict]:
        ready, _, _ = select.select([self.read_fd], [], [], timeout)
        if not ready:
            return []
        chunk = os.read(self.read_fd, 65536)
        if not chunk:
            raise EOFError("The DevTools pipe closed.")
        self.buffer += chunk
        messages = []
        while b"\0" in self.buffer:
            raw, self.buffer = self.buffer.split(b"\0", 1)
            try:
                message = json.loads(raw)
            except ValueError:
                continue
            if isinstance(message, dict):
                messages.append(message)
        return messages

    def close(self) -> None:
        for fd in (self.read_fd, self.write_fd):
            try:
                os.close(fd)
            except OSError:
                pass


class AccentBridge:
    """Attach to the app's own windows and install the watcher in each.

    Auto-attach covers windows that exist and windows still to come. Only
    page targets showing the app's own ``app://-/`` documents keep their
    session; anything else (sandboxed app frames, browser-panel windows on
    outside sites, workers) is detached again at once.
    """

    def __init__(self, pipe: DevToolsPipe, script: str, emit=None, *, sidebar_accents=None,
                 child_accents=None, recent_previews=None, quick_window=None, quick_host=None):
        self.pipe = pipe
        self.script = script
        self.emit = emit or (lambda event: None)
        self.sidebar_accents = sidebar_accents
        self.child_accents = child_accents
        self.child_next_poll = 0.0
        self.quick = None
        # The Hub's panel channel (codex_quick_host) and the separate
        # quick-composer window (codex_quick_window) share the pipe; both are
        # created before the pipe exists, so they are bound here.
        self.host = quick_host
        if self.host is not None:
            self.host.pipe = pipe
            self.host.emit = self.emit
        self.window = quick_window
        if self.window is not None:
            self.window.pipe = pipe
            self.window.emit = self.emit
            self.window.host = self.host
        if recent_previews is not None:
            from codex_quick_bridge import QuickComposerBridge
            self.quick = QuickComposerBridge(pipe, recent_previews, self.emit, window=self.window, host=self.host,
                                             accents=sidebar_accents)
        self.sidebar_next_poll = 0.0
        self.pending: dict[int, tuple[str, str | None]] = {}
        # When each sidebar request went out, so one lost reply cannot stop a
        # window's polling for the rest of the session; and the last status
        # each window reported, so only a change is logged.
        self.sidebar_sent: dict[int, float] = {}
        self.sidebar_status: dict[str, str] = {}
        self.sidebar_requested: dict[str, int | None] = {}
        self.injected: set[str] = set()

    def start(self) -> None:
        params = dict(_AUTO_ATTACH, filter=[{"type": "page"}])
        self.pending[self.pipe.send("Target.setAutoAttach", params)] = ("autoattach", None)

    @staticmethod
    def wanted(info: dict) -> bool:
        url = info.get("url") or ""
        return info.get("type") == "page" and (url in ("", "about:blank") or url.startswith(_APP_ORIGIN))

    def handle(self, message: dict) -> None:
        if self.host is not None and self.host.handle(message):
            return
        if self.window is not None and self.window.handle(message):
            return
        if self.quick is not None and self.quick.handle(message):
            return
        method = message.get("method")
        params = message.get("params") or {}
        if method == "Target.attachedToTarget":
            self._attached(params.get("sessionId"), params.get("targetInfo") or {})
            return
        if method == "Target.detachedFromTarget":
            self.injected.discard(params.get("sessionId") or "")
            if self.window is not None:
                self.window.detach(params.get("sessionId") or "")
            if self.host is not None:
                self.host.detach(params.get("sessionId") or "")
            return
        if method in ("Page.domContentEventFired", "Page.loadEventFired"):
            # The evaluate sent at attach time can land before the first
            # document exists; the script is idempotent, so run it again once
            # the document is there.
            session_id = message.get("sessionId")
            if session_id in self.injected:
                self._evaluate(session_id)
            return
        identifier = message.get("id")
        if identifier not in self.pending:
            return
        kind, session_id = self.pending.pop(identifier)
        self.sidebar_sent.pop(identifier, None)
        if message.get("error"):
            if kind == "autoattach":
                # A protocol without the target filter: attach to everything
                # and sort the targets out as they arrive.
                self.pending[self.pipe.send("Target.setAutoAttach", dict(_AUTO_ATTACH))] = ("autoattach-unfiltered", None)
                return
            self.emit({"event": "error", "stage": kind, "message": message["error"].get("message", "")})
            return
        if kind == "evaluate":
            result = message.get("result") or {}
            exception = result.get("exceptionDetails")
            if exception:
                detail = (exception.get("exception") or {}).get("description") or exception.get("text", "")
                self.emit({"event": "error", "stage": "evaluate", "session": session_id, "message": str(detail)[:300],
                           "line": exception.get("lineNumber"), "column": exception.get("columnNumber")})
            else:
                self.emit({"event": "injected", "session": session_id, "result": (result.get("result") or {}).get("value")})
        elif kind == "sidebar-read" and session_id in self.injected:
            identifiers = ((message.get("result") or {}).get("result") or {}).get("value")
            # A failed read replaces the previous palette with an empty one;
            # stale ownership must never masquerade as a known provider.
            try:
                colours = self.sidebar_accents(identifiers) if self.sidebar_accents else {}
            except Exception:
                colours = {}
            self.sidebar_requested[session_id] = len(identifiers) if isinstance(identifiers, list) else None
            self._sidebar_evaluate(session_id, "setSidebarAccents", json.dumps(colours), "sidebar-write")
        elif kind == "sidebar-write" and session_id in self.injected:
            status = ((message.get("result") or {}).get("result") or {}).get("value")
            if isinstance(status, dict):
                event = {"event": "sidebar", "session": session_id,
                         "requested": self.sidebar_requested.get(session_id), **status}
                key = json.dumps(event, sort_keys=True)
                if self.sidebar_status.get(session_id) != key:
                    self.sidebar_status[session_id] = key
                    self.emit(event)
        elif kind == "child-read" and session_id in self.injected:
            identifiers = ((message.get("result") or {}).get("result") or {}).get("value")
            try:
                colours = self.child_accents(identifiers) if self.child_accents else {}
            except Exception:
                colours = {}
            self._sidebar_evaluate(session_id, "setChildAccents", json.dumps(colours), "child-write")

    def _sidebar_evaluate(self, session_id, method, argument, kind):
        # Repeat the origin/frame guard for each poll: an attached page can
        # navigate after initial injection. Only an installed watcher is used.
        expression = ("(() => { if (window !== window.top || !/^app:\\/\\/-\\//.test(String(location.href))) return null; "
                      f"return window.__providerHubAccent?.{method}?.({argument}); }})()")
        identifier = self.pipe.send("Runtime.evaluate", {"expression": expression,
                                    "returnByValue": True, "timeout": 1000}, session_id=session_id)
        self.pending[identifier] = (kind, session_id)
        self.sidebar_sent[identifier] = time.monotonic()

    def refresh_sidebar(self):
        now = time.monotonic()
        if self.sidebar_accents is None or now < self.sidebar_next_poll:
            return
        self.sidebar_next_poll = now + 2.0
        for identifier, sent in list(self.sidebar_sent.items()):
            if now - sent > 10.0:
                kind, session_id = self.pending.pop(identifier, (None, None))
                del self.sidebar_sent[identifier]
                if kind is not None:
                    self.emit({"event": "error", "stage": kind, "session": session_id, "message": "no reply in 10 s; polling again"})
        for session_id in self.injected:
            if any(kind.startswith("sidebar-") and owner == session_id for kind, owner in self.pending.values()):
                continue
            self._sidebar_evaluate(session_id, "sidebarThreadIds", "", "sidebar-read")

    def refresh_extras(self):
        if self.quick is not None:
            self.quick.refresh(self.injected)
        now = time.monotonic()
        if self.child_accents is None or now < self.child_next_poll:
            return
        self.child_next_poll = now + 2.0
        for identifier, sent in list(self.sidebar_sent.items()):
            if now - sent > 10.0 and self.pending.get(identifier, ("", None))[0].startswith("child-"):
                self.pending.pop(identifier, None)
                self.sidebar_sent.pop(identifier, None)
        for session_id in self.injected:
            if any(kind.startswith("child-") and owner == session_id for kind, owner in self.pending.values()):
                continue
            self._sidebar_evaluate(session_id, "childThreadIds", "", "child-read")

    def _evaluate(self, session_id: str) -> None:
        self.pending[self.pipe.send("Runtime.evaluate", {"expression": self.script, "returnByValue": True}, session_id=session_id)] = ("evaluate", session_id)

    def _attached(self, session_id, info: dict) -> None:
        if not session_id or session_id in self.injected:
            return
        if self.window is not None and self.window.wants_target(info):
            # Our own window: it gets Provider Hub's document, never the watcher.
            self.window.attached(session_id, info)
            return
        if not self.wanted(info):
            self.pipe.send("Target.detachFromTarget", {"sessionId": session_id})
            return
        self.injected.add(session_id)
        self.pipe.send("Page.enable", session_id=session_id)
        self.pipe.send("Page.addScriptToEvaluateOnNewDocument", {"source": self.script, "runImmediately": True}, session_id=session_id)
        self._evaluate(session_id)
        if self.window is not None:
            self.window.attach_main(session_id)
        if self.host is not None:
            self.host.attach_main(session_id)


def _parked(fd: int) -> int:
    """Move a pipe end above the numbers the child's pipe ends will take.

    A fresh process hands out 3 and 4 first, and dup2(3, 3) is a no-op that
    keeps the close-on-exec flag, so the child would find fd 3 closed.
    """
    if fd >= 10:
        return fd
    moved = fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 10)
    os.close(fd)
    return moved


def launch(binary: Path, arguments=(), environment: dict | None = None) -> tuple[int, DevToolsPipe]:
    """Spawn the app in its own session with the DevTools pipe on its fds 3
    and 4 and its stdio detached, the way a launch-services launch has it."""
    command_read, command_write = (_parked(fd) for fd in os.pipe())
    event_read, event_write = (_parked(fd) for fd in os.pipe())
    argv = [str(binary), _LAUNCH_SWITCH, *arguments]
    actions = [(os.POSIX_SPAWN_OPEN, 0, os.devnull, os.O_RDONLY, 0),
               (os.POSIX_SPAWN_OPEN, 1, os.devnull, os.O_WRONLY, 0),
               (os.POSIX_SPAWN_OPEN, 2, os.devnull, os.O_WRONLY, 0),
               (os.POSIX_SPAWN_DUP2, command_read, 3),
               (os.POSIX_SPAWN_DUP2, event_write, 4)]
    env = environment if environment is not None else child_environment()
    try:
        try:
            pid = os.posix_spawn(str(binary), argv, env, file_actions=actions, setsid=True)
        except NotImplementedError:
            pid = os.posix_spawn(str(binary), argv, env, file_actions=actions, setpgroup=0)
    finally:
        os.close(command_read)
        os.close(event_write)
    return pid, DevToolsPipe(event_read, command_write)


def already_running(binary: Path) -> bool:
    """The app on macOS takes no single-instance lock: a second copy on the
    same profile must never be spawned.

    A LaunchServices launch runs the binary by its full path, which ps
    reports as the command; the full argument list is checked as well.
    """
    target = str(binary)
    try:
        listing = subprocess.run(["/bin/ps", "-axo", "pid=,comm=,command="], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return False
    own = str(os.getpid())
    for line in listing.stdout.splitlines():
        pid, _, rest = line.strip().partition(" ")
        if pid == own:
            continue
        rest = rest.strip()
        if rest.startswith(target + " ") or rest == target:
            return True
    return False


def run(binary: Path, script: str, *, emit=None, arguments=(), environment=None, sidebar_accents=None,
        child_accents=None, recent_previews=None, quick_window=None, quick_host=None, host_input=None,
        poll_interval=0.25, launch_timeout=45.0, bridge_factory=None) -> int:
    """Launch the app, install the watcher, then stay attached until it exits.

    Returns the app's exit status. SIGTERM and SIGHUP are ignored once the
    app runs, a status sink that fails (the hub quit and took the helper's
    stdout with it) is dropped, and a message the bridge cannot handle is
    reported rather than raised: this helper's exit would close the pipe,
    which is the app's cue to quit, so only the app's own exit ends it.
    """
    sink = emit or (lambda event: None)

    def emit(event):
        try:
            sink(event)
        except Exception:
            pass

    pid, pipe = launch(binary, arguments, environment)
    emit({"event": "launched", "pid": pid})
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, signal.SIG_IGN)
    # Another Electron app (vibe_accent) reuses this loop with a bridge that
    # admits its own document origin instead of Codex's app://-/.
    bridge = (bridge_factory or AccentBridge)(pipe, script, emit, sidebar_accents=sidebar_accents,
                          child_accents=child_accents, recent_previews=recent_previews,
                          quick_window=quick_window, quick_host=quick_host)
    # The hub's commands arrive on this helper's stdin as JSON lines. A
    # closed stdin (an older hub, /dev/null, or a hub that has quit) simply
    # means no hub is listening.
    if quick_host is not None and host_input is None:
        from codex_quick_host import HostInput
        host_input = HostInput(0)
    started = time.monotonic()
    status = None
    try:
        try:
            bridge.start()
        except OSError as exc:
            # An app that exits at once (a running copy took the launch over,
            # or the switch was refused) closes the pipe before we can talk.
            emit({"event": "error", "stage": "start", "message": str(exc)})
        while True:
            try:
                messages = pipe.poll(poll_interval)
            except EOFError:
                break
            except OSError as exc:
                emit({"event": "error", "stage": "session", "message": str(exc)})
                break
            for message in messages:
                try:
                    bridge.handle(message)
                except Exception as exc:  # a surprise in the protocol must not end the helper
                    emit({"event": "error", "stage": "handle", "message": f"{type(exc).__name__}: {exc}"})
            if quick_host is not None and host_input is not None and not host_input.closed:
                try:
                    for command in host_input.poll():
                        quick_host.command(command)
                    if host_input.closed:
                        quick_host.disconnected()
                except Exception as exc:
                    emit({"event": "error", "stage": "host", "message": f"{type(exc).__name__}: {exc}"})
            try:
                bridge.refresh_sidebar()
                bridge.refresh_extras()
            except Exception as exc:
                emit({"event": "error", "stage": "sidebar", "message": f"{type(exc).__name__}: {exc}"})
            done, raw = os.waitpid(pid, os.WNOHANG)
            if done:
                status = raw
                break
            if not bridge.injected and time.monotonic() - started > launch_timeout:
                emit({"event": "error", "stage": "attach", "message": "No window accepted the watcher in time."})
                started = float("inf")
        if status is None:
            _, status = os.waitpid(pid, 0)
    finally:
        pipe.close()
    code = os.waitstatus_to_exitcode(status) if status is not None else 0
    emit({"event": "exited", "status": code})
    return code


def _print_event(event: dict) -> None:
    try:
        print(json.dumps(event), flush=True)
    except (OSError, ValueError):
        pass  # stdout is gone with the hub; the app must not follow


# Chat titles, previews and send outcomes go to the hub over stdout only.
_PRIVATE_EVENTS = frozenset({"quick-rows", "quick-result"})


def bridge_command(app_path: str, settings: dict, inventory: dict, emit=None, log_path: Path | None = None,
                   state_root: Path | None = None, **run_options) -> int:
    """Worker entry point: `gateway.py codex-accent --app <bundle>`.

    Events go to stdout as JSON lines and, when a log path is given, to that
    file as well, so a session can be inspected after the hub drained stdout.
    """
    stream = None
    if log_path is not None:
        try:
            stream = log_path.open("w")
        except OSError:
            stream = None
    base_emit = emit or _print_event

    def emit(event):  # noqa: F811 - the caller's sink plus the log file
        try:
            base_emit(event)
        except Exception:
            pass
        if stream is not None and event.get("event") not in _PRIVATE_EVENTS:
            try:
                stream.write(json.dumps(event) + "\n")
                stream.flush()
            except (OSError, ValueError):
                pass

    try:
        bundle = Path(app_path)
        binary = executable_path(bundle)
        if already_running(binary):
            emit({"event": "error", "stage": "launch", "message": "The app is already running; quit it first."})
            return 2
        colour_enabled = settings.get("codex_accent_slider", True) is True
        quick_enabled = settings.get("codex_quick_composer") is True
        window_enabled = quick_enabled and settings.get("codex_quick_composer_window") is True
        accents = accent_map(settings, inventory) if colour_enabled else {}
        routes = accent_map(settings, inventory, by_route=True) if colour_enabled else {}
        native_labels = native_codex_labels(inventory) if colour_enabled else []
        hide_banner = colour_enabled and settings.get("codex_hide_usage_banner") is True
        unlock = colour_enabled and settings.get("codex_unlock_composer") is True
        emit({"event": "accents", "count": len(accents), "usage_banner": "hidden" if hide_banner else "shown",
              "composer": "unlocked" if unlock else "app",
              "quick_composer": "window" if window_enabled else ("overlay" if quick_enabled else "off")})
        run_options.setdefault("environment", child_environment(bundle))
        if colour_enabled:
            run_options.setdefault("sidebar_accents", SidebarAccents(routes, native_labels))
            run_options.setdefault("child_accents", ChildAccents(routes, native_labels))
        script = watcher_script(accents, hide_usage_banner=hide_banner, unlock_composer=unlock,
                                native_labels=native_labels, route_accents=routes,
                                route_labels=route_label_map(settings, inventory),
                                preserve_native_notices=settings.get("codex_chatgpt_account") is True) if colour_enabled else "({ installed: true, colours: false })"
        if quick_enabled:
            from codex_desktop_actions import desktop_actions_script
            from codex_quick_composer import quick_composer_script
            from codex_recent_threads import RecentThreadPreviews
            from codex_quick_host import QuickHost
            run_options.setdefault("recent_previews", RecentThreadPreviews())
            run_options.setdefault("quick_host", QuickHost())
            if window_enabled:
                from codex_quick_window import QuickWindowBridge
                bounds_path = state_root / "quick-window.json" if state_root is not None else None
                run_options.setdefault("quick_window", QuickWindowBridge(state_path=bounds_path))
            script = ("(() => { const accent = " + script + "; "
                      + desktop_actions_script() + "; " + quick_composer_script(window_mode=window_enabled)
                      + "; return { installed: true, accent, quickComposer: true }; })()")
        return run(binary, script,
                   emit=emit, **run_options)
    finally:
        if stream is not None:
            stream.close()


if __name__ == "__main__":  # pragma: no cover - manual smoke run
    sys.exit(run(executable_path(Path(sys.argv[1])), watcher_script({}), emit=_print_event,
                 environment=child_environment(Path(sys.argv[1]))))
