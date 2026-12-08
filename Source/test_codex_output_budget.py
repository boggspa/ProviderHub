"""The OpenAI API route sends its budget as max_output_tokens on /responses.

Current OpenAI chat models answer max_tokens with HTTP 400, and function tools
with reasoning are refused on Chat Completions for GPT-6. The Codex (OpenAI API)
route therefore sends the same request to /v1/responses.
"""
import unittest

from providers import prepare_request


def prompt(**changes):
    return {"model": "claude-opus-5-5", "max_tokens": 100,
            "messages": [{"role": "user", "content": "Hello"}], **changes}


class CodexOutputBudgetTests(unittest.TestCase):
    def test_codex_body_sends_max_output_tokens_on_responses_only(self):
        request = prepare_request("codex", None, "key", prompt(), "gpt-6-sol", {"fast_mode": False})
        self.assertTrue(request["url"].endswith("/responses"))
        self.assertEqual(request["upstream_api"], "responses")
        self.assertEqual(request["body"]["max_output_tokens"], 100)
        self.assertNotIn("max_tokens", request["body"])
        self.assertNotIn("max_completion_tokens", request["body"])
        self.assertNotIn("messages", request["body"])
        self.assertIs(request["body"]["store"], False)


if __name__ == "__main__":
    unittest.main()
