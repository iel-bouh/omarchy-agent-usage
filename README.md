# Agent Usage for Omarchy

An Omarchy shell bar widget and keyboard-driven panel showing **daily** and **weekly** usage (tokens, sessions, prompts, and quota windows) for running and active coding agents.

![Agent Usage bar widget and panel preview](preview.png)

## Features

- **Live running detection:** Detects active coding agent processes (`claude`, `codex`, `agy` / `antigravity`, `gemini`, `opencode`, `copilot`, `cursor`, `grok`, `kimi`, `qwen`, `vibe`, `hermes`, `devin`, `muse`, `dsh`, `kimchi`, `mmx`, `pi`, `omp`, and local LLM servers) plus active T3 Code runs.
- **Daily & weekly metrics:** Reads Omarchy's `~/.local/state/omarchy/agents/usage/*.json` records and optionally supplements Antigravity (`agy`) with local T3 Code ACP token counts without double-counting.
- **Interactive keyboard panel:**
  - Daily and weekly summary cards showing both token totals and quota meters with reset countdowns.
  - Filter-aware 7-day token activity bar chart with live hover inspection.
  - **Running** vs. **All active** filter tabs.
  - Expandable per-agent cards with input/output/cache token split, secondary limits, per-model breakdown (today vs. 7d vs. total), and multi-account limits.
- **Native Omarchy integration:** Adapts live to both dark and light themes, respects `omarchy toggle animations` (`Style.duration`), supports horizontal and vertical bars, and mirrors cleanly for RTL languages.

## Installation

```bash
omarchy plugin add https://github.com/iel-bouh/omarchy-agent-usage.git --enable
```

To pin to a specific release tag:

```bash
git clone --branch v1.0.1 --depth 1 https://github.com/iel-bouh/omarchy-agent-usage.git \
  ~/.config/omarchy/plugins/io.github.iel-bouh.agent-usage
omarchy plugin validate ~/.config/omarchy/plugins/io.github.iel-bouh.agent-usage
omarchy-shell shell rescanPlugins
omarchy plugin enable io.github.iel-bouh.agent-usage --section right
```

## Removal

```bash
omarchy plugin remove io.github.iel-bouh.agent-usage
```

## Dependencies

- Omarchy shell (`omarchy-shell` / Quickshell)
- `python3` (standard library only; no third-party Python packages required)

## Bar Interactions

- **Left-click:** Open or close the usage panel.
- **Right-click:** Cycle the bar display metric (`Auto` → `Tokens` → `Quota`).
- **Middle-click:** Refresh local usage and trigger `omarchy-agent-usage-update --limits-only`.

## Keyboard Shortcuts (Panel Open)

- `Up` / `Down` or `j` / `k`: Navigate agent cards.
- `Left` / `Right` or `h` / `l`: Switch between **Running** and **All active** tabs.
- `Enter` / `Space`: Expand or collapse the selected agent's breakdown (or refresh when none selected).
- `f`: Toggle **Running** / **All active** filter.
- `m`: Cycle bar metric (`Auto` / `Tokens` / `Quota`).
- `r`: Refresh usage.
- `Tab` / `Shift+Tab`: Switch to neighboring bar panels.
- `Esc`: Close panel.

## Configuration

Configure inline via `omarchy bar set`:

```bash
omarchy bar set io.github.iel-bouh.agent-usage barScope running-only   # running-first | running-only | all-active
omarchy bar set io.github.iel-bouh.agent-usage barMetric tokens        # auto | tokens | quota
omarchy bar set io.github.iel-bouh.agent-usage refreshIntervalSec 20   # 10..300
omarchy bar set io.github.iel-bouh.agent-usage warnPercent 75          # 50..95
omarchy bar set io.github.iel-bouh.agent-usage urgentPercent 90        # 60..100
omarchy bar set io.github.iel-bouh.agent-usage includeT3Data false     # true | false
```

## IPC

```bash
omarchy-shell io.github.iel-bouh.agent-usage toggle
omarchy-shell io.github.iel-bouh.agent-usage open
omarchy-shell io.github.iel-bouh.agent-usage close
omarchy-shell io.github.iel-bouh.agent-usage refresh
omarchy-shell io.github.iel-bouh.agent-usage cycleMetric
```

## Security & Privacy

Because Omarchy shell plugins run inside the long-lived `omarchy-shell` process, this plugin is designed to be minimal, read-only, and auditable:

- **Zero network access:** The plugin never makes outbound HTTP requests or downloads remote code.
- **Strictly read-only:** Writes no files (the Python collector runs in isolated bytecode-free mode via `python3 -I -B`).
- **Data minimization:** Reads only:
  1. `~/.local/state/omarchy/agents/usage/*.json` (written by Omarchy's own `omarchy-agent-usage-update`).
  2. `/proc/<pid>/{comm,cmdline}` for processes owned by the current UID (matching known agent binary names only; never emits command arguments).
  3. Optionally (`includeT3Data: true`, disableable via `omarchy bar set`), read-only `provider` status in `~/.t3/userdata/statev2.sqlite` and numeric token counts in `~/.t3/userdata/providers/antigravity/*/antigravity-acp/brain/*/.system_generated/logs/transcript.jsonl`. Never reads credentials, tokens, email addresses, or prompt/message content.
- **No shell interpolation:** All subprocess calls use fixed argv arrays (`python3 -I -B ...` and `omarchy-agent-usage-update --limits-only` on explicit user refresh).
- **UI safety:** Every `Text` element explicitly sets `textFormat: Text.PlainText`, all shared tooltip/label sinks pass through `Model.plainText()`, symlinks are rejected, and all input sizes, counts, and numeric values are bounded.

## License

MIT — see [LICENSE](LICENSE).
