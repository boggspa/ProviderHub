import json
import os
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
                ledger("five", before, "minimax", "MiniMax-M4", measured),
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

            prior_day = now - timedelta(days=1, hours=12)
            archived_bucket = (prior_day - reference).total_seconds()
            audited = {"source": "codex", "model": "fork-model", "start": archived_bucket, "seconds": 3600}
            write("history/usage-history-v1.json", json.dumps({
                "version": 1, "days": {
                    prior_day.date().isoformat(): {"codex": 9999, "Anthropic": 75},
                    (prior_day - timedelta(days=1)).date().isoformat(): {"codex": 500},
                    now.date().isoformat(): {"codex": 9000},
                    (now - timedelta(days=365)).date().isoformat(): {"codex": 1234},
                },
                "dailyMinimums": {prior_day.date().isoformat(): {"codex": 30}},
                "archiveCorrections": [
                    {"bucket": audited, "originalTokens": {"input": 1012}, "originalRequests": 3,
                     "discardedTokens": {"input": 1000}, "discardedRequests": 1},
                    {"bucket": dict(audited, start=archived_bucket + 3600), "originalTokens": {"input": 1010},
                     "originalRequests": 2, "discardedTokens": {"input": 1000}, "discardedRequests": 1},
                ],
            }))
            write("reconciled/Library/Application Support/LimitCounter/ModelUsage/rollups-v2.json", json.dumps({
                "version": 2, "generatedAt": (now - reference).total_seconds(),
                "buckets": [dict(s="codex", m="fork-model", t=archived_bucket, d=3600,
                                 k={"input": 1012}, n=3, c=0.025, p=1012, q=3),
                            dict(s="codex", m="fork-model", t=archived_bucket + 3600, d=3600,
                                 k={"input": 10}, n=1, c=0.01, p=10, q=1)],
            }))

            def codex_count(total, last=None):
                return {"type": "event_msg", "timestamp": (now - timedelta(days=10)).isoformat(), "payload": {
                    "type": "token_count", "info": {
                        "total_token_usage": {"input_tokens": total, "total_tokens": total},
                        "last_token_usage": {"input_tokens": last} if last else {"total_tokens": 60},
                    },
                }}

            fork = [{"type": "session_meta", "payload": {"id": "fork", "forked_from_id": "parent"}},
                    {"type": "turn_context", "payload": {"model": "fork-model"}},
                    codex_count(1_600_000_000), codex_count(1_600_000_000),
                    codex_count(1_600_000_012), codex_count(1_600_000_016, 4)]
            jsonl("fallback/.codex/sessions/fork.jsonl", fork)
            zstd = Path(os.environ.get("PROVIDER_HUB_ZSTD_PREFIX", "/opt/homebrew/opt/zstd"))
            zstd_flags = []
            if (zstd / "lib/libzstd.a").is_file() and (zstd / "bin/zstd").is_file():
                zstd_flags = ["-D", "HUB_ZSTD", "-import-objc-header", str(SOURCE / "HubModelUsageZstd.h"),
                              "-Xcc", f"-I{zstd / 'include'}", str(zstd / "lib/libzstd.a")]

                def frame(data):
                    return subprocess.run([zstd / "bin/zstd", "-cq"], input=data, check=True, capture_output=True).stdout

                original = (root / "fallback/.codex/sessions/fork.jsonl").read_bytes()
                write("fallback/.codex/archived_sessions/copy.jsonl.zst", frame(original))
                original = original.replace(b'"id": "fork"', b'"id": "compressed"')
                oversized = b'{"type":"message","text":"' + b"a" * (5 * 1024 * 1024) + b'"}\n'
                write("fallback/.codex/archived_sessions/compressed.jsonl.zst", frame(oversized + original[:40]) + frame(original[40:]))
                write("fallback/.codex/archived_sessions/truncated.jsonl.zst",
                      frame(original.replace(b'"id": "compressed"', b'"id": "truncated"'))[:-1])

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
            let unpriced = snapshot.rows.first { $0.providerID == "minimax" && $0.model == "unpriced" }!.windows[.hour]!
            precondition(unpriced.inferredTokens == 30 && unpriced.unpricedTokens == 30 && unpriced.estimatedUSD == nil)
            let m4 = snapshot.rows.first { $0.providerID == "minimax" && $0.model.lowercased() == "minimax-m4" }!.windows[.hour]!
            precondition(abs(m4.estimatedUSD! - 0.0001445) < 0.00000001 && m4.unpricedTokens == 0)
            let quota = snapshot.quotas.first { $0.usedPercent != nil }!
            precondition(quota.account == "Work")
            if source == "imported" {
                precondition(snapshot.source == "Limit Counter + Provider Hub")
                precondition(quota.usedPercent == 25)
                precondition(snapshot.quotas.first { $0.label == "Credits" }?.used == 42)
            } else {
                precondition(snapshot.source == "Provider Hub and local logs")
                precondition(quota.usedPercent == 37)
                let fork = snapshot.rows.first { $0.model == "fork-model" }!.windows[.year]!
                #if HUB_ZSTD
                precondition(fork.tokens == 32 && fork.requests == 4)
                #else
                precondition(fork.tokens == 16 && fork.requests == 2)
                #endif
            }
        }
        let reconciled = HubModelUsageReader(home: directory.appendingPathComponent("reconciled"), ratesURL: rates)
        let snapshot = await reconciled.snapshot(root: directory.appendingPathComponent("history"), now: now)
        precondition(snapshot.source.contains("Usage reconciliation"))
        precondition(snapshot.days[363].tokensByProvider == ["codex": 30, "claude": 75])
        precondition(snapshot.days[362].tokensByProvider == ["codex": 500])
        precondition(snapshot.days.last!.tokensByProvider.isEmpty && snapshot.days.first!.tokensByProvider.isEmpty)
        precondition(snapshot.twoHours.reduce(0) { $0 + ($1.tokensByProvider["codex"] ?? 0) } == 22)
        let imported = snapshot.rows.first { $0.model == "fork-model" }!.windows[.year]!
        precondition(imported.requests == 3 && imported.unpricedTokens == 12 && imported.estimatedUSD == 0.01)
        let recovered = snapshot.rows.first { $0.model == "Recovered history" && $0.providerID == "claude" }!
        precondition(recovered.windows[.day] == nil && recovered.windows[.week]!.inferredTokens == 75)
        precondition(recovered.windows[.week]!.requests == 0 && recovered.windows[.week]!.estimatedUSD == nil)
    }
}
''')
            exe = root / "check"
            swift = [str(SOURCE / name) for name in (
                "HubModelUsage.swift", "HubModelUsageReader.swift", "HubModelUsageLocal.swift")]
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                                       *zstd_flags, *swift, str(fixture), "-o", str(exe)], capture_output=True, text=True, timeout=60)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            checked = subprocess.run([str(exe), str(root), str(SOURCE / "model-usage-rates.json"), str(now.timestamp())],
                                     capture_output=True, text=True, timeout=15)
            self.assertEqual(checked.returncode, 0, checked.stderr)
