"""Regression and performance threshold tests for Python startup, branding, inspect_state, and gateway catalogue."""
from __future__ import annotations

import copy
import json
from pathlib import Path
from statistics import median
import tempfile
import time
import unittest
from unittest import mock

import branding
import bridge_core
from chat_catalogue import chat_choices
import gateway
from hub_config import SLOTS, connection_signature, defaults
from providers import PROVIDERS
import vibe_profile


class BrandingCacheTests(unittest.TestCase):
    def setUp(self):
        with branding._CACHE_LOCK:
            branding._BRANDING_CACHE.clear()

    def test_resolve_presentation_caches_default_catalogue_and_skips_double_validation(self):
        with mock.patch.object(branding, "_validate_catalogue", wraps=branding._validate_catalogue) as validate:
            first = branding.resolve_presentation("mistral", "mistral-large-4")
            for _ in range(100):
                again = branding.resolve_presentation("mistral", "mistral-large-4")
                self.assertEqual(again, first)
        # One validation on cold load; zero re-validations across 100 resolutions.
        self.assertEqual(validate.call_count, 1)

    def test_load_branding_mutation_cannot_poison_cache(self):
        loaded = branding.load_branding()
        loaded["accents"]["mistral"] = "#000000"
        loaded["providers"]["mistral"]["displayProvider"] = "Poisoned"
        fresh = branding.resolve_presentation("mistral")
        self.assertEqual(fresh["displayProvider"], "Mistral")
        self.assertNotEqual(fresh["accent"], "#000000")

    def test_stat_invalidation_and_symlink_refusal(self):
        data = branding.load_branding()
        with tempfile.TemporaryDirectory() as tmpdir:
            path = Path(tmpdir) / "branding.json"
            path.write_text(json.dumps(data))
            first = branding.load_branding(path)
            self.assertEqual(first["providers"]["mistral"]["displayProvider"], "Mistral")

            # Replace file with updated provider display name; stat changes must invalidate cache.
            updated = copy.deepcopy(data)
            updated["providers"]["mistral"]["displayProvider"] = "Mistral Updated"
            replacement = Path(tmpdir) / "branding-new.json"
            replacement.write_text(json.dumps(updated))
            replacement.replace(path)
            second = branding.load_branding(path)
            self.assertEqual(second["providers"]["mistral"]["displayProvider"], "Mistral Updated")

            # Symlink must still fail closed even when target is valid and cached.
            link = Path(tmpdir) / "link.json"
            link.symlink_to(path)
            with self.assertRaises(branding.BrandingError):
                branding.load_branding(link)

    def test_cached_and_uncached_presentations_match_across_all_providers(self):
        raw = branding.load_branding()
        for provider_id in raw["providers"]:
            with self.subTest(provider=provider_id):
                self.assertEqual(
                    branding.resolve_presentation(provider_id),
                    branding.resolve_presentation(provider_id, catalogue=raw),
                )
        for rule in raw["modelBrandOverrides"]:
            sample_model = rule["needles"][0] + "-test-1"
            with self.subTest(rule=rule["id"]):
                self.assertEqual(
                    branding.resolve_presentation(rule["runtimeProvider"], sample_model),
                    branding.resolve_presentation(rule["runtimeProvider"], sample_model, catalogue=raw),
                )

    def test_branding_resolution_performance_threshold(self):
        # Warm once, then resolve 250 presentations (equivalent to full startup catalogue projection).
        branding.resolve_presentation("mistral", "mistral-large-4")
        models = [("mistral", f"mistral-model-{i}") for i in range(125)] + [
            ("openrouter", f"anthropic/claude-sonnet-{i}") for i in range(125)
        ]
        t0 = time.perf_counter()
        for provider, model in models:
            branding.resolve_presentation(provider, model)
        elapsed_ms = (time.perf_counter() - t0) * 1000
        self.assertLess(elapsed_ms, 80.0, f"250 branding resolutions regressed to {elapsed_ms:.1f} ms")


