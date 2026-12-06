#!/usr/bin/python3
"""Collect daily and weekly usage for running and active coding agents.

Read-only local telemetry:
  - Reads Omarchy agent usage JSON records under ~/.local/state/omarchy/agents/usage/
  - Scans /proc/<pid>/{comm,cmdline} owned by the current UID (matches known binary names only)
  - Optionally reads T3 Code run status and Antigravity ACP numeric token counts under ~/.t3/userdata
  - Enforces strict per-file, aggregate byte, file-count, and record-count budgets
  - Makes zero network requests, writes no files, and emits no credentials or email addresses.
"""

from __future__ import annotations

import argparse
from datetime import date, datetime, timedelta, timezone
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import sys
import time
from typing import Any


MAX_JSON_BYTES = 2 * 1024 * 1024
MAX_TOTAL_JSON_BYTES = 8 * 1024 * 1024
MAX_USAGE_FILES = 64
MAX_USAGE_DIR_ENTRIES = 256
MAX_TRANSCRIPT_BYTES = 16 * 1024 * 1024
MAX_TOTAL_TRANSCRIPT_BYTES = 48 * 1024 * 1024
MAX_TRANSCRIPT_FILES = 64
MAX_PROC_CMDLINE_BYTES = 4096
MAX_AGENTS = 32
MAX_MODELS_PER_AGENT = 6
MAX_MODEL_ENTRIES_SCANNED = 128
MAX_LIMIT_ENTRIES_SCANNED = 32
MAX_RECENT_DAYS = 7

# Process argv[0] / script names mapped to canonical Omarchy agent IDs.
PROC_AGENT_MAP = {
    "agy": "agy",
    "antigravity": "agy",
    "antigravity-acp": "agy",
    "gemini": "agy",
    "claude": "claude",
    "claude-code": "claude",
    "codex": "codex",
    "opencode": "opencode",
    "copilot": "copilot",
    "github-copilot": "copilot",
    "cursor": "cursor",
    "cursor-agent": "cursor",
    "grok": "grok",
    "kimi": "kimi",
    "kimi-code": "kimi",
    "qwen": "qwen",
    "qwen-code": "qwen",
    "vibe": "vibe",
    "mistral-vibe": "vibe",
    "hermes": "hermes",
    "devin": "devin",
    "muse": "muse",
    "dsh": "deepseek",
    "kimchi": "kimchi",
    "mmx": "minimax",
    "pi": "pi",
    "omp": "omp",
    "llama-server": "local",
    "vllm": "local",
}

T3_PROVIDER_MAP = {
    "antigravity": "agy",
    "agy": "agy",
    "gemini": "agy",
    "claude": "claude",
    "claudecode": "claude",
    "claude-code": "claude",
    "anthropic": "claude",
    "codex": "codex",
    "openai": "codex",
    "opencode": "opencode",
    "copilot": "copilot",
    "cursor": "cursor",
    "grok": "grok",
    "kimi": "kimi",
    "qwen": "qwen",
    "vibe": "vibe",
    "hermes": "hermes",
    "devin": "devin",
    "muse": "muse",
    "deepseek": "deepseek",
    "openrouter": "openrouter",
    "local": "local",
}

DEFAULT_NAMES = {
    "agy": "Gemini",
    "claude": "Claude",
    "codex": "Codex",
    "copilot": "GitHub Copilot",
    "cursor": "Cursor",
    "deepseek": "DeepSeek",
    "devin": "Devin",
    "fireworks": "Fireworks",
    "grok": "Grok",
    "grokbot": "Grok Bot",
    "hermes": "Hermes",
    "kimchi": "Kimchi",
    "kimi": "Kimi",
    "local": "Local models",
    "minimax": "MiniMax",
    "muse": "Muse",
    "ollama": "Ollama Cloud",
    "opencode": "OpenCode",
    "openrouter": "OpenRouter",
    "pi": "Pi",
    "omp": "OMP",
    "qwen": "Qwen Code",
    "synthetic": "Synthetic",
    "vibe": "Mistral Vibe",
    "zai": "Z.ai",
}

RUNNER_BINS = {
    "node",
    "nodejs",
    "bun",
    "deno",
    "python",
    "python3",
    "uv",
    "npx",
    "pnpx",
    "env",
}

SHELL_BINS = {"sh", "bash", "zsh", "fish", "dash", "ksh"}


