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
                "rate_limits": {"primary": {"used_percent": 37, "window_minutes": 10080, "resets_at": now.timestamp() + 3600}},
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

            # The plans' own answers, for what Limit Counter is not measuring.
            def reading(provider, label, windows, read=now, active=True):
                return {"provider": provider, "account": label.lower(), "label": label, "active": active,
                        "tried_at": now.timestamp(), "read_at": read.timestamp(), "windows": [
                            {"id": f"{minutes}m", "label": name, "minutes": minutes, "model": None, "used": used,
                             "resets_at": (now + timedelta(hours=reset)).timestamp()} for name, minutes, used, reset in windows]}

            answers = [reading("claude", "Work", [("5-hour", 300, 30, -1), ("Weekly", 10080, 68, 24)]),
                       reading("codex", "Default", [("Weekly", 10080, 12, 24)]),
                       reading("mistral", "Default", [("Monthly", 43200, 20, 200)], read=now - timedelta(days=2))]
            write("plans-hub/plan-limits.json", json.dumps({"schema": 1, "readings": answers}))
            answers[2] = reading("mistral", "Default", [("Monthly", 43200, 21, 200)])
            write("plans-next.json", json.dumps({"schema": 1, "readings": answers}))
            write("counted/Library/Preferences/group.com.chrisizatt.LLMUsageCounter.plist", plistlib.dumps({
                "cachedQuotaSnapshots": json.dumps([
                    {"providerID": "anthropic", "fetchedAt": (now - timedelta(days=2)).isoformat(),
                     "windows": [{"label": "Weekly", "used": 99, "total": 100, "unit": "%"}]},
                    {"providerID": "openai", "fetchedAt": before.isoformat(),
                     "windows": [{"label": "Weekly", "used": 50, "total": 100, "unit": "%"}]},
                    {"providerID": "minimax", "fetchedAt": (now - timedelta(days=9)).isoformat(),
                     "windows": [{"label": "Weekly", "used": 5, "total": 100, "unit": "%"}]}]).encode()}))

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
            fixture.write_text(r'''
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
                precondition(quota.usedPercent == 37 && quota.label == "Weekly limit")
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
        await limits(directory, rates: rates, now: now)
        await asking(directory.appendingPathComponent("plans-hub"), now: now)
    }

    static func meters(_ snapshot: HubModelUsageSnapshot) -> [String] {
        snapshot.quotas.map { "\($0.providerID) \($0.account) \($0.label) \(Int($0.usedPercent ?? -1))" }
    }

    static func limits(_ directory: URL, rates: URL, now: Date) async {
        let hub = directory.appendingPathComponent("plans-hub")
        let alone = HubModelUsageReader(home: directory.appendingPathComponent("plans"), ratesURL: rates)
        var snapshot = await alone.snapshot(root: hub, now: now)
        // A window past its reset is empty again; a two-day-old answer says nothing.
        precondition(meters(snapshot) == ["claude Work 5-hour 0", "claude Work Weekly 68", "codex Default Weekly 12"], "\(meters(snapshot))")
        precondition(snapshot.quotas[0].resetsAt == nil && snapshot.quotas[1].resetsAt == now.addingTimeInterval(86_400))
        precondition(snapshot.unmeasured == ["claude", "codex", "mistral"])
        // Limit Counter's reading wins while it is measuring a provider, and only then.
        let counted = HubModelUsageReader(home: directory.appendingPathComponent("counted"), ratesURL: rates)
        let both = await counted.snapshot(root: hub, now: now)
        precondition(meters(both) == ["claude Work 5-hour 0", "claude Work Weekly 68", "codex Default Weekly 50",
                                      "minimax Default Weekly 5"], "\(meters(both))")
        precondition(both.unmeasured == ["claude", "mistral"])
        // New answers show in the snapshot already read.
        let file = HubPlanReading.file(root: hub)
        try! FileManager.default.removeItem(at: file)
        try! FileManager.default.copyItem(at: directory.appendingPathComponent("plans-next.json"), to: file)
        try! FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: file.path)
        snapshot = await alone.snapshot(root: hub, now: now.addingTimeInterval(5))
        precondition(meters(snapshot).last == "mistral Default Monthly 21" && snapshot.refreshedAt == now)
    }

    @MainActor static func asking(_ hub: URL, now: Date) async {
        let limits = HubPlanLimits()
        var showing = false, inputs: [String] = [], answer: String?
        limits.connect(root: hub, showing: { showing }) { input in
            inputs.append(String(decoding: input, as: UTF8.self))
            if let answer { try answer.write(to: HubPlanReading.file(root: hub), atomically: true, encoding: .utf8) }
        }
        var news = await HubModelUsageStore.askPlans!(["claude"])
        precondition(!news && inputs.isEmpty, "a hidden window asks nothing")
        showing = true
        answer = "{\"schema\": 1, \"readings\": []}"
        news = await limits.ask(every: ["mistral", "claude"], now: now)
        precondition(news && inputs == ["{\"every\":[\"claude\",\"mistral\"]}"], "\(inputs)")
        news = await limits.ask(every: ["mistral", "claude"], now: now.addingTimeInterval(120))
        precondition(!news && inputs.count == 1)
        news = await limits.ask(every: ["codex", "claude"], now: now.addingTimeInterval(120))
        precondition(!news && inputs.last == "{\"every\":[\"codex\"]}")
        // Every ten minutes while requests run through the hub, else hourly;
        // at once after a change of settings, which may be another login.
        func due(_ age: Double, request: Double? = nil, settings: Double? = nil) -> Bool {
            HubPlanLimits.isDue(asked: now, request: request.map(now.addingTimeInterval), settings: settings.map(now.addingTimeInterval),
                                now: now.addingTimeInterval(age))
        }
        precondition(!due(700) && !due(700, request: -5) && due(700, request: 5) && !due(500, request: 5) && due(3_700))
        precondition(!due(20, settings: -5) && due(20, settings: 5))
        try! "{}".write(to: hub.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        news = await limits.ask(every: ["codex"], now: Date())
        precondition(!news && inputs.count == 3, "\(inputs)")
        answer = nil
        await rings(limits, hub, now: now)
    }

    /// The login in use, one ring a window: the longest outside, the shortest inside.
    @MainActor static func rings(_ limits: HubPlanLimits, _ hub: URL, now: Date) async {
        func write(_ claude: Double) {
            func window(_ minutes: Int, _ used: Double, model: String = "null") -> String {
                #"{"id":"w","label":"\#(minutes)","minutes":\#(minutes),"model":\#(model),"used":\#(used),"resets_at":\#(now.timeIntervalSince1970 + 90_000)}"#
            }
            func reading(_ provider: String, active: Bool, _ windows: [String]) -> String {
                #"{"provider":"\#(provider)","account":"a","label":"Work","active":\#(active),"read_at":\#(now.timeIntervalSince1970),"windows":[\#(windows.joined(separator: ","))]}"#
            }
            let readings = [reading("claude", active: true, [window(10_080, 40), window(300, claude), window(10_080, 100, model: "\"Fable\"")]),
                            reading("codex", active: false, [window(300, 5)]), reading("codex", active: true, [window(10_080, 100)]),
                            reading("mistral", active: true, [])]
            try! #"{"schema":1,"readings":[\#(readings.joined(separator: ","))]}"#.write(to: HubPlanReading.file(root: hub), atomically: true, encoding: .utf8)
        }
        var published = 0
        let watch = limits.$rings.dropFirst().sink { _ in published += 1 }
        write(10)
        await limits.updateRings(now: now)
        await limits.updateRings(now: now)
        precondition(published == 1, "an unchanged reading redraws nothing")
        precondition(limits.rings.map(\.provider) == ["claude", "codex"])
        let (claude, codex) = (limits.rings[0], limits.rings[1])
        precondition(claude.outer.used == 40 && claude.inner?.used == 10 && claude.tightest.used == 40 && claude.windows.count == 3)
        precondition(codex.outer.used == 100 && codex.inner == nil && claude.back(now: now) == nil && codex.back(now: now) != nil)
        let help = claude.help("Claude", now: now).split(separator: "\n")
        precondition(help.count == 4 && help[0] == "Claude · Work" && help[2].hasPrefix("300: 10% used, resets "), "\(help)")
        write(60)
        await limits.updateRings(now: now)
        precondition(published == 2 && limits.rings[0].tightest.used == 60)
        // Turned off, nothing is read or asked for them.
        UserDefaults.standard.setVolatileDomain([HubPlanLimits.ringsKey: false], forName: UserDefaults.argumentDomain)
        write(70)
        await limits.updateRings(now: now.addingTimeInterval(9_000))
        precondition(published == 2)
        watch.cancel()
    }
}
''')
            exe = root / "check"
            swift = [str(SOURCE / name) for name in (
                "HubModelUsage.swift", "HubModelUsageReader.swift", "HubModelUsageLocal.swift", "HubPlanLimits.swift")]
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                                       *zstd_flags, *swift, str(fixture), "-o", str(exe)], capture_output=True, text=True, timeout=60)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            checked = subprocess.run([str(exe), str(root), str(SOURCE / "model-usage-rates.json"), str(now.timestamp())],
                                     capture_output=True, text=True, timeout=15)
            self.assertEqual(checked.returncode, 0, checked.stderr)
