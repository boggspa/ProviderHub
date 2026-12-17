"""Desktop effort slider mapping for Vibe, DeepSeek, and Ollama Cloud."""
import unittest

from effort_map import (
    CEREBRAS_EFFORT_ALIASES,
    DEEPSEEK_EFFORT_ALIASES,
    EFFORT_ORDER,
    MISTRAL_EFFORT_ALIASES,
    MISTRAL_5_EFFORTS,
    MISTRAL_GLM_EFFORTS,
    MISTRAL_LARGE_4_EFFORTS,
    MISTRAL_NARROW_EFFORTS,
    MISTRAL_REASONING_EFFORTS,
    cap_high_end,
    display_effort_modes,
    nearest_effort,
    map_effort,
    mistral_effort_modes,
    mistral_ladder_for_model,
    mistral_wire_effort,
    ollama_effort_modes,
)
from providers import ProviderError, discover, prepare_request
from test_providers import text_prompt
from protocol import BridgeError, translate_request
from test_bridge import config, prompt
from codex_catalogue import project_codex
from hub_config import defaults, project_catalogue
from bridge_core import SLOTS


class EffortMapUnitTests(unittest.TestCase):
    def test_high_only_display_fallbacks_preserve_native_metadata(self):
        for modes in (["high"], ["none", "high"]):
            with self.subTest(modes=modes):
                spec = {"reasoning": True, "effort_modes": list(modes)}
                expected = [rank for rank in EFFORT_ORDER if rank != "none" or "none" in modes]
                self.assertEqual(display_effort_modes(spec), expected)
                self.assertEqual(spec["effort_modes"], modes)
        self.assertEqual(display_effort_modes({"reasoning": False, "effort_modes": ["high"]}), [])
        self.assertEqual(display_effort_modes({"reasoning": True}), [])
        self.assertEqual(display_effort_modes({"effort_modes": ["low", "high"]}), ["low", "high"])

    def test_vibe_ranks_are_off_low_medium_high_max(self):
        self.assertEqual(MISTRAL_REASONING_EFFORTS, ["none", "low", "medium", "high", "max"])
        self.assertNotIn("xhigh", MISTRAL_REASONING_EFFORTS)
        self.assertNotIn("ultra", MISTRAL_REASONING_EFFORTS)
        # The picker keeps all five ranks, but the wire collapses to the
        # only two values the Mistral API accepts (anything else 400s).
        for requested, expected in (
            ("none", "none"), ("minimal", "none"), ("low", "none"),
            ("medium", "high"), ("high", "high"),
            ("xhigh", "high"), ("max", "high"), ("ultra", "high"),
        ):
            self.assertEqual(map_effort(requested, MISTRAL_REASONING_EFFORTS, MISTRAL_EFFORT_ALIASES), expected)

    def test_deepseek_maps_claude_chatgpt_ranks_onto_native_set(self):
        supported = ["none", "low", "high", "max"]
        for requested, expected in (
            ("minimal", "low"), ("low", "low"), ("medium", "high"),
            ("high", "high"), ("xhigh", "high"), ("max", "max"), ("ultra", "max"),
        ):
            self.assertEqual(map_effort(requested, supported, DEEPSEEK_EFFORT_ALIASES), expected)

    def test_ollama_thinking_models_advertise_slider_ranks(self):
        self.assertEqual(
            ollama_effort_modes("deepseek-v4-pro:cloud", True),
            ["none", "low", "high", "max"],
        )
        self.assertEqual(
            ollama_effort_modes("gpt-oss:120b-cloud", True),
            ["low", "medium", "high"],
        )
        self.assertEqual(
            ollama_effort_modes("kimi-k3:cloud", True),
            ["none", "low", "medium", "high", "max"],
        )
        self.assertEqual(ollama_effort_modes("plain:latest", False), [])

    def test_mistral_effort_ladders_are_model_specific(self):
        # Full Off | Low | Medium | High | Max ladder: GLM 5.2 (Mistral hosted),
        # Mistral Medium 3.5, Mistral Small 4. Includes the versioned API IDs
        # from Mistral's model cards and qualified hub routes.
        for identifier in ("glm-5-2", "zai-glm-5-2", "mistral-medium-latest",
                           "mistral-medium-3", "mistral-medium-3-5",
                           "mistral-medium-3-5-26-04", "mistral-medium-2604",
                           "mistral-small-latest", "mistral-small-2603",
                           "mistral-small-4", "mistral/mistral-medium-2604",
                           "mistral/glm-5-2"):
            with self.subTest(identifier=identifier):
                self.assertEqual(
                    mistral_effort_modes(identifier, True),
                    list(MISTRAL_REASONING_EFFORTS),
                )
        # Also match spaced model names (e.g., from Vibe/Codex UI display names).
        for identifier in ("Mistral Medium 3.5", "Mistral Small 4", "GLM 5.2"):
            with self.subTest(identifier=identifier):
                self.assertEqual(
                    mistral_effort_modes(identifier, True),
                    list(MISTRAL_REASONING_EFFORTS),
                )
        # Off | High principle: every other Mistral reasoning model.
        for identifier in ("mistral-large-2512", "mistral-large-3", "codestral-2508",
                           "codestral-latest", "labs-leanstral-1-5-1", "ministral-14b-2512"):
            with self.subTest(identifier=identifier):
                self.assertEqual(
                    mistral_effort_modes(identifier, True),
                    list(MISTRAL_NARROW_EFFORTS),
                )
        # Spaced narrow models also match correctly.
        self.assertEqual(
            mistral_effort_modes("Mistral Large 3", True),
            list(MISTRAL_NARROW_EFFORTS),
        )
        # Native forced-thinking GLM 5.3/5.4 ladder: Low | High | Max (no Off).
        for identifier in (
            "zai-glm-5-3", "zai-glm-5-3-flash", "zai-glm-5-4", "zai-glm-5-4-flash",
            "glm-5-3", "glm-5-4", "zai-glm-5", "zai-glm-latest",
            "glm-5-latest", "glm-5-latest-short", "mistral/zai-glm-5-4",
            "GLM 5.3", "GLM 5.4", "GLM 5.4 (Mistral Hosted)",
        ):
            with self.subTest(identifier=identifier):
                self.assertEqual(
                    mistral_effort_modes(identifier, True),
                    list(MISTRAL_GLM_EFFORTS),
                )
        # Native forced-thinking Mistral Large 4 ladder: Low | Medium | High (no Off).
        for identifier in (
            "mistral-large-4", "mistral-large-4-0", "mistral-large-4-0-a",
            "mistral-large-latest", "mistral/mistral-large-4", "Mistral Large 4",
        ):
            with self.subTest(identifier=identifier):
                self.assertEqual(
                    mistral_effort_modes(identifier, True),
                    list(MISTRAL_LARGE_4_EFFORTS),
                )
        # Non-reasoning models advertise no ladder at all.
        self.assertEqual(mistral_effort_modes("mistral-large-2512", False), [])
        self.assertEqual(mistral_effort_modes("mistral-large-2512", None), [])

    def test_mistral_5_uses_native_low_high_max_ladder(self):
        for identifier in (
            "mistral-5-flash", "mistral-5-nano", "mistral-5-0-flash", "mistral-5-0-nano-2612",
            "mistral/mistral-5-flash", "Mistral 5 Flash", "Mistral 5 Nano",
        ):
            with self.subTest(identifier=identifier):
                self.assertEqual(mistral_effort_modes(identifier, True), list(MISTRAL_5_EFFORTS))
                self.assertEqual(mistral_ladder_for_model(identifier, True), list(MISTRAL_5_EFFORTS))
        self.assertEqual(mistral_ladder_for_model("opaque-id", True, ("Mistral 5 Nano",)),
                         list(MISTRAL_5_EFFORTS))
        # Neighbouring names keep their own ladders.
        for identifier, expected in (
            ("mistral-medium-3-5", MISTRAL_REASONING_EFFORTS), ("mistral-small-2603", MISTRAL_REASONING_EFFORTS),
            ("mistral-large-4-0", MISTRAL_LARGE_4_EFFORTS), ("ministral-8b-2512", MISTRAL_NARROW_EFFORTS),
            ("mistral-50-flash", MISTRAL_NARROW_EFFORTS),
        ):
            with self.subTest(identifier=identifier):
                self.assertEqual(mistral_effort_modes(identifier, True), list(expected))
        self.assertEqual(mistral_effort_modes("mistral-5-flash", False), [])

    def test_ladder_for_model_checks_every_catalogue_name(self):
        # An opaque raw ID must not narrow a full ladder when the card's other
        # names (canonical, billing, advertised) identify it, and nothing may
        # widen a narrow model.
        full = list(MISTRAL_REASONING_EFFORTS)
        narrow = list(MISTRAL_NARROW_EFFORTS)
        glm = list(MISTRAL_GLM_EFFORTS)
        large4 = list(MISTRAL_LARGE_4_EFFORTS)
        self.assertEqual(
            mistral_ladder_for_model(
                "version-a", True,
                ("mistral-medium", "mistral-medium-3-5", "Mistral Medium 3.5")),
            full)
        self.assertEqual(
            mistral_ladder_for_model("opaque-id", True, ("mistral-small-2603",)),
            full)
        self.assertEqual(
            mistral_ladder_for_model("opaque-id", True, ("glm-5-2",)), full)
        self.assertEqual(
            mistral_ladder_for_model("opaque-id", True, ("zai-glm-5-4",)), glm)
        self.assertEqual(
            mistral_ladder_for_model("opaque-id", True, ("zai-glm-5-3",)), glm)
        self.assertEqual(
            mistral_ladder_for_model("opaque-id", True, ("mistral-large-4-0-a",)), large4)
        self.assertEqual(
            mistral_ladder_for_model("mistral-medium-2604", True), full)
        self.assertEqual(
            mistral_ladder_for_model(
                "mistral-large-2512", True, ("mistral-large",)), narrow)
        self.assertEqual(mistral_ladder_for_model("opaque-id", True, ()), narrow)
        self.assertEqual(
            mistral_ladder_for_model("opaque-id", True, (None, "")), narrow)
        self.assertEqual(mistral_ladder_for_model("mistral-medium-2604", False), [])
        self.assertEqual(mistral_ladder_for_model("mistral-medium-2604", None), [])