def sanitize_text(value: Any, max_len: int = 120) -> str:
    """Strip control characters and angle brackets from untrusted text."""
    text = str(value or "")
    text = re.sub(r"[\x00-\x1f\x7f]+", " ", text)
    text = re.sub(r"&(lt|gt|#\d+|#x[0-9a-f]+);", "", text, flags=re.IGNORECASE)
    prev = ""
    while text != prev:
        prev = text
        text = re.sub(r"<[^<>]*>", "", text)
    text = text.replace("<", "").replace(">", "")
    text = re.sub(r"\s+", " ", text).strip()
    if len(text) > max_len:
        return text[: max_len - 1].rstrip() + "…"
    return text


def safe_int(value: Any, max_value: int = 10**12) -> int:
    """Convert numeric input to a bounded non-negative integer."""
    if isinstance(value, bool):
        return 0
    try:
        num = float(value)
    except (TypeError, ValueError):
        return 0
    if not math.isfinite(num) or num <= 0:
        return 0
    return min(max_value, int(round(num)))


def safe_float(value: Any, lo: float = 0.0, hi: float = 10.0) -> float:
    """Convert numeric input to a bounded finite float."""
    if isinstance(value, bool):
        return lo
    try:
        num = float(value)
    except (TypeError, ValueError):
        return lo
    if not math.isfinite(num):
        return lo
    return max(lo, min(hi, num))


def parse_timestamp(value: Any) -> datetime | None:
    """Parse ISO strings or epoch seconds/milliseconds safely."""
    if value is None or value == "" or isinstance(value, bool):
        return None
    try:
        if isinstance(value, (int, float)) or str(value).strip().isdigit():
            stamp = float(value)
            if not math.isfinite(stamp) or stamp <= 0:
                return None
            if stamp > 1e12:
                stamp /= 1000.0
            parsed = datetime.fromtimestamp(stamp, timezone.utc)
        else:
            raw = str(value).strip()
            if len(raw) > 64:
                return None
            parsed = datetime.fromisoformat(raw.replace("Z", "+00:00"))
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=timezone.utc)
    except (ValueError, OverflowError, OSError):
        return None
    if parsed.year < 2000 or parsed.year > 2100:
        return None
    return parsed


def local_day_str(value: Any) -> str:
    """Return local YYYY-MM-DD date string for a timestamp, or empty string."""
    parsed = parse_timestamp(value)
    if parsed is None:
        return ""
    try:
        day = parsed.astimezone().date()
    except (ValueError, OverflowError, OSError):
        return ""
    return day.isoformat() if 2000 <= day.year <= 2100 else ""


def recent_local_dates(today_date: date, count: int = MAX_RECENT_DAYS) -> list[str]:
    """Return ordered list of YYYY-MM-DD strings ending on today_date."""
    return [(today_date - timedelta(days=offset)).isoformat() for offset in range(count - 1, -1, -1)]


def read_bounded_json(
    path: Path,
    max_bytes: int = MAX_JSON_BYTES,
    remaining_budget: int | None = None,
) -> tuple[dict[str, Any] | None, int]:
    """Read a JSON object within per-file and aggregate byte limits, rejecting symlinks."""
    try:
        if path.is_symlink() or not path.is_file():
            return None, 0
        size = path.stat().st_size
        limit = max_bytes if remaining_budget is None else min(max_bytes, remaining_budget)
        if size <= 0 or size > limit:
            return None, 0
        with path.open("rb") as handle:
            raw = handle.read(limit + 1)
        if len(raw) > limit:
            return None, 0
        data = json.loads(raw.decode("utf-8"))
        return (data if isinstance(data, dict) else None), len(raw)
    except (OSError, ValueError, TypeError, UnicodeDecodeError):
        return None, 0


def match_process_agent(argv: list[str], comm: str) -> str:
    """Match an argv list and process comm to an agent ID without emitting arguments."""
    if not argv and not comm:
        return ""

    arg0_base = Path(argv[0]).name.lower() if argv and argv[0] else comm.lower()
    if arg0_base in SHELL_BINS:
        return ""
    if arg0_base.startswith("omarchy-agent-usage"):
        return ""

    if arg0_base in PROC_AGENT_MAP:
        if arg0_base in ("pi", "omp"):
            for i, arg in enumerate(argv[1:8], 1):
                if arg == "--provider" and i + 1 < len(argv):
                    mapped = T3_PROVIDER_MAP.get(argv[i + 1].lower(), "")
                    if mapped:
                        return mapped
        return PROC_AGENT_MAP[arg0_base]

    if arg0_base == "gh" and len(argv) > 1 and argv[1].lower() == "copilot":
        return "copilot"

    if arg0_base in RUNNER_BINS:
        for arg in argv[1:5]:
            if not arg or arg.startswith("-"):
                continue
            token = Path(arg).name.lower()
            if token == "collect-usage.py" or token.startswith("omarchy-agent-usage"):
                return ""
            if token in PROC_AGENT_MAP:
                return PROC_AGENT_MAP[token]
            lowered = arg.lower()
            if "@anthropic-ai/claude-code" in lowered:
                return "claude"
            if "@openai/codex" in lowered:
                return "codex"
            if "@github/copilot" in lowered:
                return "copilot"
            if "@google/gemini-cli" in lowered:
                return "agy"
            break

    return ""


