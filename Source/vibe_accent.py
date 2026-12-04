"""Provider accents and logos for the Vibe desktop app's picker and transcript.

Vibe (Mistral's Electron desktop app, ``ai.mistral.lechat.desktop``) draws
every model in its composer picker with one of its own pixel icons and fills
the selected row's radio with its orange checkbox token. Hub routes therefore
all look alike there, and its transcript's tool-call steps stay grey whatever
model ran them. This module gives them the Hub's presentation without touching
the app bundle, the way ``codex_accent`` does for the ChatGPT desktop app: the
app is spawned as a child of the worker with Chromium's
``--remote-debugging-pipe`` switch and a watcher script is installed in its
``lechat://app`` documents over that pipe. The pipe loop, the launch and the
LaunchServices-like environment are ``codex_accent``'s.

What the watcher keys on, observed in Vibe 1.3.0 and 1.8.0's renderer bundles
(``use-composer-goal-mode``, ``chat-input``, ``slider``, and
``enable-connector-task-callback`` chunks):

* Picker rows are ``role="menuitem"`` elements holding the model icon (an
  ``svg.size-4.shrink-0`` with ``data-icon-asset`` in 1.8.0), a truncated
  label, and either a ``ModelPickerSelectedCheck`` (``svg[role="img"]`` in
  1.8.0) or an ``<input type="radio">`` whose checked fill is its sibling
  ``<label>`` (1.3.0). The row's alias is read from its React fiber
  (``ModelRow``'s ``model.id`` prop or keyed fiber in 1.8.0; ``ModelMenuItems``
  key in 1.3.0). The Hub writes each route as its own alias (``vibe_catalogue``),
  so a Hub row is matched exactly by route; the label is the fallback.
* The composer pill (``button.group/model-picker``) and the menu's "Model"
  sub-trigger show the selected model's label, which is the config row's
  display name, or ``"<display name> (<alias>)"`` when two rows share a name.
  In 1.8.0 the effort text follows as a plain text node (painted via the CSS
  Custom Highlight API without mutating React's text nodes); in 1.3.0 it sits
  in a trailing ``text-subtle`` span.
* The inline Thinking slider in 1.8.0 renders ``div[role="group"]`` holding
  ``svg[data-icon-asset="thinking"]``, the current level label, and an
  ``AuraSlider`` whose filled bar is ``[data-slot="slider-range"]``. Both the
  filled bar and level label take the accent of the menu's currently selected
  model (falling back to the composer pill when no model rows are rendered).
* Tool steps render ``div[data-step-state][data-step-has-tool-icon]`` around a
  ``span.text-icon-default-muted`` glyph (or a ``svg`` check mark, or a spinner
  whose top border carries the colour); a running step's title is an
  ``.aura-shimmer`` span. Thread items carry ``data-thread-item-key``, and a
  model switch inserts a divider (``span[data-position]``) naming the new
  model's label, so each stretch of the transcript takes the accent of the
  model that ran it. A notice for a model no longer configured names its raw
  ``provider/model`` route, which resolves through the provider alone.

Vibe-native rows (its own Mistral models, configured or served) take the
Hub's Mistral presentation; rows of another provider in the user's own Vibe
configuration take that provider's presentation when the Hub knows it.
Logos are downscaled to small PNG data URIs (``sips``) and cached in the Hub's
state directory, so the watcher needs nothing from the network or the disk.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

from branding import load_branding, resolve_presentation
from codex_accent import AccentBridge, already_running, child_environment, executable_path, run
from hub_config import split_route
from vibe_catalogue import PROVIDER_ID, project_vibe

#: The only documents the watcher runs in: Vibe's bundled app surfaces.
#: Its other windows (about, alerts, dictation) load ``lechat://./out/...``.
APP_ORIGIN = "lechat://app"
_APP_ORIGIN_PATTERN = r"^lechat:\/\/app(?:[\/?#]|$)"
#: The variable Vibe reads the gateway token from (vibe_profile.TOKEN_ENV).
#: The helper forwards exactly this one from its own environment.
TOKEN_ENV = "PROVIDER_HUB_VIBE_TOKEN"
#: Vibe's own provider name for its first-party models.
NATIVE_PROVIDER = "mistral"
_HEX = re.compile(r"^#[0-9A-Fa-f]{6}$")
#: Picker icons are 16 pt; 64 px covers a 2x display with room for scale.
LOGO_PIXELS = 64
#: A source logo this small is embedded as it is when ``sips`` is missing.
_LOGO_RAW_LIMIT = 48_000


def _logo_uri(relative: str, cache_dir: Path | None, logo_root: Path) -> str | None:
    """A ``data:`` URI for one provider logo, downscaled and cached."""
    source = (logo_root / relative).resolve()
    try:
        if logo_root.resolve() not in source.parents:
            return None
        raw = source.read_bytes()
    except OSError:
        return None
    digest = hashlib.sha256(raw).hexdigest()[:24]
    small = None
    if cache_dir is not None:
        cached = cache_dir / f"{digest}-{LOGO_PIXELS}.png"
        try:
            if cached.is_file():
                small = cached.read_bytes()
            else:
                cache_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
                temporary = cached.with_suffix(".tmp.png")
                subprocess.run(["/usr/bin/sips", "-Z", str(LOGO_PIXELS), "-s", "format", "png", str(source),
                                "--out", str(temporary)], check=True, capture_output=True, timeout=20)
                os.replace(temporary, cached)
                small = cached.read_bytes()
        except (OSError, subprocess.SubprocessError):
            small = None
    if small is None:
        if len(raw) > _LOGO_RAW_LIMIT:
            return None
        small = raw
    return "data:image/png;base64," + base64.b64encode(small).decode("ascii")


class _Logos:
    """Logo URIs keyed by source path, so a logo shared by many rows is
    embedded in the script once."""

    def __init__(self, cache_dir: Path | None, logo_root: Path):
        self.cache_dir = cache_dir
        self.logo_root = logo_root
        self.uris: dict[str, str] = {}
        self.missing: set[str] = set()

    def key(self, relative) -> str | None:
        if not isinstance(relative, str) or not relative or relative in self.missing:
            return None
        if relative not in self.uris:
            uri = _logo_uri(relative, self.cache_dir, self.logo_root)
            if uri is None:
                self.missing.add(relative)
                return None
            self.uris[relative] = uri
        return relative


def _entry(presentation: dict, logos: _Logos) -> dict | None:
    """The watcher's view of one presentation: accent, logo keys, provider."""
    accent = presentation.get("accent")
    if not isinstance(accent, str) or not _HEX.match(accent):
        return None
    entry = {"accent": accent.upper(), "provider": str(presentation.get("displayProvider") or "")[:60]}
    logo = presentation.get("logo") or {}
    light = logos.key(logo.get("light"))
    if light:
        dark = logos.key(logo.get("dark")) or light
        scale = logo.get("scale")
        entry["logo"] = {"light": light, "dark": dark,
                         "scale": float(scale) if isinstance(scale, (int, float)) and 0.5 <= scale <= 2 else 1.0,
                         "template": logo.get("template") is True}
    return entry


