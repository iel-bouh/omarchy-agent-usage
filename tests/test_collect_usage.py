#!/usr/bin/python3
"""Unit and security-hygiene tests for io.github.iel-bouh.agent-usage."""

from __future__ import annotations

from datetime import datetime, timedelta
import importlib.util
import json
from pathlib import Path
import re
import sqlite3
import tempfile
import unittest


PLUGIN_DIR = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("collect_usage", PLUGIN_DIR / "bin" / "collect-usage.py")
collect_usage = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(collect_usage)


class CollectUsageTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.usage_dir = self.root / "usage"
        self.t3_dir = self.root / "t3"
        self.proc_dir = self.root / "proc"
        self.usage_dir.mkdir(parents=True)
        self.t3_dir.mkdir(parents=True)
        self.proc_dir.mkdir(parents=True)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _add_proc(self, pid: int, argv: list[str], comm: str) -> None:
        p = self.proc_dir / str(pid)
        p.mkdir()
        (p / "cmdline").write_bytes(b"\x00".join(a.encode() for a in argv) + b"\x00")
        (p / "comm").write_text(comm + "\n", encoding="utf-8")

    def test_daily_weekly_aggregation_and_process_detection(self) -> None:
        now = datetime(2026, 12, 5, 18, 0, 0).astimezone()
        today = now.date().isoformat()
        yesterday = (now.date() - timedelta(days=1)).isoformat()

        (self.usage_dir / "claude.json").write_text(
            json.dumps({
                "id": "claude",
                "name": "Claude",
                "ready": True,
                "tierLabel": "Max 20x",
                "accountName": "private@example.com",
                "todayTotalTokens": 125000,
                "todayPrompts": 12,
                "todaySessions": 2,
                "recentDays": [
                    {"date": yesterday, "messageCount": 300000},
                    {"date": today, "messageCount": 125000},
                ],
                "limits": [
                    {"label": "Session (5-hour)", "title": "Session", "percent": 0.24, "resetsAt": "2026-12-05T21:00:00Z"},
                    {"label": "Weekly (7-day)", "title": "Weekly", "percent": 0.41, "resetsAt": "2026-12-10T00:00:00Z"},
                ],
                "modelUsage": {
                    "claude-opus-4-5": {"inputTokens": 100000, "outputTokens": 25000}
                },
            }),
            encoding="utf-8",
        )
        # Idle unconfigured agent should be filtered out.
        (self.usage_dir / "grok.json").write_text(
            json.dumps({"id": "grok", "name": "Grok", "ready": False, "limits": [], "todayTotalTokens": 0, "recentDays": []}),
            encoding="utf-8",
        )

        self._add_proc(11111, ["claude", "--api-key=secret-token"], "claude")
        self._add_proc(22222, ["bash", "-c", "claude"], "bash")
        self._add_proc(33333, ["omarchy-agent-usage-claude"], "omarchy-agent-u")

        out = collect_usage.collect(self.usage_dir, self.t3_dir, self.proc_dir, now_dt=now)
        serialized = json.dumps(out)
        self.assertNotIn("private@example.com", serialized)
        self.assertNotIn("secret-token", serialized)
        self.assertEqual(out["runningCount"], 1)
        self.assertEqual(out["activeCount"], 1)
        self.assertEqual(out["totals"]["todayTokens"], 125000)
        self.assertEqual(out["totals"]["weekTokens"], 425000)
        agent = out["agents"][0]
        self.assertEqual(agent["id"], "claude")
        self.assertTrue(agent["running"])
        self.assertEqual(agent["processCount"], 1)
        self.assertEqual(agent["dailyLimit"]["percent"], 0.24)
        self.assertEqual(agent["weeklyLimit"]["percent"], 0.41)

    def test_t3_antigravity_transcripts_and_opt_out(self) -> None:
        now = datetime(2026, 12, 5, 18, 0, 0).astimezone()
        today_iso = now.isoformat()
        (self.usage_dir / "agy.json").write_text(
            json.dumps({
                "id": "agy",
                "name": "Gemini",
                "ready": True,
                "limits": [{"label": "Weekly (7-day)", "title": "Weekly", "percent": 0.12, "resetsAt": "2026-12-12T00:00:00Z"}],
                "todayTotalTokens": 0,
                "recentDays": [{"date": now.date().isoformat(), "messageCount": 0}],
            }),
            encoding="utf-8",
        )

        db = self.t3_dir / "statev2.sqlite"
        conn = sqlite3.connect(db)
        conn.execute("CREATE TABLE orchestration_v2_projection_runs (run_id TEXT, provider TEXT, status TEXT)")
        conn.execute("INSERT INTO orchestration_v2_projection_runs VALUES ('r1', 'antigravity', 'running')")
        conn.commit()
        conn.close()

        log_dir = self.t3_dir / "providers" / "antigravity" / "hash1" / "antigravity-acp" / "brain" / "sess1" / ".system_generated" / "logs"
        log_dir.mkdir(parents=True)
        (log_dir / "transcript.jsonl").write_text(
            "\n".join([
                json.dumps({"source": "USER_EXPLICIT", "type": "USER_INPUT", "created_at": today_iso, "content": "secret prompt"}),
                json.dumps({
                    "source": "MODEL",
                    "model": "gemini-4-neon-high",
                    "created_at": today_iso,
                    "input_tokens": 1000,
                    "output_tokens": 200,
                    "cache_read_tokens": 800,
                }),
            ]) + "\n",
            encoding="utf-8",
        )

        out = collect_usage.collect(self.usage_dir, self.t3_dir, self.proc_dir, now_dt=now, include_t3=True)
        self.assertNotIn("secret prompt", json.dumps(out))
        self.assertEqual(out["runningCount"], 1)
        agy = out["agents"][0]
        self.assertEqual(agy["id"], "agy")
        self.assertTrue(agy["running"])
        self.assertEqual(agy["activeRuns"], 1)
        self.assertEqual(agy["todayTokens"], 2000)
        self.assertEqual(agy["weekTokens"], 2000)
        self.assertEqual(agy["todayPrompts"], 1)
        self.assertEqual(agy["todaySessions"], 1)
        self.assertEqual(agy["tokenSplit"], {"input": 1000, "output": 200, "cache": 800})
        self.assertEqual(agy["models"][0]["weekTokens"], 2000)

        # Opting out of T3 local data ignores statev2.sqlite and ACP transcripts.
        out_no_t3 = collect_usage.collect(self.usage_dir, self.t3_dir, self.proc_dir, now_dt=now, include_t3=False)
        self.assertEqual(out_no_t3["runningCount"], 0)
        self.assertEqual(out_no_t3["agents"][0]["todayTokens"], 0)

    def test_pi_provider_process_mapping(self) -> None:
        self.assertEqual(collect_usage.match_process_agent(["pi", "--provider", "anthropic"], "pi"), "claude")
        self.assertEqual(collect_usage.match_process_agent(["pi"], "pi"), "pi")
        self.assertEqual(collect_usage.match_process_agent(["node", "/usr/lib/node_modules/@openai/codex/bin/codex.js"], "node"), "codex")

    def test_sanitizes_markup_and_bad_numbers_and_skips_symlinks(self) -> None:
        now = datetime(2026, 12, 5, 18, 0, 0).astimezone()
        tracker = '<img src="https://example.invalid/tracker">'
        (self.usage_dir / "codex.json").write_text(
            json.dumps({
                "id": "codex",
                "name": f"{tracker}Codex<b>!",
                "ready": True,
                "tierLabel": f"{tracker}Pro",
                "usageStatusText": f"Alert {tracker}",
                "todayTotalTokens": -50,
                "todayPrompts": True,
                "limits": [
                    {"label": f"Daily {tracker}", "title": f"Daily {tracker}", "percent": 1.8, "resetsAt": "2026-12-06T00:00:00Z"}
                ],
                "todayTokensByModel": {f"gpt-5{tracker}": 500},
            }),
            encoding="utf-8",
        )
        sym_target = self.root / "evil.json"
        sym_target.write_text('{"id":"evil","name":"Evil","ready":true}', encoding="utf-8")
        (self.usage_dir / "evil.json").symlink_to(sym_target)

        out = collect_usage.collect(self.usage_dir, self.t3_dir, self.proc_dir, now_dt=now)
        self.assertEqual(len(out["agents"]), 1)
        ag = out["agents"][0]
        self.assertNotIn("<", ag["name"])
        self.assertNotIn(">", ag["name"])
        self.assertNotIn("tracker", ag["name"])
        self.assertNotIn("<", ag["tierLabel"])
        self.assertNotIn("<", ag["usageStatusText"])
        self.assertNotIn("<", ag["dailyLimit"]["label"])
        self.assertNotIn("<", ag["models"][0]["id"])
        self.assertEqual(ag["todayTokens"], 0)
        self.assertEqual(ag["todayPrompts"], 0)
        self.assertEqual(ag["dailyLimit"]["percent"], 1.0)

    def test_bounds_usage_files_and_retained_agents_while_prioritizing_running(self) -> None:
        now = datetime(2026, 12, 5, 18, 0, 0).astimezone()
        today = now.date().isoformat()
        for idx in range(20):
            aid = f"agent{idx:02d}"
            (self.usage_dir / f"{aid}.json").write_text(
                json.dumps({
                    "id": aid,
                    "name": f"Agent {idx:02d}",
                    "ready": True,
                    "todayTotalTokens": (idx + 1) * 1000,
                    "recentDays": [{"date": today, "messageCount": (idx + 1) * 1000}],
                }),
                encoding="utf-8",
            )
        # Running agent sorts last alphabetically ("zz_claude" -> actually use "claude" and pad others?
        # Use "vibe" which sorts after "agent00".."agent19" to verify priority selection).
        (self.usage_dir / "vibe.json").write_text(
            json.dumps({
                "id": "vibe",
                "name": "Mistral Vibe",
                "ready": True,
                "todayTotalTokens": 500,
                "recentDays": [{"date": today, "messageCount": 500}],
            }),
            encoding="utf-8",
        )
        self._add_proc(44444, ["vibe"], "vibe")

        out = collect_usage.collect(
            self.usage_dir,
            self.t3_dir,
            self.proc_dir,
            now_dt=now,
            max_usage_files=8,
            max_agents=5,
        )
        self.assertEqual(len(out["agents"]), 5)
        self.assertEqual(out["activeCount"], 5)
        self.assertEqual(out["runningCount"], 1)
        self.assertEqual(out["agents"][0]["id"], "vibe")
        self.assertTrue(out["agents"][0]["running"])

    def test_bounds_total_json_bytes_across_usage_files(self) -> None:
        now = datetime(2026, 12, 5, 18, 0, 0).astimezone()
        today = now.date().isoformat()
        padding = "x" * 1200
        for idx in range(10):
            aid = f"a{idx:02d}"
            (self.usage_dir / f"{aid}.json").write_text(
                json.dumps({
                    "id": aid,
                    "name": f"Agent {idx}",
                    "ready": True,
                    "todayTotalTokens": 1000,
                    "recentDays": [{"date": today, "messageCount": 1000}],
                    "extra": padding,
                }),
                encoding="utf-8",
            )

        # Each file is ~1.3 KB, so a 3 KB aggregate budget must allow at most 2 files.
        out = collect_usage.collect(
            self.usage_dir,
            self.t3_dir,
            self.proc_dir,
            now_dt=now,
            max_total_json_bytes=3000,
        )
        self.assertLessEqual(len(out["agents"]), 2)
        self.assertGreaterEqual(len(out["agents"]), 1)

    def test_bounds_total_transcript_bytes(self) -> None:
        now = datetime(2026, 12, 5, 18, 0, 0).astimezone()
        today_iso = now.isoformat()
        for idx in range(4):
            log_dir = (
                self.t3_dir
                / "providers"
                / "antigravity"
                / "hash1"
                / "antigravity-acp"
                / "brain"
                / f"sess{idx}"
                / ".system_generated"
                / "logs"
            )
            log_dir.mkdir(parents=True)
            payload = json.dumps({
                "source": "MODEL",
                "model": "gemini-4",
                "created_at": today_iso,
                "input_tokens": 1000,
                "output_tokens": 0,
                "note": "z" * 400,
            })
            (log_dir / "transcript.jsonl").write_text(payload + "\n", encoding="utf-8")

        # Each transcript is ~520 bytes; an 1100-byte total cap permits at most 2 transcripts.
        stats = collect_usage.scan_t3_antigravity_usage(self.t3_dir, now.date(), max_total_bytes=1100)
        self.assertLessEqual(stats["todayTokens"], 2000)
        self.assertGreaterEqual(stats["todayTokens"], 1000)