def detect_running_processes(proc_dir: Path) -> dict[str, int]:
    """Scan procfs for currently running agent processes owned by the current user."""
    counts: dict[str, int] = {}
    if not proc_dir.is_dir():
        return counts
    uid = os.getuid()
    self_pid = os.getpid()

    try:
        with os.scandir(proc_dir) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                pid = int(name)
                if pid == self_pid:
                    continue
                try:
                    st = entry.stat(follow_symlinks=False)
                    if st.st_uid != uid:
                        continue
                    proc_path = Path(entry.path)
                    with (proc_path / "cmdline").open("rb") as cmd_handle:
                        raw_cmd = cmd_handle.read(MAX_PROC_CMDLINE_BYTES)
                    with (proc_path / "comm").open("rb") as comm_handle:
                        comm = comm_handle.read(128).decode("utf-8", errors="ignore").strip()
                except OSError:
                    continue

                if not raw_cmd and not comm:
                    continue
                argv = [part.decode("utf-8", errors="ignore") for part in raw_cmd.split(b"\x00") if part]
                agent_id = match_process_agent(argv, comm)
                if agent_id:
                    counts[agent_id] = counts.get(agent_id, 0) + 1
    except OSError:
        return counts
    return counts


def detect_t3_running_agents(t3_dir: Path) -> dict[str, int]:
    """Read active T3 Code runs from statev2.sqlite read-only (provider column only)."""
    runs: dict[str, int] = {}
    if t3_dir.is_symlink() or not t3_dir.is_dir():
        return runs
    db_path = t3_dir / "statev2.sqlite"
    if db_path.is_symlink() or not db_path.is_file():
        return runs
    try:
        uri = db_path.resolve().as_uri() + "?mode=ro"
        conn = sqlite3.connect(uri, uri=True, timeout=0.5)
        try:
            rows = conn.execute(
                "SELECT provider FROM orchestration_v2_projection_runs WHERE status = 'running' LIMIT 64"
            ).fetchall()
        finally:
            conn.close()
    except (sqlite3.Error, OSError, ValueError):
        return runs

    for (provider,) in rows:
        key = sanitize_text(provider, 48).lower()
        agent_id = T3_PROVIDER_MAP.get(key, "")
        if agent_id:
            runs[agent_id] = runs.get(agent_id, 0) + 1
    return runs


def normalize_model_key(name: str) -> str:
    """Normalize model identifiers to a consistent hyphenated key."""
    cleaned = re.sub(r"[()]", " ", str(name or "").strip().lower())
    key = re.sub(r"[\s_]+", "-", cleaned)
    return re.sub(r"-+", "-", key).strip("-")


