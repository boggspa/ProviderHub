"""OpenAI chat bodies carry the output budget as max_completion_tokens.

Current OpenAI chat models answer max_tokens with HTTP 400 ("Use
'max_completion_tokens' instead"), so the Codex (OpenAI API) route must send
the budget under the key they accept and never under the old one.
"""
import unittest

from providers import prepare_request


def prompt(**changes):
    return {"model": "claude-opus-5-5", "max_tokens": 100,
            "messages": [{"role": "user", "content": "Hello"}], **changes}


class CodexOutputBudgetTests(unittest.TestCase):
    def test_codex_body_sends_max_completion_tokens_only(self):
        request = prepare_request("codex", None, "key", prompt(), "gpt-6-sol", {"fast_mode": False})
        self.assertEqual(request["body"]["max_completion_tokens"], 100)
        self.assertNotIn("max_tokens", request["body"])


if __name__ == "__main__":
    unittest.main()