class EffortTransportTests(unittest.TestCase):
    def test_high_only_fallbacks_use_supported_wire_controls(self):
        for provider, identifier in (("mistral", "mistral-large-4"),
                                     ("grok", "grok-4.6"),
                                     ("cerebras", "gpt-oss-120b")):
            spec = {"reasoning": True, "effort_modes": ["high"]}
            for effort in display_effort_modes(spec):
                with self.subTest(provider=provider, effort=effort):
                    plan = prepare_request(provider, {}, "key",
                        text_prompt(output_config={"effort": effort}), identifier, spec)
                    self.assertEqual(plan["body"]["reasoning_effort"], "high")
        spec = {"reasoning": True, "effort_modes": ["none", "high"]}
        for effort in display_effort_modes(spec):
            with self.subTest(provider="mistral", effort=effort):
                plan = prepare_request("mistral", {}, "key",
                    text_prompt(output_config={"effort": effort}), "mistral-large-4", spec)
                self.assertEqual(plan["body"]["reasoning_effort"], "none" if effort == "none" else "high")

    def test_minimax_fallbacks_keep_native_thinking_controls(self):
        for identifier in ("MiniMax-M3", "MiniMax-M2.7"):
            spec = next(row for row in discover("minimax", {}, None)["models"] if row["id"] == identifier)
            for effort in display_effort_modes(spec):
                with self.subTest(model=identifier, effort=effort):
                    plan = prepare_request("minimax", {}, "key",
                        text_prompt(output_config={"effort": effort}), identifier, spec)
                    self.assertNotIn("effort", plan["body"].get("output_config", {}))
                    if identifier == "MiniMax-M3":
                        self.assertEqual(plan["body"]["thinking"]["type"],
                                         "disabled" if effort == "none" else "adaptive")

    def test_mistral_collapses_vibe_ranks_to_wire_none_high(self):
        spec = {"reasoning": True, "effort_modes": list(MISTRAL_REASONING_EFFORTS)}
        for requested, expected in (("low", "none"), ("medium", "high"), ("max", "high"), ("xhigh", "high")):
            plan = prepare_request(
                "mistral", {}, "key", text_prompt(output_config={"effort": requested}),
                "mistral-medium-2508", spec,
            )
            self.assertEqual(plan["body"]["reasoning_effort"], expected)

    def test_mistral_glm_5_4_and_5_3_send_native_efforts_and_forbid_none(self):
        spec = {"reasoning": True, "effort_modes": list(MISTRAL_GLM_EFFORTS)}
        for model_id in ("zai-glm-5-4", "zai-glm-5-3"):
            for requested, expected in (
                (None, "high"),
                ("minimal", "low"), ("low", "low"),
                ("medium", "high"), ("high", "high"),
                ("xhigh", "max"), ("max", "max"), ("ultra", "max"),
            ):
                with self.subTest(model=model_id, requested=requested):
                    payload = text_prompt() if requested is None else text_prompt(output_config={"effort": requested})
                    plan = prepare_request("mistral", {}, "key", payload, model_id, spec)
                    self.assertEqual(plan["body"]["reasoning_effort"], expected)
            for payload in (
                text_prompt(output_config={"effort": "none"}),
                text_prompt(thinking={"type": "disabled"}),
            ):
                with self.assertRaises(ProviderError):
                    prepare_request("mistral", {}, "key", payload, model_id, spec)
        # protocol.translate_request (Claude Messages path) enforces the same rules.
        cfg = config()
        cfg["_model_specs"]["test-model"]["effort_modes"] = list(MISTRAL_GLM_EFFORTS)
        for requested, expected in (("low", "low"), ("medium", "high"), ("high", "high"), ("xhigh", "max"), ("max", "max")):
            result, _ = translate_request(prompt(output_config={"effort": requested}), cfg)
            self.assertEqual(result["reasoning_effort"], expected)
        for payload in (prompt(output_config={"effort": "none"}), prompt(thinking={"type": "disabled"})):
            with self.assertRaises(BridgeError):
                translate_request(payload, cfg)

    def test_mistral_large_4_sends_native_efforts_and_forbids_none(self):
        spec = {"reasoning": True, "effort_modes": list(MISTRAL_LARGE_4_EFFORTS)}
        for requested, expected in (
            (None, "high"),
            ("minimal", "low"), ("low", "low"),
            ("medium", "medium"),
            ("high", "high"), ("xhigh", "high"), ("max", "high"), ("ultra", "high"),
        ):
            with self.subTest(requested=requested):
                payload = text_prompt() if requested is None else text_prompt(output_config={"effort": requested})
                plan = prepare_request("mistral", {}, "key", payload, "mistral-large-4", spec)
                self.assertEqual(plan["body"]["reasoning_effort"], expected)
        for payload in (
            text_prompt(output_config={"effort": "none"}),
            text_prompt(thinking={"type": "disabled"}),
        ):
            with self.assertRaises(ProviderError):
                prepare_request("mistral", {}, "key", payload, "mistral-large-4", spec)
        cfg = config()
        cfg["_model_specs"]["test-model"]["effort_modes"] = list(MISTRAL_LARGE_4_EFFORTS)
        for requested, expected in (("low", "low"), ("medium", "medium"), ("high", "high"), ("max", "high")):
            result, _ = translate_request(prompt(output_config={"effort": requested}), cfg)
            self.assertEqual(result["reasoning_effort"], expected)
        for payload in (prompt(output_config={"effort": "none"}), prompt(thinking={"type": "disabled"})):
            with self.assertRaises(BridgeError):
                translate_request(payload, cfg)

    def test_mistral_discovery_picks_up_glm_5_4_with_vision_and_native_efforts(self):
        def transport(_plan):
            return {"data": [{
                "id": "zai-glm-5-4",
                "name": "zai-glm-5-4",
                "max_context_length": 1048576,
                "aliases": ["zai-glm-5-4", "zai-glm-latest"],
                "capabilities": {
                    "completion_chat": True,
                    "function_calling": True,
                    "vision": True,
                    "reasoning": True,
                },
            }]}

        discovered = discover("mistral", {}, "key", transport=transport)
        model, = discovered["models"]
        self.assertEqual(model["id"], "zai-glm-5-4")
        self.assertEqual(model["context"], 1048576)
        self.assertTrue(model["vision"])
        self.assertTrue(model["tools"])
        self.assertEqual(model["effort_modes"], ["low", "high", "max"])
        projected = project_catalogue("mistral", discovered, defaults(SLOTS, "zai-glm-5-4"))
        self.assertEqual(projected[0]["display_name"], "GLM 5.4")
        self.assertEqual(projected[0]["effort_modes"], ["low", "high", "max"])
        self.assertEqual(mistral_wire_effort("max", projected[0]["effort_modes"]), "max")
        self.assertIsNone(mistral_wire_effort("none", projected[0]["effort_modes"]))

    def test_mistral_discovery_gives_mistral_5_native_low_high_max(self):
        def transport(_plan):
            return {"data": [{
                "id": model_id, "name": model_id, "max_context_length": 1048576,
                "aliases": [model_id.replace("mistral-5-", "mistral-5-0-")],
                "capabilities": {"completion_chat": True, "function_calling": True,
                                 "vision": True, "reasoning": True},
            } for model_id in ("mistral-5-flash", "mistral-5-nano")]}

        discovered = discover("mistral", {}, "key", transport=transport)
        self.assertEqual({model["id"]: model["effort_modes"] for model in discovered["models"]},
                         {"mistral-5-flash": ["low", "high", "max"], "mistral-5-nano": ["low", "high", "max"]})
        spec = {"reasoning": True, "effort_modes": list(MISTRAL_5_EFFORTS)}
        for requested, expected in (
            (None, "high"), ("minimal", "low"), ("low", "low"), ("medium", "high"),
            ("high", "high"), ("xhigh", "max"), ("max", "max"), ("ultra", "max"),
        ):
            with self.subTest(requested=requested):
                payload = text_prompt() if requested is None else text_prompt(output_config={"effort": requested})
                plan = prepare_request("mistral", {}, "key", payload, "mistral-5-nano", spec)
                self.assertEqual(plan["body"]["reasoning_effort"], expected)
        self.assertIsNone(mistral_wire_effort("none", spec["effort_modes"]))

    def test_deepseek_ultra_maps_to_max(self):
        spec = {"reasoning": True, "effort_modes": ["none", "low", "high", "max"]}
        body = prepare_request(
            "deepseek", {}, "key", text_prompt(output_config={"effort": "ultra"}),
            "deepseek-flash", spec,
        )["body"]
        self.assertEqual(body["output_config"]["effort"], "max")

    def test_ollama_cloud_deepseek_keeps_mapped_effort(self):
        spec = {"reasoning": True, "effort_modes": ["none", "low", "high", "max"]}
        body = prepare_request(
            "ollama", {}, None, text_prompt(output_config={"effort": "medium"}),
            "deepseek-v4-pro:cloud", spec,
        )["body"]
        self.assertEqual(body["thinking"]["type"], "enabled")
        self.assertEqual(body["output_config"]["effort"], "high")

    def test_claude_translate_uses_vibe_ranks(self):
        for requested, expected in (("low", "none"), ("medium", "high"), ("xhigh", "high"), ("max", "high")):
            result, _ = translate_request(prompt(output_config={"effort": requested}), config())
            self.assertEqual(result["reasoning_effort"], expected)
            self.assertEqual(result["model"], "test-model")

    def test_codex_publishes_ollama_thinking_ranks(self):
        settings = defaults(SLOTS, "mistral-test")
        settings["codex_model"] = "ollama/deepseek-v4-pro:cloud"
        inventory = {"models": [{
            "id": "ollama/deepseek-v4-pro:cloud",
            "model_id": "deepseek-v4-pro:cloud",
            "provider_id": "ollama",
            "display_name": "DeepSeek V4 Pro Cloud",
            "context": 131072,
            "tools": True,
            "effort_modes": ["none", "low", "high", "max"],
        }]}
        row = project_codex(settings, inventory)["models"][0]
        self.assertEqual(
            [entry["effort"] for entry in row["supported_reasoning_levels"]],
            ["none", "low", "high", "max", "ultra"],
        )

    def test_stale_narrow_snapshot_still_projects_full_medium_ladder(self):
        settings = defaults(SLOTS, "mistral-medium-2604")
        settings["codex_model"] = "mistral/mistral-medium-2604"
        stale = {"models": [{
            "id": "mistral-medium-2604", "canonical_id": "mistral-medium",
            "display_name": "Mistral Medium 3.5",
            "billing_model_name": "mistral-medium-3-5",
            "aliases": ["mistral-medium-2604", "mistral-medium-latest"],
            "context": 262144, "tools": True, "vision": True,
            "reasoning": True,
            # Narrow-era snapshot bytes: projection must re-derive the
            # Vibe-verified ladder instead of trusting them.
            "effort_modes": ["none", "high"],
            "fast_mode": False,
        }]}
        inventory = {"models": project_catalogue("mistral", stale, settings)}
        row = project_codex(settings, inventory)["models"][0]
        self.assertEqual(
            [entry["effort"] for entry in row["supported_reasoning_levels"]],
            ["none", "low", "medium", "high", "max", "ultra"],
        )
        self.assertEqual(row["default_reasoning_level"], "high")

    def test_ollama_show_thinking_models_get_effort_modes(self):
        def transport(plan):
            if plan["url"].endswith("/api/tags"):
                return {"models": [
                    {"name": "deepseek-v4-pro:cloud", "model": "deepseek-v4-pro:cloud"},
                    {"name": "plain", "model": "plain"},
                ]}
            if plan["body"]["model"] == "deepseek-v4-pro:cloud":
                return {"capabilities": ["completion", "tools", "thinking"]}
            return {"capabilities": ["completion"]}

        by_id = {model["id"]: model for model in discover(
            "ollama", {}, None, transport=transport,
        )["models"]}
        self.assertEqual(by_id["deepseek-v4-pro:cloud"]["effort_modes"], ["none", "low", "high", "max"])
        self.assertEqual(by_id["plain"]["effort_modes"], [])