def scan_t3_antigravity_usage(
    t3_dir: Path,
    today_date: date,
    max_total_bytes: int = MAX_TOTAL_TRANSCRIPT_BYTES,
) -> dict[str, Any]:
    """Scan T3 Code Antigravity ACP transcripts for numeric token/session counts within byte limits."""
    dates = recent_local_dates(today_date, MAX_RECENT_DAYS)
    date_set = set(dates)
    today_str = today_date.isoformat()

    by_day = {d: 0 for d in dates}
    today_prompts = 0
    today_sessions = 0
    week_sessions = 0
    today_input = 0
    today_output = 0
    today_cache = 0
    week_input = 0
    week_output = 0
    week_cache = 0
    models_today: dict[str, int] = {}
    models_week: dict[str, int] = {}
    models_total: dict[str, int] = {}

    ag_root = t3_dir / "providers" / "antigravity"
    if t3_dir.is_symlink() or ag_root.is_symlink() or not ag_root.is_dir():
        return {
            "todayTokens": 0,
            "weekTokens": 0,
            "todayPrompts": 0,
            "todaySessions": 0,
            "weekSessions": 0,
            "todayBreakdown": {"input": 0, "output": 0, "cache": 0},
            "weekBreakdown": {"input": 0, "output": 0, "cache": 0},
            "byDay": by_day,
            "modelsToday": models_today,
            "modelsWeek": models_week,
            "modelsTotal": models_total,
        }

    candidates: list[tuple[float, int, Path]] = []
    for path in ag_root.glob("*/antigravity-acp/brain/*/.system_generated/logs/transcript.jsonl"):
        try:
            if path.is_symlink() or not path.is_file():
                continue
            st = path.stat()
            if st.st_size <= 0 or st.st_size > MAX_TRANSCRIPT_BYTES:
                continue
            candidates.append((st.st_mtime, st.st_size, path))
            if len(candidates) >= MAX_USAGE_DIR_ENTRIES:
                break
        except OSError:
            continue

    candidates.sort(key=lambda item: item[0], reverse=True)
    bytes_read = 0

    for _, size, path in candidates[:MAX_TRANSCRIPT_FILES]:
        if bytes_read >= max_total_bytes or bytes_read + size > max_total_bytes:
            continue

        session_today = False
        session_week = False
        current_model = ""
        file_bytes = 0
        try:
            with path.open("rb") as handle:
                for raw_line in handle:
                    file_bytes += len(raw_line)
                    if file_bytes > MAX_TRANSCRIPT_BYTES or bytes_read + file_bytes > max_total_bytes:
                        break
                    line = raw_line.decode("utf-8", errors="ignore").strip()
                    if not line:
                        continue
                    try:
                        step = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(step, dict):
                        continue

                    for field in ("model", "model_name", "model_id"):
                        mval = step.get(field)
                        if isinstance(mval, str) and mval.strip():
                            current_model = normalize_model_key(mval)
                            break

                    day = local_day_str(step.get("created_at") or step.get("timestamp"))
                    if day == today_str:
                        session_today = True
                    if day in date_set:
                        session_week = True

                    step_type = str(step.get("type") or "").upper()
                    step_source = str(step.get("source") or "").upper()
                    if step_type == "USER_INPUT" or step_source == "USER_EXPLICIT":
                        if day == today_str:
                            today_prompts += 1

                    inp = safe_int(step.get("input_tokens"))
                    out = safe_int(step.get("output_tokens"))
                    cache_r = safe_int(step.get("cache_read_tokens"))
                    cache_w = safe_int(step.get("cache_write_tokens"))
                    cache_tot = cache_r + cache_w
                    total = inp + out + cache_tot
                    if total <= 0:
                        continue

                    model_id = current_model or "unknown"
                    if len(models_total) < MAX_MODEL_ENTRIES_SCANNED or model_id in models_total:
                        models_total[model_id] = models_total.get(model_id, 0) + total
                    if day == today_str:
                        if len(models_today) < MAX_MODEL_ENTRIES_SCANNED or model_id in models_today:
                            models_today[model_id] = models_today.get(model_id, 0) + total
                        today_input += inp
                        today_output += out
                        today_cache += cache_tot
                    if day in date_set:
                        by_day[day] += total
                        if len(models_week) < MAX_MODEL_ENTRIES_SCANNED or model_id in models_week:
                            models_week[model_id] = models_week.get(model_id, 0) + total
                        week_input += inp
                        week_output += out
                        week_cache += cache_tot
        except OSError:
            continue
        finally:
            bytes_read += file_bytes

        if session_today:
            today_sessions += 1
        if session_week:
            week_sessions += 1

    return {
        "todayTokens": by_day.get(today_str, 0),
        "weekTokens": sum(by_day.values()),
        "todayPrompts": today_prompts,
        "todaySessions": today_sessions,
        "weekSessions": week_sessions,
        "todayBreakdown": {"input": today_input, "output": today_output, "cache": today_cache},
        "weekBreakdown": {"input": week_input, "output": week_output, "cache": week_cache},
        "byDay": by_day,
        "modelsToday": models_today,
        "modelsWeek": models_week,
        "modelsTotal": models_total,
    }


