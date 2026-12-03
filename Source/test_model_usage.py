import json
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path


SOURCE = Path(__file__).resolve().parent


@unittest.skipUnless(shutil.which("xcrun"), "requires the macOS Swift toolchain")
class ModelUsageTests(unittest.TestCase):
    def test_import_and_local_fallback(self):
        now = datetime.now(timezone.utc).replace(hour=12, minute=0, second=0, microsecond=0)
        before = now - timedelta(minutes=10)
        reference = datetime(2001, 1, 1, tzinfo=timezone.utc)
        window = (before - reference).total_seconds() // 300 * 300

        def ledger(id, time, provider, model, usage, estimated=False):
            return dict(schema=1, request_id=id, time=time.isoformat(), provider_id=provider,
                        route=f"{provider}/{model}", usage=usage, estimated=estimated)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def write(path, value):
                file = root / path
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(value.encode() if isinstance(value, str) else value)

            def jsonl(path, rows):
                write(path, "\n".join(json.dumps(row) for row in rows) + "\n{malformed\n")

            measured = {"input_tokens": 100, "output_tokens": 20, "cache_read_input_tokens": 50}
            duplicate = ledger("one", before, "codex", "gpt-6-sol", measured)
            jsonl("hub/usage-ledger/ledger.jsonl", [
                duplicate, duplicate,
                ledger("two", now - timedelta(minutes=2), "codex", "gpt-6-sol", {"input_tokens": 200}),
                ledger("three", now - timedelta(minutes=1), "minimax", "unpriced", {"input_tokens": 30}, estimated=True),
                ledger("four", now + timedelta(hours=1), "codex", "gpt-6-sol", {"input_tokens": 1000}),
            ])
            counts = dict(input_tokens=150, output_tokens=20, cached_input_tokens=50, total_tokens=170)
            token_count = {"type": "event_msg", "timestamp": before.isoformat(), "payload": {
                "type": "token_count", "info": {"total_token_usage": counts, "last_token_usage": counts},
                "rate_limits": {"primary": {"used_percent": 37, "resets_at": now.timestamp() + 3600}},
            }}
            write("hub/settings.json", json.dumps({"providers": {"codex": {"cli_accounts": [
                {"id": "work", "label": "Work", "config_dir": str(root / "codex-work")},
            ]}}}))
            jsonl("codex-work/sessions/run.jsonl", [
                {"type": "session_meta", "payload": {"id": "session"}},
                {"type": "turn_context", "payload": {"model": "gpt-6-sol"}}, token_count, token_count,
            ])

            base = "imported/Library/Group Containers/group.com.chrisizatt.LLMUsageCounter"
            write(base + "/ModelUsage/rollups-v2.json", "{invalid")
            write(base + "/ModelUsage/rollups-v1.json", json.dumps({
                "version": 1, "generatedAt": (now - timedelta(minutes=5) - reference).total_seconds(),
                "buckets": [{"s": "hub:codex:work", "m": "codex/gpt-6-sol", "t": window, "d": 300,
                             "k": {"input": 100, "cacheRead": 50, "output": 20},
                             "n": 1, "c": 0.00041, "p": 170, "q": 1}],
            }))
            quota = [{"providerID": "openai", "accountLabel": "Work", "fetchedAt": before.isoformat(),
                      "windows": [{"label": "Weekly", "used": 50, "total": 200, "unit": "tokens"}],
                      "balances": [{"label": "Credits", "amount": 42, "unit": "USD"}]}]
            write(base + "/Library/Preferences/group.com.chrisizatt.LLMUsageCounter.plist",
                  plistlib.dumps({"cachedQuotaSnapshots": json.dumps(quota).encode()}))

            fixture = root / "Check.swift"
            fixture.write_text('''
import Foundation

@main struct Check {
    static func main() async {
        let arguments = CommandLine.arguments
        let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let rates = URL(fileURLWithPath: arguments[2])
        let now = Date(timeIntervalSince1970: Double(arguments[3])!)
        let hub = directory.appendingPathComponent("hub")
        for source in ["fallback", "imported"] {
            let reader = HubModelUsageReader(home: directory.appendingPathComponent(source), ratesURL: rates)
            let snapshot = await reader.snapshot(root: hub, now: now)
            let row = snapshot.rows.first { $0.providerID == "codex" && $0.model == "gpt-6-sol" }!
            let totals = row.windows[.hour]!
            precondition(snapshot.days.count == 365 && snapshot.last90Days.count == 90 && snapshot.twoHours.count == 1080)
            precondition(snapshot.weeks.count == 53)
            precondition(totals.tokens == 370 && totals.input == 350 && totals.output == 20 && totals.requests == 2)
            precondition(abs(totals.estimatedUSD! - 0.00081) < 0.00000001 && totals.unpricedTokens == 0)
            precondition(snapshot.days.last!.tokensByProvider["codex"] == 370)
            let unpriced = snapshot.rows.first { $0.providerID == "minimax" }!.windows[.hour]!
            precondition(unpriced.inferredTokens == 30 && unpriced.unpricedTokens == 30 && unpriced.estimatedUSD == nil)
            let quota = snapshot.quotas.first { $0.usedPercent != nil }!
            precondition(quota.account == "Work")
            if source == "imported" {
                precondition(snapshot.source == "Limit Counter + Provider Hub")
                precondition(quota.usedPercent == 25)
                precondition(snapshot.quotas.first { $0.label == "Credits" }?.used == 42)
            } else {
                precondition(snapshot.source == "Provider Hub and local logs")
                precondition(quota.usedPercent == 37)
            }
        }
    }
}
''')
            exe = root / "check"
            swift = [str(SOURCE / name) for name in (
                "HubModelUsage.swift", "HubModelUsageReader.swift", "HubModelUsageLocal.swift")]
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                                       *swift, str(fixture), "-o", str(exe)], capture_output=True, text=True, timeout=60)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            checked = subprocess.run([str(exe), str(root), str(SOURCE / "model-usage-rates.json"), str(now.timestamp())],
                                     capture_output=True, text=True, timeout=15)
            self.assertEqual(checked.returncode, 0, checked.stderr)
