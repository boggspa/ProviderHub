"""Local Chat display for the published activity text on Codex/GPT routes."""
import re


_EMPTY_COMMENT = re.compile(r"<!--[\s-]*-->|\s*<!--[\s-]*$")
_LINE_END = "\n\r\v\f\x1c\x1d\x1e\x85\u2028\u2029"


def uses_provider_activity(route):
    if not isinstance(route, str):
        return False
    provider, _, model = route.partition("/")
    if not model or "/" in model:
        return False
    return provider == "codex" or (provider == "openai" and model.startswith("gpt-") and len(model) > 4)


def completion_activity_events(chunk):
    """Turn explicitly identified summaries into local, display-only frames."""
    for choice in chunk.get("choices", []):
        if choice.get("index", 0) != 0:
            continue
        details = (choice.get("delta") or {}).get("reasoning_details")
        if not isinstance(details, list):
            continue
        for part in details:
            if not isinstance(part, dict) or part.get("type") != "reasoning.summary":
                continue
            text = part.get("summary")
            if isinstance(text, str) and text:
                index = part.get("index")
                event = {"type": "provider_hub_activity_delta", "text": text,
                         "index": index if type(index) is int and index >= 0 else 0}
                if isinstance(part.get("id"), str):
                    event["source_id"] = part["id"]
                yield event


class LatestProviderActivity:
    def __init__(self, limit):
        self.limit = limit
        self.latest = ""
        self._source = None
        self._tail = ""
        self._previous = ""

    def append(self, source, text):
        if not isinstance(text, str) or not text:
            return self.latest
        if self._source != source:
            self._source = source
            self._tail = ""
            self._previous = self.latest
        # Empty comment markers can straddle deltas. Keep the raw tail until
        # the next fragment arrives so even the split marker can be removed.
        combined = self._tail + text
        display = _EMPTY_COMMENT.sub("", combined)
        # Only the current physical line can receive more text. Its bounded
        # prefix keeps an overlong single line stable across later fragments.
        self._tail = "" if combined[-1] in _LINE_END else combined.splitlines()[-1][:self.limit + 1]
        self.latest = self._previous
        for line in reversed(display.splitlines()):
            if line := line.strip():
                self.latest = line if len(line) <= self.limit else line[:self.limit] + "…"
                break
        if self.latest:
            self._previous = self.latest
        return self.latest