def _vibe_rows(config_path: Path) -> list[dict]:
    """The ``[[models]]`` rows of Vibe's own configuration, read-only."""
    try:
        sys.path.insert(0, str(Path(__file__).with_name("vendor")))
        import tomlkit
        document = tomlkit.parse(config_path.read_text(encoding="utf-8")).unwrap()
    except Exception:
        return []
    rows = document.get("models")
    return [row for row in rows if isinstance(row, dict)] if isinstance(rows, list) else []


def accent_catalogue(settings: dict, inventory: dict, *, vibe_config: Path | None = None,
                     cache_dir: Path | None = None, logo_root: Path | None = None) -> dict:
    """Everything the watcher needs, keyed the way Vibe's DOM exposes it.

    ``routes`` maps a picker alias to its entry; ``labels`` maps the labels
    Vibe may show for a row (display name, and ``"name (alias)"`` for shared
    names) to that alias; ``native`` is the entry for Vibe's own models that
    no configuration row describes; ``foreign`` lists aliases the watcher
    must leave alone; ``logos`` holds the embedded images.
    """
    logos = _Logos(cache_dir, logo_root or Path(__file__).resolve().parent)
    overrides = settings.get("branding_overrides")
    known_providers = set((load_branding().get("providers") or {}).keys())
    entries = {entry.get("id"): entry for entry in inventory.get("models", []) if isinstance(entry, dict)}
    routes: dict[str, dict] = {}
    labels: dict[str, str] = {}
    foreign: list[str] = []

    def label(text, alias):
        if isinstance(text, str) and text.strip() and alias:
            labels.setdefault(text.strip(), alias)
            labels.setdefault(f"{text.strip()} ({alias})", alias)

    for row in project_vibe(settings, inventory)["models"]:
        route = row["route"]
        presentation = (entries.get(route) or {}).get("presentation")
        if not isinstance(presentation, dict) or "accent" not in presentation:
            provider, model = split_route(route)
            presentation = resolve_presentation(provider, model, overrides)
        entry = _entry(presentation, logos)
        if entry is None:
            continue
        routes[row["alias"]] = entry
        label(row["display_name"], row["alias"])

    if vibe_config is not None:
        for row in _vibe_rows(vibe_config):
            alias, provider = row.get("alias"), row.get("provider")
            if not isinstance(alias, str) or not alias or provider == PROVIDER_ID or alias in routes:
                continue
            if provider not in known_providers:
                foreign.append(alias)
                label(row.get("display_name") or alias, alias)
                continue
            name = row.get("name") if isinstance(row.get("name"), str) else alias
            try:
                presentation = resolve_presentation(provider, name, overrides)
            except Exception:
                foreign.append(alias)
                continue
            entry = _entry(presentation, logos)
            if entry is None:
                foreign.append(alias)
                continue
            routes[alias] = entry
            label(row.get("display_name") or alias, alias)

    native = _entry(resolve_presentation(NATIVE_PROVIDER, None, overrides), logos)
    # Provider-level entries for "provider/model" routes the catalogue no
    # longer lists (old "Model changed to" notices name them raw). Only the
    # providers this Hub is set up for, to keep the script small.
    provider_ids = {split_route(entry["id"])[0] for entry in entries.values()
                    if isinstance(entry.get("id"), str) and "/" in entry["id"]}
    provider_ids |= {key for key in (settings.get("providers") or {}) if isinstance(key, str)}
    providers = {}
    for provider in sorted(provider_ids & known_providers):
        try:
            entry = _entry(resolve_presentation(provider, None, overrides), logos)
        except Exception:
            entry = None
        if entry is not None:
            providers[provider] = entry
    return {"routes": routes, "labels": labels, "native": native, "providers": providers,
            "foreign": sorted(set(foreign)), "logos": logos.uris}