def classify_limits(raw_limits: Any, stale: bool) -> tuple[dict[str, Any] | None, dict[str, Any] | None, list[dict[str, Any]]]:
    """Split raw limit entries into daily/session, weekly, and other buckets."""
    if not isinstance(raw_limits, list):
        return None, None, []

    daily_exact: dict[str, Any] | None = None
    session_limit: dict[str, Any] | None = None
    weekly_limit: dict[str, Any] | None = None
    other_limits: list[dict[str, Any]] = []

    for entry in raw_limits[:MAX_LIMIT_ENTRIES_SCANNED]:
        if not isinstance(entry, dict):
            continue
        label = sanitize_text(entry.get("label") or entry.get("title") or "", 64)
        title = sanitize_text(entry.get("title") or label, 32)
        if not label and not title:
            continue
        pct_raw = entry.get("percent")
        if isinstance(pct_raw, bool) or pct_raw is None:
            continue
        try:
            pct_val = float(pct_raw)
        except (TypeError, ValueError):
            continue
        if not math.isfinite(pct_val) or pct_val < 0:
            continue

        item = {
            "label": label or title,
            "title": title or label,
            "percent": round(max(0.0, min(1.0, pct_val)), 4),
            "resetsAt": sanitize_text(entry.get("resetsAt") or "", 48),
            "stale": bool(stale),
        }
        lower = f"{label} {title}".lower()
        is_scoped = "/" in title or "claude" in lower or "gpt" in lower or "fable" in lower
        if not is_scoped and any(tok in lower for tok in ("week", "7-day", "7d", "seven")):
            if weekly_limit is None or item["percent"] > weekly_limit["percent"]:
                weekly_limit = item
        elif any(tok in lower for tok in ("daily", "today", "24h", "24-hour")):
            if daily_exact is None or item["percent"] > daily_exact["percent"]:
                daily_exact = item
        elif any(tok in lower for tok in ("session", "5-hour", "5h", "hour")):
            if session_limit is None or item["percent"] > session_limit["percent"]:
                session_limit = item
        else:
            if len(other_limits) < 4:
                other_limits.append(item)

    daily_limit = daily_exact or session_limit
    if daily_exact and session_limit:
        other_limits.insert(0, session_limit)
        other_limits = other_limits[:4]
    return daily_limit, weekly_limit, other_limits


def parse_balance(raw: Any) -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    rem = raw.get("remaining")
    if isinstance(rem, bool) or rem is None:
        return None
    val = safe_float(rem, 0.0, 1e9)
    funded = safe_float(raw.get("funded"), 0.0, 1e9)
    return {
        "remaining": round(val, 2),
        "funded": round(funded, 2),
        "currency": sanitize_text(raw.get("currency") or "USD", 8) or "USD",
        "estimated": raw.get("estimated") is True,
    }


def parse_spend(raw: Any) -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    amount = raw.get("amount")
    if isinstance(amount, bool) or amount is None:
        return None
    val = safe_float(amount, 0.0, 1e9)
    cap = safe_float(raw.get("cap"), 0.0, 1e9)
    return {
        "amount": round(val, 2),
        "cap": round(cap, 2),
        "currency": sanitize_text(raw.get("currency") or "USD", 8) or "USD",
        "estimated": raw.get("estimated") is True,
    }


def extract_models(today_map: Any, week_map: Any, total_map: Any) -> list[dict[str, Any]]:
    """Combine today, 7-day, and total model token usage into sorted bounded entries."""
    combined: dict[str, dict[str, int]] = {}
    if isinstance(today_map, dict):
        for idx, (model_id, tokens) in enumerate(today_map.items()):
            if idx >= MAX_MODEL_ENTRIES_SCANNED:
                break
            key = sanitize_text(model_id, 64)
            if not key:
                continue
            val = safe_int(tokens)
            if val > 0:
                combined.setdefault(key, {"today": 0, "week": 0, "total": 0})["today"] += val
    if isinstance(week_map, dict):
        for idx, (model_id, tokens) in enumerate(week_map.items()):
            if idx >= MAX_MODEL_ENTRIES_SCANNED:
                break
            key = sanitize_text(model_id, 64)
            if not key:
                continue
            val = safe_int(tokens)
            if val > 0:
                combined.setdefault(key, {"today": 0, "week": 0, "total": 0})["week"] += val
    if isinstance(total_map, dict):
        for idx, (model_id, bucket) in enumerate(total_map.items()):
            if idx >= MAX_MODEL_ENTRIES_SCANNED:
                break
            key = sanitize_text(model_id, 64)
            if not key:
                continue
            if isinstance(bucket, dict):
                val = (
                    safe_int(bucket.get("inputTokens"))
                    + safe_int(bucket.get("outputTokens"))
                    + safe_int(bucket.get("cacheReadInputTokens"))
                    + safe_int(bucket.get("cacheCreationInputTokens"))
                )
            else:
                val = safe_int(bucket)
            if val > 0:
                combined.setdefault(key, {"today": 0, "week": 0, "total": 0})["total"] += val

    items = [
        {
            "id": mid,
            "todayTokens": counts["today"],
            "weekTokens": max(counts["today"], counts["week"]),
            "totalTokens": max(counts["today"], counts["week"], counts["total"]),
        }
        for mid, counts in combined.items()
    ]
    items.sort(key=lambda item: (-item["todayTokens"], -item["weekTokens"], -item["totalTokens"], item["id"]))
    return items[:MAX_MODELS_PER_AGENT]