class CapHighEndTests(unittest.TestCase):
    def test_caps_above_top_to_highest_advertised(self):
        self.assertEqual(cap_high_end("ultra", ["low", "medium", "high"]), "high")
        self.assertEqual(cap_high_end("xhigh", ["low", "medium", "high"]), "high")
        self.assertEqual(cap_high_end("max", ["low", "medium", "high"]), "high")

    def test_keeps_exact_match(self):
        self.assertEqual(cap_high_end("high", ["low", "medium", "high"]), "high")
        self.assertEqual(cap_high_end("xhigh", ["low", "high", "xhigh"]), "xhigh")
        self.assertEqual(cap_high_end("max", ["none", "low", "high", "max"]), "max")

    def test_caps_to_top_when_above_top(self):
        self.assertEqual(cap_high_end("max", ["low", "high", "xhigh"]), "xhigh")
        self.assertEqual(cap_high_end("ultra", ["low", "high", "xhigh"]), "xhigh")

    def test_returns_none_for_below_top_mismatch(self):
        self.assertIsNone(cap_high_end("low", ["medium", "high"]))
        self.assertIsNone(cap_high_end("medium", ["high", "xhigh"]))

    def test_returns_none_for_empty_or_unknown(self):
        self.assertIsNone(cap_high_end("high", []))
        self.assertIsNone(cap_high_end(None, ["low", "high"]))
        self.assertIsNone(cap_high_end("bogus", ["low", "high"]))

    def test_cerebras_narrow_model_caps_ultra_to_high(self):
        for requested in ("xhigh", "max", "ultra"):
            normalized = CEREBRAS_EFFORT_ALIASES.get(requested, requested)
            self.assertEqual(cap_high_end(normalized, ["low", "medium", "high"]), "high")