class SecurityHygieneTests(unittest.TestCase):
    def test_every_qml_text_uses_plain_text_format(self) -> None:
        qml = (PLUGIN_DIR / "BarWidget.qml").read_text(encoding="utf-8")
        blocks = list(re.finditer(r"\bText\s*\{", qml))
        self.assertGreater(len(blocks), 10)
        for match in blocks:
            window = qml[match.start() : match.start() + 300]
            self.assertIn("textFormat: Text.PlainText", window, f"Missing PlainText near offset {match.start()}")

    def test_no_shell_interpolation_network_or_hardcoded_home(self) -> None:
        qml = (PLUGIN_DIR / "BarWidget.qml").read_text(encoding="utf-8")
        py = (PLUGIN_DIR / "bin" / "collect-usage.py").read_text(encoding="utf-8")
        js = (PLUGIN_DIR / "Model.js").read_text(encoding="utf-8")

        self.assertIn('"python3", "-I", "-B"', qml)
        for source in (qml, py, js):
            self.assertNotIn("bash -c", source)
            self.assertNotIn("sh -c", source)
            self.assertNotIn("XMLHttpRequest", source)
            self.assertNotIn("urllib", source)
            self.assertNotIn("/home/", source)

    def test_manifest_id_matches_qml_module_and_ipc_target(self) -> None:
        manifest = json.loads((PLUGIN_DIR / "manifest.json").read_text(encoding="utf-8"))
        qml = (PLUGIN_DIR / "BarWidget.qml").read_text(encoding="utf-8")
        plugin_id = manifest["id"]
        self.assertEqual(plugin_id, "io.github.iel-bouh.agent-usage")
        self.assertIn(f'moduleName: "{plugin_id}"', qml)
        self.assertIn(f'target: "{plugin_id}"', qml)


if __name__ == "__main__":
    unittest.main()