class InspectStateParallelismTests(unittest.TestCase):
    def test_inspect_state_overlaps_provider_and_app_probes(self):
        delay = 0.04

        def slow_creds(settings, provider_id):
            time.sleep(delay)
            return ("", f"mock-{provider_id}")

        def slow_claude_running():
            time.sleep(delay)
            return True

        def slow_vibe_status():
            time.sleep(delay)
            return {"vibe_app_path": None, "vibe_running": False, "vibe_profile_active": False,
                    "vibe_recovery_needed": False, "vibe_home": "/tmp/vibe"}

        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            with mock.patch.object(bridge_core, "load_settings", return_value=defaults(SLOTS, "mistral-large", 11438)), \
                    mock.patch.object(bridge_core, "claude_running", side_effect=slow_claude_running), \
                    mock.patch.object(bridge_core, "ClaudeProfile") as claude_profile, \
                    mock.patch.object(bridge_core, "vibe_settings", return_value={}), \
                    mock.patch.object(bridge_core, "credentials", side_effect=slow_creds), \
                    mock.patch.object(bridge_core, "cached_catalogue", return_value={"models": []}), \
                    mock.patch.object(bridge_core, "provider_presentations", return_value=[]), \
                    mock.patch.object(bridge_core, "model_labels", return_value={}), \
                    mock.patch.object(vibe_profile, "VibeProfile") as vibe_cls:
                claude_profile.return_value.active.return_value = False
                vibe_cls.return_value.status.side_effect = slow_vibe_status
                timings = []
                for _ in range(3):
                    t0 = time.perf_counter()
                    result = bridge_core.inspect_state(root)
                    timings.append(time.perf_counter() - t0)

        self.assertTrue(result["claude_running"])
        self.assertEqual(set(result["provider_states"]), set(PROVIDERS))
        self.assertFalse(result["provider_states"]["mistral"]["credential_found"])
        self.assertTrue(all(row["credential_found"] for provider, row in result["provider_states"].items()
                            if provider != "mistral"))
        # Sequential execution of len(PROVIDERS)+2 40 ms probes would exceed 0.65 s.
        self.assertLess(median(timings), 0.35, f"inspect_state did not parallelize probes: {timings} seconds")


class GatewayStartupDeduplicationTests(unittest.TestCase):
    def _seed_state(self, root: Path, model_count: int = 40) -> dict:
        settings = defaults(SLOTS, "deepseek-chat-0", 11438)
        settings["providers"]["deepseek"]["credential_mode"] = "keychain"
        settings["codex_catalogue"] = [f"deepseek/deepseek-chat-{i}" for i in range(min(model_count, 20))] + [
            "deepseek/retired-model-not-in-catalogue"
        ]
        settings["codex_model"] = "deepseek/deepseek-chat-0"
        bridge_core.atomic_json(root / "settings.json", settings)
        models = [
            {
                "id": f"deepseek-chat-{i}",
                "canonical_id": f"deepseek-chat-{i}",
                "display_name": f"DeepSeek Chat {i}",
                "aliases": [f"deepseek-chat-{i}"],
                "context": 131072,
                "tools": True,
            }
            for i in range(model_count)
        ]
        catalogue = {
            "provider_id": "deepseek",
            "connection_signature": connection_signature("deepseek", settings["providers"]["deepseek"]),
            "source": "provider",
            "models": models,
        }
        bridge_core.atomic_json(root / "catalogues" / "deepseek.json", catalogue)
        return settings

    def test_runtime_startup_avoids_duplicate_catalogue_and_seeds_chat_projection(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            self._seed_state(root, model_count=60)
            with mock.patch.object(gateway, "cached_catalogue", wraps=gateway.cached_catalogue) as cached_cat, \
                    mock.patch.object(bridge_core, "cached_catalogue", wraps=bridge_core.cached_catalogue) as bc_cat:
                t0 = time.perf_counter()
                runtime = gateway.Runtime(root)
                first_chat = runtime.chat_settings()
                elapsed_ms = (time.perf_counter() - t0) * 1000

            # Even with an omitted retired route in codex_catalogue, inventory is reused:
            # exactly 1 cached_catalogue call at Runtime.__init__ and 0 on the first chat_settings().
            self.assertEqual(cached_cat.call_count, 1)
            self.assertEqual(bc_cat.call_count, 0)
            self.assertIs(first_chat, runtime.settings)
            self.assertLess(elapsed_ms, 150.0, f"Runtime startup + chat_settings regressed to {elapsed_ms:.1f} ms")

    def test_chat_choices_performance_threshold(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            settings = self._seed_state(root, model_count=120)
            settings["codex_catalogue"] = [f"deepseek/deepseek-chat-{i}" for i in range(120)]
            bridge_core.atomic_json(root / "settings.json", settings)
            attached, _ = bridge_core.attach_model_specs(settings, root)
            t0 = time.perf_counter()
            rows = chat_choices(attached)
            elapsed_ms = (time.perf_counter() - t0) * 1000
            self.assertGreaterEqual(len(rows), 120)
            self.assertLess(elapsed_ms, 120.0, f"chat_choices(120 models) regressed to {elapsed_ms:.1f} ms")


if __name__ == "__main__":
    unittest.main()