_WATCHER = r"""
(() => {
  const DATA = __DATA__;
  if (!new RegExp(__ORIGIN__).test(String(location.href))) return { installed: false };
  const existing = window.__providerHubVibe;
  if (existing) { existing.update(DATA); return existing.status(); }

  const LOGO = 'data-provider-hub-logo';
  const ITEM = 'data-provider-hub-item';
  const TURN = 'data-provider-hub-turn';
  const EFFORT = 'data-provider-hub-effort';
  const SLIDER = 'data-provider-hub-slider';
  const STYLE_ID = 'provider-hub-vibe-accent';
  const HIGHLIGHT_STYLE_ID = 'provider-hub-vibe-effort-highlights';
  const HIGHLIGHT_PREFIX = 'provider-hub-vibe-effort-';
  const NON_MODEL_ASSETS = ':not([data-icon-asset="thinking"]):not([data-icon-asset="ask"]):not([data-icon-asset="accept-edits"]):not([data-icon-asset="auto-approve"]):not([data-icon-asset="smart-approve"])';
  const ICON = `svg[class~="size-4"][class~="shrink-0"]:not([role="img"]):not([class~="absolute"]):not([class~="text-icon-default-subtle"])${NON_MODEL_ASSETS}`;
  const MODEL_ASSET = `svg[data-icon-asset]${NON_MODEL_ASSETS}`;
  const ROW_CHECK = 'svg[role="img"][class~="text-brand-500"], :scope > svg[role="img"]';
  const MENU_CHECK = '[role="menuitem"] > svg[role="img"], [role="menuitem"] svg[role="img"][class~="text-brand-500"]';
  const SLIDER_GROUP = '[role="group"]:has(svg[data-icon-asset="thinking"])';
  const TRIGGER = 'button[class~="group/model-picker"]';
  const SUB_TRIGGER = '[role="menuitem"][aria-haspopup]';
  const EFFORT_WORD = /^(?:off|low|medium|high|extra\s+high|xhigh|max)$/i;
  const STYLE = `
    svg[${LOGO}] { background-image: var(--provider-hub-logo-light) !important; background-repeat: no-repeat !important;
      background-position: center !important; background-size: var(--provider-hub-logo-size, 100%) !important; border-radius: 3px; }
    :is(.dark, [data-theme="dark"]) svg[${LOGO}] { background-image: var(--provider-hub-logo-dark) !important; }
    svg[${LOGO}] > * { opacity: 0 !important; }
    svg[${LOGO}="template"] { background-image: none !important; background-color: var(--provider-hub-accent) !important;
      -webkit-mask: var(--provider-hub-logo-light) center / var(--provider-hub-logo-size, 100%) no-repeat;
      mask: var(--provider-hub-logo-light) center / var(--provider-hub-logo-size, 100%) no-repeat; border-radius: 0; }
    svg[${LOGO}="tint"] { background: none !important; color: var(--provider-hub-accent) !important; }
    svg[${LOGO}="tint"] > * { opacity: 1 !important; }
    [${ITEM}] :has(> input[type="radio"]:checked) > label,
    [${ITEM}] input[type="radio"]:checked ~ label { background-color: var(--provider-hub-accent) !important; }
    [${ITEM}] svg[role="img"][class~="text-brand-500"],
    [${ITEM}] > svg[role="img"] { color: var(--provider-hub-accent) !important; }
    [${EFFORT}] { color: var(--provider-hub-accent) !important; }
    [${SLIDER}] [data-slot="slider-range"] { background-color: var(--provider-hub-accent) !important; }
    [${SLIDER}] [data-slot="slider-thumb"][data-focus-ring] > span { border-color: var(--provider-hub-accent) !important;
      box-shadow: 0 0 0 3px color-mix(in oklab, var(--provider-hub-accent) 45%, transparent) !important; }
    [${TURN}] [data-step-state] > span[class~="text-icon-default-muted"],
    [${TURN}] [data-step-state] > svg[class~="text-icon-default-muted"] { color: var(--provider-hub-turn-accent) !important; }
    [${TURN}] [data-step-state] > span[class~="animate-spin"] { border-top-color: var(--provider-hub-turn-accent) !important; }
    [${TURN}] .aura-shimmer { color: color-mix(in oklab, var(--provider-hub-turn-accent) 62%, var(--text-default, currentColor)) !important; }
  `;

  let data = DATA;
  let index = [];
  const learned = new Map();
  const registeredHighlights = new Set();
  const stats = { items: 0, icons: 0, sliders: 0, turns: 0, composer: null };

  const clean = (text) => String(text || '').replace(/\s+/g, ' ').trim();
  function reindex() {
    const pairs = new Map(Object.entries(data.labels || {}));
    for (const [label, alias] of learned) if (!pairs.has(label)) pairs.set(label, alias);
    index = [...pairs].filter(([label]) => label.length > 1).sort((a, b) => b[0].length - a[0].length);
  }
  const NATIVE = '__native__';
  const ROUTE = /(?:^|[\s(])([a-z0-9][a-z0-9-]*)\/[A-Za-z0-9][\w.:-]*/;
  const known = (alias) => Boolean(alias && (data.routes[alias] || (data.foreign || []).includes(alias)));
  function entryFor(alias) {
    if (!alias) return null;
    if (data.routes[alias]) return data.routes[alias];
    if (alias.startsWith('provider:')) return (data.providers || {})[alias.slice(9)] || null;
    if ((data.foreign || []).includes(alias)) return null;
    return data.native || null;
  }
  function matchInText(text) {
    const value = clean(text);
    if (!value) return null;
    for (const [label, alias] of index) if (value.includes(label)) return { alias, label };
    // A route the catalogue no longer lists still names its provider.
    const route = value.match(ROUTE);
    if (route && (data.providers || {})[route[1]]) return { alias: 'provider:' + route[1], label: route[0].trim() };
    return null;
  }
  function aliasInText(text) {
    const found = matchInText(text);
    return found ? found.alias : null;
  }
  // ModelRow (1.8.0) and ModelMenuItems (1.3.0) key each row by model.id,
  // the alias. Walk up from the row's host fiber to read ModelRow's model.id
  // prop or the keyed fiber (Radix wraps menuitem in slots and providers).
  function fiberKey(element) {
    const name = Object.keys(element).find((key) => key.startsWith('__reactFiber$'));
    let fiber = name ? element[name] : null;
    let first = null;
    for (let depth = 0; fiber && depth < 32; depth += 1, fiber = fiber.return) {
      const modelId = fiber.memoizedProps && fiber.memoizedProps.model && fiber.memoizedProps.model.id;
      if (typeof modelId === 'string' && modelId) return modelId;
      if (typeof fiber.key === 'string' && fiber.key) {
        if (known(fiber.key)) return fiber.key;
        if (first === null) first = fiber.key;
      }
    }
    return first;
  }
  function fiberSelectedModel(element) {
    const name = Object.keys(element).find((key) => key.startsWith('__reactFiber$'));
    let fiber = name ? element[name] : null;
    for (let depth = 0; fiber && depth < 32; depth += 1, fiber = fiber.return) {
      const selected = fiber.memoizedProps && fiber.memoizedProps.selection && fiber.memoizedProps.selection.selectedModel;
      if (selected && typeof selected.id === 'string' && selected.id) {
        return { id: selected.id, label: typeof selected.label === 'string' ? clean(selected.label) : '' };
      }
    }
    return null;
  }
  function setProperty(element, name, value) {
    if (element.style.getPropertyValue(name) !== value) element.style.setProperty(name, value);
  }
  function setAttribute(element, name, value) {
    if (element.getAttribute(name) !== value) element.setAttribute(name, value);
  }
  function unpaint(element, attribute, properties) {
    if (!element.hasAttribute(attribute)) return;
    element.removeAttribute(attribute);
    for (const name of properties) element.style.removeProperty(name);
  }
  const LOGO_PROPERTIES = ['--provider-hub-logo-light', '--provider-hub-logo-dark', '--provider-hub-logo-size', '--provider-hub-accent'];
  function paintIcon(svg, entry) {
    if (!svg) return;
    if (!entry) { unpaint(svg, LOGO, LOGO_PROPERTIES); return; }
    setProperty(svg, '--provider-hub-accent', entry.accent);
    const logo = entry.logo && data.logos[entry.logo.light];
    if (!logo) { setAttribute(svg, LOGO, 'tint'); return; }
    const dark = data.logos[entry.logo.dark] || logo;
    setProperty(svg, '--provider-hub-logo-light', `url("${logo}")`);
    setProperty(svg, '--provider-hub-logo-dark', `url("${dark}")`);
    setProperty(svg, '--provider-hub-logo-size', `${Math.round((entry.logo.scale || 1) * 100)}%`);
    setAttribute(svg, LOGO, entry.logo.template ? 'template' : 'image');
    stats.icons += 1;
  }

  function isModelRow(item, icon, labelNode) {
    if (!icon) return false;
    if (item.querySelector('input[type="radio"]')) return true;
    if (!item.matches('[role="menuitem"]') || !labelNode) return false;
    if (icon.matches(MODEL_ASSET)) return true;
    if (item.querySelector(ROW_CHECK)) return true;
    const menu = item.closest('[role="menu"]');
    if (menu && (menu.querySelector(SLIDER_GROUP) || menu.querySelector(MENU_CHECK))) return true;
    return false;
  }

  function paintMenu() {
    const menuSelected = new Map();
    const paintedItems = new Set();
    for (const item of document.querySelectorAll('[role^="menuitem"]')) {
      const icon = item.querySelector(ICON);
      const labelNode = item.querySelector('[class~="truncate"]');
      if (!isModelRow(item, icon, labelNode)) continue;
      const label = clean(labelNode?.textContent);
      const key = fiberKey(item);
      // A row nobody configured is one of Vibe's own served models.
      const alias = known(key) ? key : (aliasInText(label) || NATIVE);
      const entry = entryFor(alias);
      if (label && learned.get(label) !== alias) { learned.set(label, alias); reindex(); }
      paintIcon(icon, entry);
      if (entry) {
        setAttribute(item, ITEM, alias);
        setProperty(item, '--provider-hub-accent', entry.accent);
        paintedItems.add(item);
        stats.items += 1;
      } else unpaint(item, ITEM, ['--provider-hub-accent']);
      const radio = item.querySelector('input[type="radio"]');
      const selected = Boolean(item.querySelector(ROW_CHECK) || (radio && radio.checked));
      if (selected) menuSelected.set(item.closest('[role="menu"]') || null, alias);
    }
    return { menuSelected, paintedItems };
  }

  function resolveHostAlias(host) {
    const fromText = aliasInText(host.textContent);
    if (fromText) return fromText;
    if (host.matches(TRIGGER)) {
      const selected = fiberSelectedModel(host);
      if (selected) {
        const alias = known(selected.id) ? selected.id
          : (selected.label && aliasInText(selected.label))
          || (!selected.id.startsWith('__') && selected.id !== 'default' ? NATIVE : null);
        if (alias && selected.label && learned.get(selected.label) !== alias) {
          learned.set(selected.label, alias);
          reindex();
        }
        return alias;
      }
    }
    return null;
  }

  function paintSelected() {
    let composer = null;
    let openComposer = null;
    for (const host of document.querySelectorAll(`${TRIGGER}, ${SUB_TRIGGER}`)) {
      const icon = host.querySelector(ICON);
      const alias = resolveHostAlias(host);
      if (host.matches(TRIGGER) && alias) {
        if (composer === null) composer = alias;
        if (openComposer === null && (host.getAttribute('data-state') === 'open' || host.getAttribute('aria-expanded') === 'true')) {
          openComposer = alias;
        }
      }
      if (icon) paintIcon(icon, alias ? entryFor(alias) : null);
    }
    const active = openComposer || composer;
    stats.composer = active;
    return active;
  }

  function trimmedRange(node) {
    const raw = node.data || '';
    const start = raw.search(/\S/);
    if (start < 0) return null;
    const range = document.createRange();
    range.setStart(node, start);
    range.setEnd(node, raw.trimEnd().length);
    return range;
  }

  function pillEffortRange(label, alias) {
    // Direct Text nodes before any trailing badge span (e.g. Preview).
    const texts = [];
    for (const child of label.childNodes) {
      if (child.nodeType === 1) break;
      if (child.nodeType === 3) texts.push(child);
    }
    if (!texts.length) return null;
    let lastNonEmpty = -1;
    for (let i = texts.length - 1; i >= 0; i -= 1) {
      if (texts[i].data.trim()) { lastNonEmpty = i; break; }
    }
    if (lastNonEmpty < 0) return null;
    // Vibe 1.8.0 React output: [<ModelName/>, " ", <ReasoningEffortLabel/>].
    if (lastNonEmpty >= 2 && /^\s+$/.test(texts[lastNonEmpty - 1].data)) {
      if (texts.slice(0, lastNonEmpty - 1).some((node) => node.data.trim())) {
        return trimmedRange(texts[lastNonEmpty]);
      }
    }
    // Single/merged text node fallback ("Model High", "Model Extra high").
    if (texts.length === 1) {
      const node = texts[0];
      const raw = node.data || '';
      const matched = matchInText(raw);
      if (!matched || matched.alias !== alias) return null;
      const at = raw.indexOf(matched.label);
      if (at < 0) return null;
      const tailOffset = at + matched.label.length;
      const tail = raw.slice(tailOffset);
      const ws = tail.match(/^\s+/);
      if (!ws) return null;
      const word = tail.slice(ws[0].length).trimEnd();
      if (!EFFORT_WORD.test(word)) return null;
      const range = document.createRange();
      range.setStart(node, tailOffset + ws[0].length);
      range.setEnd(node, tailOffset + ws[0].length + word.length);
      return range;
    }
    return null;
  }

  function syncHighlights(entries) {
    if (typeof Highlight !== 'function' || !window.CSS || !CSS.highlights) return;
    const grouped = new Map();
    for (const { range, accent } of entries) {
      const hex = String(accent || '').toLowerCase();
      if (!/^#[0-9a-f]{6}$/.test(hex)) continue;
      const name = HIGHLIGHT_PREFIX + hex.slice(1);
      if (!grouped.has(name)) grouped.set(name, { accent: hex.toUpperCase(), ranges: [] });
      grouped.get(name).ranges.push(range);
    }
    for (const name of [...registeredHighlights]) {
      if (!grouped.has(name)) {
        CSS.highlights.delete(name);
        registeredHighlights.delete(name);
      }
    }
    let css = '';
    for (const [name, group] of grouped) {
      CSS.highlights.set(name, new Highlight(...group.ranges));
      registeredHighlights.add(name);
      css += `::highlight(${name}) { color: ${group.accent}; }\n`;
    }
    let style = document.getElementById(HIGHLIGHT_STYLE_ID);
    if (css) {
      if (!style && document.head) {
        style = document.createElement('style');
        style.id = HIGHLIGHT_STYLE_ID;
        document.head.appendChild(style);
      }
      if (style && style.textContent !== css) style.textContent = css;
    } else if (style && style.textContent !== '') {
      style.textContent = '';
    }
  }

  // Effort controls across Vibe 1.8.0 and 1.3.0:
  // * Composer pill: 1.8.0 renders [model, " ", effort, preview?] as plain text
  //   nodes (highlighted via CSS.highlights without touching React nodes);
  //   1.3.0 renders a trailing text-subtle span opening with " · ".
  // * 1.8.0 inline Thinking slider: a [role="group"] containing the thinking
  //   icon, current level span, and AuraSlider range bar, taking the accent of
  //   the currently selected model in that menu (falling back to composer).
  // * 1.3.0 Thinking sub-trigger and sub-menu checked radio.
  function paintEffort(composer, menuSelected, paintedItems) {
    const entry = composer ? entryFor(composer) : null;
    const targets = new Map();
    const effortRanges = [];
    for (const host of document.querySelectorAll(TRIGGER)) {
      const hostAlias = resolveHostAlias(host);
      const hostEntry = hostAlias ? entryFor(hostAlias) : null;
      if (!hostEntry) continue;
      const label = host.querySelector('span[class~="hidden"]');
      if (!label) continue;
      const level = label.lastElementChild;
      if (level && level.tagName === 'SPAN' && level.className.includes('text-subtle')
          && (label.childNodes.length === 1 || clean(level.textContent).startsWith('\u00b7'))) {
        targets.set(level, { alias: hostAlias, entry: hostEntry });
      } else {
        const range = pillEffortRange(label, hostAlias);
        if (range) effortRanges.push({ range, accent: hostEntry.accent });
      }
    }
    syncHighlights(effortRanges);
    const activeSliders = new Set();
    for (const group of document.querySelectorAll(SLIDER_GROUP)) {
      const menu = group.closest('[role="menu"]') || null;
      const alias = menuSelected.has(menu) ? menuSelected.get(menu) : composer;
      const sliderEntry = alias ? entryFor(alias) : null;
      if (sliderEntry) {
        setAttribute(group, SLIDER, alias);
        setProperty(group, '--provider-hub-accent', sliderEntry.accent);
        activeSliders.add(group);
        stats.sliders += 1;
        const icon = group.querySelector('svg[data-icon-asset="thinking"]');
        const row = icon && icon.parentElement;
        const level = row && row.children.length >= 3 ? row.lastElementChild : null;
        if (level && level.tagName === 'SPAN' && level.children.length === 0) {
          targets.set(level, { alias, entry: sliderEntry });
        }
      } else unpaint(group, SLIDER, ['--provider-hub-accent']);
    }
    for (const group of document.querySelectorAll(`[${SLIDER}]`)) {
      if (!activeSliders.has(group)) unpaint(group, SLIDER, ['--provider-hub-accent']);
    }
    if (entry) {
      for (const host of document.querySelectorAll(SUB_TRIGGER)) {
        if (!host.querySelector('svg[data-icon-asset="thinking"]')) continue;
        const level = host.querySelector('span[class~="flex-col"] > span:last-child');
        if (level && level.children.length === 0) targets.set(level, { alias: composer, entry });
      }
    }
    for (const [span, info] of targets) { setAttribute(span, EFFORT, info.alias); setProperty(span, '--provider-hub-accent', info.entry.accent); }
    for (const span of document.querySelectorAll(`[${EFFORT}]`)) if (!targets.has(span)) unpaint(span, EFFORT, ['--provider-hub-accent']);
    // The thinking sub-menu's checked radio. Other composer menus (approval
    // policy) also hold icon-less radio rows, so only while the Thinking
    // sub-trigger reports its sub-menu open (Radix data-state="open").
    const thinkingOpen = [...document.querySelectorAll(SUB_TRIGGER)].some((host) =>
      host.getAttribute('data-state') === 'open' && host.querySelector('svg[data-icon-asset="thinking"]'));
    for (const input of document.querySelectorAll('[role^="menuitem"] input[type="radio"]')) {
      const item = input.closest('[role^="menuitem"]');
      if (!item || item.querySelector(ICON)) continue;
      if (entry && thinkingOpen) {
        setAttribute(item, ITEM, composer);
        setProperty(item, '--provider-hub-accent', entry.accent);
        paintedItems.add(item);
      } else unpaint(item, ITEM, ['--provider-hub-accent']);
    }
    for (const item of document.querySelectorAll(`[${ITEM}]`)) if (!paintedItems.has(item)) unpaint(item, ITEM, ['--provider-hub-accent']);
  }

  function paintTurns(composer) {
    const items = [...document.querySelectorAll('[data-thread-item-key]')];
    const notices = items.map((item) => {
      for (const divider of item.querySelectorAll('span[data-position]')) {
        const alias = aliasInText(divider.textContent);
        if (alias) return alias;
      }
      return null;
    });
    // Before the first "Model changed to" notice the model is the one the
    // session started on, which the page no longer names; with no notice at
    // all it is the composer's.
    let current = notices.some(Boolean) ? null : composer;
    let painted = 0;
    items.forEach((item, position) => {
      if (notices[position]) current = notices[position];
      const entry = entryFor(current);
      if (entry) {
        setAttribute(item, TURN, current);
        setProperty(item, '--provider-hub-turn-accent', entry.accent);
        painted += 1;
      } else unpaint(item, TURN, ['--provider-hub-turn-accent']);
    });
    stats.turns = painted;
  }

  function paint() {
    stats.items = 0; stats.icons = 0; stats.sliders = 0;
    try {
      if (!document.getElementById(STYLE_ID) && document.head) {
        const style = document.createElement('style');
        style.id = STYLE_ID;
        style.textContent = STYLE;
        document.head.appendChild(style);
      }
      const { menuSelected, paintedItems } = paintMenu();
      const composer = paintSelected();
      paintEffort(composer, menuSelected, paintedItems);
      paintTurns(composer);
    } catch (error) {
      stats.error = String(error && error.message || error).slice(0, 200);
    }
  }

  let scheduled = false;
  function schedule() {
    if (scheduled) return;
    scheduled = true;
    requestAnimationFrame(() => { scheduled = false; paint(); });
  }
  const observer = new MutationObserver(schedule);
  function observe() {
    const root = document.documentElement;
    if (!root) return false;
    observer.observe(root, { childList: true, subtree: true, characterData: true,
                             attributes: true, attributeFilter: ['aria-checked', 'aria-expanded', 'data-state', 'value', 'class'] });
    return true;
  }
  if (!observe()) document.addEventListener('DOMContentLoaded', () => { observe(); schedule(); }, { once: true });
  reindex();
  paint();

  window.__providerHubVibe = {
    update(next) { data = next; reindex(); paint(); },
    status() { return { installed: true, routes: Object.keys(data.routes).length, logos: Object.keys(data.logos).length,
                        providers: Object.keys(data.providers || {}).length, native: Boolean(data.native), ...stats }; },
  };
  return window.__providerHubVibe.status();
})()
"""