def extract_token_split(total_map: Any) -> dict[str, int]:
    """Sum input, output, and cache tokens from Omarchy modelUsage buckets."""
    inp = out = cache = 0
    if isinstance(total_map, dict):
        for idx, bucket in enumerate(total_map.values()):
            if idx >= MAX_MODEL_ENTRIES_SCANNED:
                break
            if isinstance(bucket, dict):
                inp += safe_int(bucket.get("inputTokens"))
                out += safe_int(bucket.get("outputTokens"))
                cache += safe_int(bucket.get("cacheReadInputTokens")) + safe_int(bucket.get("cacheCreationInputTokens"))
    return {"input": inp, "output": out, "cache": cache}


def build_agent_record(
    agent_id: str,
    raw: dict[str, Any] | None,
    proc_count: int,
    t3_runs: int,
    dates: list[str],
    t3_agy_stats: dict[str, Any] | None,
) -> dict[str, Any]:
    raw = raw or {}
    today_str = dates[-1]
    name = sanitize_text(raw.get("name") or DEFAULT_NAMES.get(agent_id, agent_id.capitalize()), 40)
    tier_label = sanitize_text(raw.get("tierLabel") or "", 32)
    usage_status = sanitize_text(raw.get("usageStatusText") or "", 80)
    ready = raw.get("ready") is True
    stale = raw.get("limitsStale") is True

    daily_limit, weekly_limit, other_limits = classify_limits(raw.get("limits"), stale)

    accounts_out: list[dict[str, Any]] = []
    raw_accounts = raw.get("accounts")
    if isinstance(raw_accounts, list) and len(raw_accounts) > 1:
        for idx, acct in enumerate(raw_accounts[:8], 1):
            if not isinstance(acct, dict):
                continue
            acct_stale = acct.get("stale") is True
            a_daily, a_weekly, _ = classify_limits(acct.get("limits"), acct_stale)
            label = sanitize_text(acct.get("label") or acct.get("id") or f"Account {idx}", 40)
            accounts_out.append({
                "label": label,
                "plan": sanitize_text(acct.get("plan") or "", 24),
                "active": acct.get("active") is True,
                "dailyLimit": a_daily,
                "weeklyLimit": a_weekly,
            })

    by_day = {d: 0 for d in dates}
    raw_recent = raw.get("recentDays")
    if isinstance(raw_recent, list):
        for entry in raw_recent[:32]:
            if not isinstance(entry, dict):
                continue
            d = sanitize_text(entry.get("date") or "", 16)
            if d in by_day:
                by_day[d] = max(by_day[d], safe_int(entry.get("messageCount")))

    today_tokens = safe_int(raw.get("todayTotalTokens"))
    if today_tokens > by_day[today_str]:
        by_day[today_str] = today_tokens

    today_prompts = safe_int(raw.get("todayPrompts"))
    today_sessions = safe_int(raw.get("todaySessions"))
    total_sessions = safe_int(raw.get("totalSessions"))

    today_map = raw.get("todayTokensByModel")
    week_map: Any = None
    total_map = raw.get("modelUsage")
    token_split = extract_token_split(total_map)

    if agent_id == "agy" and t3_agy_stats:
        for d in dates:
            by_day[d] = max(by_day[d], safe_int(t3_agy_stats["byDay"].get(d)))
        today_tokens = max(today_tokens, by_day[today_str], safe_int(t3_agy_stats["todayTokens"]))
        today_prompts = max(today_prompts, safe_int(t3_agy_stats["todayPrompts"]))
        today_sessions = max(today_sessions, safe_int(t3_agy_stats["todaySessions"]))
        total_sessions = max(total_sessions, safe_int(t3_agy_stats["weekSessions"]))
        if not today_map and t3_agy_stats["modelsToday"]:
            today_map = t3_agy_stats["modelsToday"]
        if t3_agy_stats["modelsWeek"]:
            week_map = t3_agy_stats["modelsWeek"]
        if not total_map and t3_agy_stats["modelsTotal"]:
            total_map = t3_agy_stats["modelsTotal"]
        wb = t3_agy_stats["weekBreakdown"]
        if sum(token_split.values()) == 0 and sum(wb.values()) > 0:
            token_split = wb

    recent_days = [{"date": d, "tokens": by_day[d]} for d in dates]
    week_tokens = sum(by_day.values())
    models = extract_models(today_map, week_map, total_map)

    balance = parse_balance(raw.get("balance"))
    spend = parse_spend(raw.get("spend"))
    running = proc_count > 0 or t3_runs > 0
    has_usage = (
        today_tokens > 0
        or week_tokens > 0
        or today_prompts > 0
        or today_sessions > 0
        or daily_limit is not None
        or weekly_limit is not None
        or len(other_limits) > 0
        or balance is not None
        or spend is not None
    )
    is_active = running or ready or has_usage

    peak_percent = max(
        daily_limit["percent"] if daily_limit else 0.0,
        weekly_limit["percent"] if weekly_limit else 0.0,
    )

    return {
        "id": sanitize_text(agent_id, 32),
        "name": name,
        "running": running,
        "processCount": proc_count,
        "activeRuns": t3_runs,
        "ready": ready,
        "active": is_active,
        "tierLabel": tier_label,
        "usageStatusText": usage_status,
        "dailyLimit": daily_limit,
        "weeklyLimit": weekly_limit,
        "otherLimits": other_limits,
        "accounts": accounts_out,
        "todayTokens": today_tokens,
        "weekTokens": week_tokens,
        "todayPrompts": today_prompts,
        "todaySessions": today_sessions,
        "totalSessions": total_sessions,
        "tokenSplit": token_split,
        "recentDays": recent_days,
        "models": models,
        "balance": balance,
        "spend": spend,
        "peakPercent": round(peak_percent, 4),
    }


