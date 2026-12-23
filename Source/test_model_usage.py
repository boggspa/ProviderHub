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

            # The plans' own answers, and what Limit Counter measures.
            def reading(provider, label, windows, read=now, active=True, plan=None):
                return {"provider": provider, "account": label.lower(), "label": label, "active": active, "plan": plan,
                        "tried_at": now.timestamp(), "read_at": read.timestamp(), "windows": [
                            {"id": f"{minutes}m", "label": name, "minutes": minutes, "model": None, "used": used,
                             "resets_at": (now + timedelta(hours=reset)).timestamp()} for name, minutes, used, reset in windows]}

            answers = [reading("claude", "Default", [("Weekly", 10080, 90, 24)], active=False, plan="Ultra"),
                       reading("claude", "Work", [("5-hour", 300, 30, -1), ("Weekly", 10080, 68, 24)], plan="Pro"),
                       reading("codex", "Default", [("Weekly", 10080, 12, 24)]),
                       reading("mistral", "Default", [("Vibe Monthly", 43200, 20, 200)], read=now - timedelta(days=2))]
            write("plans-hub/plan-limits.json", json.dumps({"schema": 1, "readings": answers}))
            answers[3] = reading("mistral", "Default", [("Vibe Monthly", 43200, 21, 200)], plan="Max")
            write("plans-next.json", json.dumps({"schema": 1, "readings": answers}))

            def measured_there(provider, windows, read=before, **account):
                return {"providerID": provider, "fetchedAt": read.isoformat(), **account, "windows": [
                    {"label": name, "used": used, "total": total, "unit": "%", "windowKind": kind,
                     **({"resetDate": (now + timedelta(hours=reset)).isoformat()} if reset else {})}
                    for name, kind, used, total, reset in windows]}

            write("counted/Library/Preferences/group.com.chrisizatt.LLMUsageCounter.plist", plistlib.dumps({
                "hiddenProviderIDs": ["kimi"], "cachedQuotaSnapshots": json.dumps([
                    measured_there("openai", [("Weekly", "weekly", 50, 100, 24)]),
                    # A window past its reset, one without a reset read long ago, a count without a limit.
                    measured_there("anthropic", [("Weekly", "weekly", 99, 100, -1)]),
                    measured_there("minimax", [("Weekly", "weekly", 5, 100, None)], read=now - timedelta(days=9)),
                    measured_there("grok", [("Requests", "custom", 7, None, None)]) | {"windows": [{"label": "Requests", "used": 7, "unit": "requests"}]},
                    measured_there("mistral", [("API usage", "monthly", 40, 100, 200), ("Vibe Code usage", "monthly", 20, 100, 200)],
                                   accountSlot="", planName="Pro"),
                    measured_there("kimi", [("Weekly", "weekly", 9, 100, 24)]),
                    measured_there("antigravity", [("Gemini 5H", "session", 0, 100, 5), ("Gemini Weekly", "weekly", 100, 100, 24)],
                                   accountSlot="", planName="Google AI Ultra"),
                    measured_there("antigravity", [("Gemini Weekly", "weekly", 64, 100, 48), ("🪐 One", "weekly", 80, 100, 48)],
                                   accountSlot="b", accountLabel="Second", planName="Google AI Pro")]).encode()}))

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
            let meters = snapshot.accounts.flatMap(\.meters), quota = meters.first { $0.usedPercent != nil }!
            precondition(snapshot.accounts.map(\.id) == [source == "imported" ? "codex/counter/openai/" : "codex/log/Work"])
            precondition(quota.account == "Work")
            if source == "imported" {
                precondition(snapshot.source == "Limit Counter + Provider Hub")
                precondition(quota.usedPercent == 25)
                precondition(meters.first { $0.label == "Credits" }?.used == 42)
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

    static func meters(_ snapshot: HubModelUsageSnapshot, _ choices: HubPlanChoices = HubPlanChoices(data: Data())) -> [String] {
        snapshot.accounts.filter(choices.shows).flatMap(\.meters).map { "\($0.providerID) \($0.account) \($0.label) \(Int($0.usedPercent ?? -1))" }
    }

    static func limits(_ directory: URL, rates: URL, now: Date) async {
        let hub = directory.appendingPathComponent("plans-hub")
        let alone = HubModelUsageReader(home: directory.appendingPathComponent("plans"), ratesURL: rates)
        var snapshot = await alone.snapshot(root: hub, now: now)
        // The logins in use show, the others wait to be chosen. A window past
        // its reset is empty again; a two-day-old answer says nothing.
        precondition(meters(snapshot) == ["claude Work 5-hour 0", "claude Work Weekly 68", "codex Default Weekly 12"], "\(meters(snapshot))")
        precondition(snapshot.accounts.map(\.id) == ["claude/hub/work", "claude/hub/default", "codex/hub/default", "mistral/hub/default"])
        let (work, other) = (snapshot.accounts[0], snapshot.accounts[1])
        precondition(work.name == "Work" && work.plan == "Pro" && work.inUse && other.name == nil && other.plan == "Ultra" && !other.inUse)
        precondition(work.meters[0].resetsAt == nil && work.meters[1].resetsAt == now.addingTimeInterval(86_400) && work.meters[1].minutes == 10_080)
        // Limit Counter adds the providers the hub cannot ask, less those hidden there, and
        // stands in for a login that has no answer. What has lapsed or has no limit is no meter.
        let counted = HubModelUsageReader(home: directory.appendingPathComponent("counted"), ratesURL: rates)
        let both = await counted.snapshot(root: hub, now: now)
        precondition(meters(both) == meters(snapshot) + ["antigravity Default Gemini 5H 0", "antigravity Default Gemini Weekly 100",
                                                         "antigravity Second Gemini Weekly 64", "antigravity Second 🪐 One 80",
                                                         "mistral Default API Monthly 40", "mistral Default Vibe Monthly 20"], "\(meters(both))")
        precondition(both.accounts.dropFirst(4).map(\.id) == ["antigravity/counter/antigravity/", "antigravity/counter/antigravity/b", "codex/counter/openai/",
                                                              "kimi/counter/kimi/", "mistral/counter/mistral/"], "\(both.accounts.map(\.id))")
        rings(both.accounts)
        choices(both.accounts)
        // New answers show in the snapshot already read.
        let file = HubPlanReading.file(root: hub)
        try! FileManager.default.removeItem(at: file)
        try! FileManager.default.copyItem(at: directory.appendingPathComponent("plans-next.json"), to: file)
        try! FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: file.path)
        snapshot = await counted.snapshot(root: hub, now: now.addingTimeInterval(5))
        // Vibe answers now, and the API's month still comes from the same account in Limit Counter.
        precondition(!meters(snapshot).contains("mistral Default Vibe Monthly 20"), "\(meters(snapshot))")
        precondition(snapshot.accounts.first { $0.id == "mistral/hub/default" }!.meters.map { "\($0.label) \(Int($0.usedPercent!))" } == ["API Monthly 40", "Vibe Monthly 21"])
        allowances(directory, now: now)
        precondition(snapshot.refreshedAt == now)
    }

    /// Vibe's client says nothing of the API's month. It comes from the account
    /// in Limit Counter with the same Vibe figure, and never from another.
    static func allowances(_ directory: URL, now: Date) {
        let hub = directory.appendingPathComponent("mistral-hub"), home = directory.appendingPathComponent("mistral-home")
        let file = HubModelUsageReader.counterDirectories(home: home)[0].appendingPathComponent("Library/Preferences/group.com.chrisizatt.LLMUsageCounter.plist")
        for folder in [hub, file.deletingLastPathComponent()] { try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let dates = ISO8601DateFormatter(), month = now.addingTimeInterval(200 * 3_600)
        func login(_ vibe: Double, _ counted: [[(String, String, Double)]], reset: Date? = nil, read: Date? = nil) -> HubPlanAccount {
            let window: [String: Any] = ["id": "43200m", "label": "Vibe Monthly", "minutes": 43_200, "used": vibe, "resets_at": month.timeIntervalSince1970]
            let answer: [String: Any] = ["provider": "mistral", "account": "default", "label": "Default", "active": true, "plan": "Max",
                                         "tried_at": now.timeIntervalSince1970, "read_at": now.timeIntervalSince1970, "windows": [window]]
            try! JSONSerialization.data(withJSONObject: ["schema": 1, "readings": [answer]]).write(to: HubPlanReading.file(root: hub))
            let accounts = counted.enumerated().map { slot, windows -> [String: Any] in
                ["providerID": "mistral", "accountSlot": "\(slot)", "fetchedAt": dates.string(from: read ?? now), "windows": windows.map { label, kind, used in
                    ["label": label, "windowKind": kind, "used": used, "total": 100, "unit": "%", "resetDate": dates.string(from: reset ?? month)] as [String: Any]
                }]
            }
            let snapshots = try! JSONSerialization.data(withJSONObject: accounts)
            try! PropertyListSerialization.data(fromPropertyList: ["cachedQuotaSnapshots": snapshots], format: .binary, options: 0).write(to: file)
            return HubModelUsageReader.accounts(root: hub, home: home, now: now)[0]
        }
        func shown(_ account: HubPlanAccount) -> [String] { account.meters.map { "\($0.label) \(Int($0.usedPercent!))" } }
        func measured(_ api: Double, _ vibe: Double) -> [(String, String, Double)] { [("API usage", "monthly", api), ("Vibe Code usage", "monthly", vibe)] }

        let whole = login(20.004, [measured(40, 20.004)]), ring = HubPlanRing(whole)!
        precondition(shown(whole) == ["API Monthly 40", "Vibe Monthly 20"] && Set(whole.meters.map(\.accountID)) == ["hub/default"], "\(shown(whole))")
        // The API outside and Vibe Code inside, whichever is fuller.
        precondition(ring.outer == 40 && ring.inner == 20 && ring.tightest == 40)
        let turned = HubPlanRing(login(70, [measured(40, 70.5)]))!
        precondition(turned.outer == 40 && turned.inner == 70 && turned.tightest == 70)
        precondition(ring.help("Mistral", now: now).components(separatedBy: "\n").map { $0.components(separatedBy: " used").first! }
                        == ["Mistral · Max", "API Monthly: 40%", "Vibe Monthly: 20%"], ring.help("Mistral", now: now))
        // Another account, another month, or an old reading gives nothing; of two that could be it, the nearer does.
        precondition(shown(login(20, [measured(90, 55)])) == ["Vibe Monthly 20"])
        precondition(shown(login(20, [measured(90, 20)], reset: month.addingTimeInterval(5 * 86_400))) == ["Vibe Monthly 20"])
        precondition(shown(login(20, [measured(90, 20)], read: now.addingTimeInterval(-90_000))) == ["Vibe Monthly 20"])
        precondition(shown(login(20, [measured(90, 22), measured(40, 20.1)])) == ["API Monthly 40", "Vibe Monthly 20"])
        // A plan with one allowance for both has nothing to add, and a week inside a month counts towards its ring.
        precondition(shown(login(20, [[("API and Vibe usage", "monthly", 20)]])) == ["Vibe Monthly 20"])
        let weekly = login(20, [measured(40, 20) + [("API Weekly", "weekly", 65), ("Vibe Code Weekly", "weekly", 30)]])
        precondition(shown(weekly) == ["API Monthly 40", "API Weekly 65", "Vibe Monthly 20"] && HubPlanRing(weekly)!.outer == 65)
    }

    /// What is shown is the user's choice, by account.
    static func choices(_ accounts: [HubPlanAccount]) {
        func account(_ id: String) -> HubPlanAccount { accounts.first { $0.id == id }! }
        var choices = HubPlanChoices(data: Data("not a choice".utf8))
        precondition(choices.data.isEmpty && choices.logins.isEmpty)
        choices.show(true, account("claude/hub/default"), among: accounts)
        choices.show(false, account("antigravity/counter/antigravity/"), among: accounts)
        choices = HubPlanChoices(data: choices.data)
        precondition(accounts.filter { choices.shows($0) && !$0.meters.isEmpty }.map(\.id) == [
            "claude/hub/work", "claude/hub/default", "codex/hub/default", "antigravity/counter/antigravity/b", "mistral/counter/mistral/"])
        precondition(choices.logins == ["claude/work": true, "claude/default": true], "only the hub's logins are asked")
        // Putting the other login in use replaces neither.
        var switched = accounts
        (switched[0].inUse, switched[0].suggested, switched[1].inUse, switched[1].suggested) = (false, false, true, true)
        precondition(switched.prefix(2).allSatisfy(choices.shows))
    }

    /// Two rings of one provider say which is which: by plan, else by name.
    static func rings(_ accounts: [HubPlanAccount]) {
        let none = HubQuotaMeterVisibility(data: Data())
        func captions(_ accounts: [HubPlanAccount]) -> [String] {
            HubPlanRing.shown(accounts, choices: HubPlanChoices(data: Data()), meters: none).map { "\($0.provider) \($0.caption ?? "-")" }
        }
        precondition(captions(accounts) == ["claude -", "codex -", "antigravity Ultra", "antigravity Pro", "mistral -"], "\(captions(accounts))")
        let alike = accounts.map { account in
            var account = account
            if account.providerID == "antigravity" { account.plan = "Google AI Pro" }
            return account
        }
        precondition(captions(alike)[2...3] == ["antigravity Default", "antigravity Second"], "\(captions(alike))")
        let mistral = HubPlanRing(accounts.first { $0.id == "mistral/counter/mistral/" }!)!
        precondition(mistral.outer == 40 && mistral.inner == 20, "Limit Counter's own account has both, too")
        // One model's share is told, not drawn; a hidden meter is neither.
        let second = accounts.first { $0.name == "Second" }!, ring = HubPlanRing(second)!
        precondition(ring.outer == 64 && ring.inner == nil && ring.tightest == 64 && ring.windows.count == 2)
        var hidden = none
        hidden.setVisible(false, for: second.meters[0])
        precondition(HubPlanRing(second, meters: hidden)?.outer == 80)
        hidden.setVisible(false, for: second.meters[1])
        precondition(HubPlanRing(second, meters: hidden) == nil)
        // The flattest layout first, up to three rows of five, each ring once.
        for count in 1...HubPlanArrangement.most {
            let ways = HubPlanArrangement.all(for: count)
            precondition(ways.allSatisfy { $0.rows.flatMap(Array.init) == Array(0..<count) && $0.rows.count <= 3 && $0.rows[0].count <= ($0.beside ? 4 : 5) })
            precondition(!ways.isEmpty && ways.map(\.rows.count) == ways.map(\.rows.count).sorted() && Set(ways.map(\.id)).count == ways.count)
        }
        precondition(HubPlanArrangement.all(for: 0).isEmpty && HubPlanArrangement.all(for: 3)[0].beside && HubPlanArrangement.all(for: 5)[0] == HubPlanArrangement(beside: false, rows: [0..<5]))
    }

    @MainActor static func asking(_ hub: URL, now: Date) async {
        let limits = HubPlanLimits()
        var showing = false, inputs: [String] = [], answer: String?
        limits.connect(root: hub, home: hub, showing: { showing }) { input in
            inputs.append(String(decoding: input, as: UTF8.self))
            if let answer { try answer.write(to: HubPlanReading.file(root: hub), atomically: true, encoding: .utf8) }
        }
        var news = await HubModelUsageStore.askPlans!(false)
        precondition(!news && inputs.isEmpty, "a hidden window asks nothing")
        showing = true
        answer = "{\"schema\": 1, \"readings\": []}"
        news = await limits.ask(now: now)
        precondition(news && inputs == ["{\"chosen\":{},\"every\":[]}"], "\(inputs)")
        news = await limits.ask(now: now.addingTimeInterval(120))
        precondition(!news && inputs.count == 1)
        // Another choice of accounts is asked for at once; every login only for the chooser.
        func choose(_ choices: String) {
            UserDefaults.standard.setVolatileDomain([HubPlanChoices.key: Data(choices.utf8)], forName: UserDefaults.argumentDomain)
        }
        choose(#"{"claude\/hub\/work":true,"kimi\/counter\/kimi\/":true}"#)
        news = await limits.ask(now: now.addingTimeInterval(121))
        precondition(!news && inputs.last == #"{"chosen":{"claude\/work":true},"every":[]}"#, "\(inputs)")
        news = await limits.ask(all: true, now: now.addingTimeInterval(122))
        precondition(!news && inputs.last == #"{"chosen":{"claude\/work":true},"every":["claude","codex","mistral"]}"#, "\(inputs)")
        choose("{}")
        news = await limits.ask(all: true, now: now.addingTimeInterval(123))
        precondition(!news && inputs.count == 3)
        // Every ten minutes while requests run through the hub, else hourly;
        // at once after a change of settings, which may be another login.
        func due(_ age: Double, request: Double? = nil, settings: Double? = nil) -> Bool {
            HubPlanLimits.isDue(asked: now, request: request.map(now.addingTimeInterval), settings: settings.map(now.addingTimeInterval),
                                now: now.addingTimeInterval(age))
        }
        precondition(!due(700) && !due(700, request: -5) && due(700, request: 5) && !due(500, request: 5) && due(3_700))
        precondition(!due(20, settings: -5) && due(20, settings: 5))
        try! "{}".write(to: hub.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        news = await limits.ask(all: true, now: Date())
        precondition(!news && inputs.count == 4, "\(inputs)")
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
                #"{"provider":"\#(provider)","account":"a","label":"Work","active":\#(active),"plan":"Pro","read_at":\#(now.timeIntervalSince1970),"windows":[\#(windows.joined(separator: ","))]}"#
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
        precondition(claude.outer == 40 && claude.inner == 10 && claude.tightest == 40 && claude.windows.count == 3)
        precondition(codex.outer == 100 && codex.inner == nil && claude.back(now: now) == nil && codex.back(now: now) != nil)
        let help = claude.help("Claude", now: now).split(separator: "\n")
        precondition(help.count == 4 && help[0] == "Claude · Work · Pro" && help[2].hasPrefix("300: 10% used, resets "), "\(help)")
        write(60)
        await limits.updateRings(now: now)
        precondition(published == 2 && limits.rings[0].tightest == 60)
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