def watcher_script(catalogue: dict) -> str:
    """The watcher, with the catalogue embedded as a JSON literal."""
    data = json.dumps(catalogue, separators=(",", ":"), sort_keys=True).replace("</", "<\\/")
    return (_WATCHER.replace("__ORIGIN__", json.dumps(_APP_ORIGIN_PATTERN))
            .replace("__DATA__", data))


class VibeBridge(AccentBridge):
    """``AccentBridge`` admitting Vibe's ``lechat://app`` documents.

    Every other target (its about, alert and dictation windows, embedded
    sites, workers) is detached at once; the script checks the origin again
    on every document a kept target loads.
    """

    @staticmethod
    def wanted(info: dict) -> bool:
        url = info.get("url") or ""
        return info.get("type") == "page" and (url in ("", "about:blank") or bool(re.match(_APP_ORIGIN_PATTERN, url)))


def vibe_environment(bundle: Path) -> dict:
    """A LaunchServices-like environment plus the gateway token, nothing else."""
    environment = child_environment(bundle)
    token = os.environ.get(TOKEN_ENV)
    if token:
        environment[TOKEN_ENV] = token
    return environment


def _print_event(event: dict) -> None:
    try:
        print(json.dumps(event), flush=True)
    except (OSError, ValueError):
        pass  # stdout is gone with the hub; the app must not follow