def _agent_sort_key(agent: dict[str, Any]) -> tuple[Any, ...]:
    return (
        not agent["running"],
        -(agent["activeRuns"] > 0),
        -agent["todayTokens"],
        -agent["weekTokens"],
        -agent["peakPercent"],
        agent["name"].lower(),
    )


def _iter_bounded_usage_paths(
    usage_dir: Path,
    priority_ids: set[str],
    max_files: int,
) -> list[tuple[str, Path]]:
    """Collect a bounded list of usage JSON paths, prioritizing live running agents."""
    if usage_dir.is_symlink() or not usage_dir.is_dir():
        return []

    selected: list[tuple[str, Path]] = []
    seen: set[str] = set()

    for agent_id in sorted(priority_ids):
        if len(selected) >= max_files:
            break
        candidate = usage_dir / f"{agent_id}.json"
        if not candidate.is_symlink() and candidate.is_file():
            selected.append((agent_id, candidate))
            seen.add(agent_id)

    remaining: list[tuple[str, Path]] = []
    try:
        with os.scandir(usage_dir) as it:
            for scanned, entry in enumerate(it):
                if scanned >= MAX_USAGE_DIR_ENTRIES:
                    break
                name = entry.name
                if not name.endswith(".json") or len(name) <= 5:
                    continue
                agent_id = name[:-5]
                if agent_id in seen:
                    continue
                try:
                    if entry.is_symlink() or not entry.is_file(follow_symlinks=False):
                        continue
                except OSError:
                    continue
                remaining.append((agent_id, Path(entry.path)))
    except OSError:
        return selected

    remaining.sort(key=lambda item: item[0])
    slots_left = max(0, max_files - len(selected))
    selected.extend(remaining[:slots_left])
    return selected