class NearestEffortTests(unittest.TestCase):
    """The rank a model actually serves for one it does not."""

    def test_a_rank_between_two_the_model_has_rounds_up(self):
        # Ties round up, which is what the provider alias tables already do.
        self.assertEqual(nearest_effort("medium", ["low", "high", "max"]), "high")
        self.assertEqual(nearest_effort("xhigh", ["low", "high", "max"]), "max")
        self.assertEqual(nearest_effort("high", ["none", "low", "medium", "xhigh"]), "xhigh")

    def test_a_rank_past_either_end_takes_the_nearest_end(self):
        self.assertEqual(nearest_effort("max", ["low", "medium", "high"]), "high")
        self.assertEqual(nearest_effort("minimal", ["medium", "high"]), "medium")
        self.assertEqual(nearest_effort("low", ["high"]), "high")

    def test_none_is_never_substituted_for_and_never_substituted(self):
        # "none" asks for thinking off rather than for less of it, and on some
        # routes it selects a different model, so it is answered exactly or
        # not at all - the caller decides what a refusal means.
        self.assertIsNone(nearest_effort("none", ["low", "high"]))
        self.assertEqual(nearest_effort("none", ["none", "low"]), "none")
        self.assertEqual(nearest_effort("low", ["none", "high"]), "high")
        self.assertIsNone(nearest_effort("low", ["none"]))

    def test_what_is_not_a_rank_gets_no_answer(self):
        self.assertIsNone(nearest_effort("bogus", ["low", "high"]))
        self.assertIsNone(nearest_effort(None, ["low", "high"]))
        self.assertIsNone(nearest_effort("high", []))
        self.assertIsNone(nearest_effort("high", ["nonsense"]))


if __name__ == "__main__":
    unittest.main(verbosity=2)