def bridge_command(app_path: str, settings: dict, inventory: dict, emit=None, log_path: Path | None = None,
                   state_root: Path | None = None, vibe_config: Path | None = None, **run_options) -> int:
    """Worker entry point: ``gateway.py vibe-accent --app <bundle>``.

    Long-lived like ``codex-accent``: the exit status is the app's, and events
    go to stdout as JSON lines and to ``log_path`` when given.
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
        if stream is not None:
            try:
                stream.write(json.dumps(event) + "\n")
                stream.flush()
            except (OSError, ValueError):
                pass

    try:
        bundle = Path(app_path)
        binary = executable_path(bundle)
        if already_running(binary):
            emit({"event": "error", "stage": "launch", "message": "Vibe is already running; quit it first."})
            return 2
        if vibe_config is None:
            from vibe_profile import vibe_home
            vibe_config = vibe_home() / "config.toml"
        cache_dir = state_root / "vibe-logos" if state_root is not None else None
        catalogue = accent_catalogue(settings, inventory, vibe_config=vibe_config, cache_dir=cache_dir)
        emit({"event": "accents", "routes": len(catalogue["routes"]), "logos": len(catalogue["logos"]),
              "native": catalogue["native"] is not None})
        run_options.setdefault("environment", vibe_environment(bundle))
        run_options.setdefault("bridge_factory", VibeBridge)
        return run(binary, watcher_script(catalogue), emit=emit, **run_options)
    finally:
        if stream is not None:
            stream.close()