def collect(
    usage_dir: Path,
    t3_dir: Path,
    proc_dir: Path,
    now_dt: datetime | None = None,
    include_t3: bool = True,
    max_usage_files: int = MAX_USAGE_FILES,
    max_total_json_bytes: int = MAX_TOTAL_JSON_BYTES,
    max_agents: int = MAX_AGENTS,
    max_total_transcript_bytes: int = MAX_TOTAL_TRANSCRIPT_BYTES,
) -> dict[str, Any]:
    """Collect and aggregate running + active agent daily and weekly usage within strict budgets."""
    now_local = (now_dt or datetime.now().astimezone()).astimezone()
    today_date = now_local.date()
    dates = recent_local_dates(today_date, MAX_RECENT_DAYS)

    proc_counts = detect_running_processes(proc_dir)
    t3_runs = detect_t3_running_agents(t3_dir) if include_t3 else {}
    t3_agy_stats = (
        scan_t3_antigravity_usage(t3_dir, today_date, max_total_bytes=max_total_transcript_bytes)
        if include_t3
        else None
    )

    max_usage_files = max(1, int(max_usage_files))
    max_total_json_bytes = max(0, int(max_total_json_bytes))
    max_agents = max(1, int(max_agents))
    max_total_transcript_bytes = max(0, int(max_total_transcript_bytes))

    priority_ids = set(proc_counts.keys()) | set(t3_runs.keys())
    usage_paths = _iter_bounded_usage_paths(usage_dir, priority_ids, max_usage_files)

    # Stream-convert each JSON file straight into a compact summary record so raw
    # parsed payloads are never retained in memory and total bytes/records stay bounded.
    agents: list[dict[str, Any]] = []
    handled_ids: set[str] = set()
    bytes_loaded = 0

    def retain_agent(record: dict[str, Any]) -> None:
        if not record["active"]:
            return
        if len(agents) < max_agents:
            agents.append(record)
            return
        agents.sort(key=_agent_sort_key)
        if _agent_sort_key(record) < _agent_sort_key(agents[-1]):
            agents[-1] = record

    for agent_id, path in usage_paths:
        handled_ids.add(agent_id)
        remaining_bytes = max(0, max_total_json_bytes - bytes_loaded)
        if remaining_bytes <= 0:
            if agent_id not in priority_ids:
                continue
            raw = None
        else:
            raw, consumed = read_bounded_json(path, max_bytes=MAX_JSON_BYTES, remaining_budget=remaining_bytes)
            bytes_loaded += consumed
            if raw is None and agent_id not in priority_ids:
                continue
        record = build_agent_record(
            agent_id=agent_id,
            raw=raw,
            proc_count=proc_counts.get(agent_id, 0),
            t3_runs=t3_runs.get(agent_id, 0),
            dates=dates,
            t3_agy_stats=t3_agy_stats if agent_id == "agy" else None,
        )
        retain_agent(record)

    for agent_id in sorted(priority_ids - handled_ids):
        record = build_agent_record(
            agent_id=agent_id,
            raw=None,
            proc_count=proc_counts.get(agent_id, 0),
            t3_runs=t3_runs.get(agent_id, 0),
            dates=dates,
            t3_agy_stats=t3_agy_stats if agent_id == "agy" else None,
        )
        retain_agent(record)

    agents.sort(key=_agent_sort_key)

    total_by_day = {d: 0 for d in dates}
    today_tokens_sum = 0
    week_tokens_sum = 0
    today_prompts_sum = 0
    today_sessions_sum = 0
    running_count = 0

    for agent in agents:
        if agent["running"]:
            running_count += 1
        today_tokens_sum += agent["todayTokens"]
        week_tokens_sum += agent["weekTokens"]
        today_prompts_sum += agent["todayPrompts"]
        today_sessions_sum += agent["todaySessions"]
        for day_entry in agent["recentDays"]:
            d = day_entry["date"]
            if d in total_by_day:
                total_by_day[d] += day_entry["tokens"]

    return {
        "schemaVersion": 1,
        "collectedAtMs": int(time.time() * 1000),
        "todayDate": today_date.isoformat(),
        "runningCount": running_count,
        "activeCount": len(agents),
        "totals": {
            "todayTokens": today_tokens_sum,
            "weekTokens": week_tokens_sum,
            "todayPrompts": today_prompts_sum,
            "todaySessions": today_sessions_sum,
            "recentDays": [{"date": d, "tokens": total_by_day[d]} for d in dates],
        },
        "agents": agents,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Collect daily and weekly agent usage JSON.")
    parser.add_argument(
        "--usage-dir",
        default=os.environ.get("OMARCHY_AGENT_USAGE_DIR")
        or str(Path(os.environ.get("XDG_STATE_HOME") or (Path.home() / ".local" / "state")) / "omarchy" / "agents" / "usage"),
    )
    parser.add_argument(
        "--t3-dir",
        default=os.environ.get("T3_USERDATA_DIR") or str(Path.home() / ".t3" / "userdata"),
    )
    parser.add_argument("--proc-dir", default=os.environ.get("PROC_DIR") or "/proc")
    parser.add_argument("--no-t3", action="store_true", help="Skip reading ~/.t3/userdata local activity.")
    args = parser.parse_args()

    payload = collect(
        Path(args.usage_dir),
        Path(args.t3_dir),
        Path(args.proc_dir),
        include_t3=not args.no_t3,
    )
    sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
