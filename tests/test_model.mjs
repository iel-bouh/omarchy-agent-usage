import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import vm from "node:vm";

const pluginDir = path.resolve(import.meta.dirname, "..");
const rawSource = fs.readFileSync(path.join(pluginDir, "Model.js"), "utf8");
// Strip QML-only `.pragma library` header to evaluate the exact module in Node.
const jsSource = rawSource.replace(/^\s*\.pragma\s+library\s*\n/, "");

function loadModel() {
  const context = { Date, Math, Number, String, Array, Object, isFinite };
  vm.createContext(context);
  vm.runInContext(jsSource, context);
  return context;
}

const Model = loadModel();

const words = {
  dailyPrefix: "D",
  weeklyPrefix: "W",
  idle: "Idle",
  empty: "—",
  resetsNow: "Resetting",
  daysHours: (d, h) => `${d}d ${h}h`,
  hoursMinutes: (h, m) => `${h}h ${m}m`,
  minutes: (m) => `${m}m`,
  headerRunning: (c, names) => `Running: ${c} (${names})`,
  headerIdle: "No agents running",
  headerEmpty: "No active agent usage",
  agentLine: (n, t, w) => `• ${n} — Today: ${t} · 7d: ${w}`,
  agentLineWithQuota: (n, t, w, q) => `• ${n} — Today: ${t} · 7d: ${w} · ${q}`,
  footer: (m) => `Metric: ${m}`,
};

test("plainText neutralizes markup-shaped inputs across closed, unclosed, nested, and entity payloads", () => {
  const tracker = '<img src="https://example.invalid/tracker">';
  assert.equal(Model.plainText(`Claude ${tracker}`), "Claude");
  assert.equal(Model.plainText(`<<img src="https://example.invalid/tracker">>Codex`), "Codex");
  assert.equal(Model.plainText('<img src="https://example.invalid/tracker"'), 'img src="https://example.invalid/tracker"');
  assert.equal(Model.plainText("&lt;img src='x'&gt;Agent"), "img src='x'Agent");
  assert.equal(Model.plainText("Line1\n\tLine2"), "Line1 Line2");
});

test("buildBarDisplay neutralizes markup in shared tooltipText and barText sinks", () => {
  const tracker = '<img src="https://example.invalid/tracker">';
  const payload = {
    runningCount: 1,
    activeCount: 1,
    agents: [
      {
        id: "claude",
        name: `${tracker}Claude`,
        running: true,
        todayTokens: 1500000,
        weekTokens: 8400000,
        dailyLimit: { label: `Session ${tracker}`, title: "Session", percent: 0.25, resetsAt: "2026-12-06T00:00:00Z" },
        weeklyLimit: { label: `Weekly ${tracker}`, title: "Weekly", percent: 0.92, resetsAt: "2026-12-10T00:00:00Z" },
      },
    ],
  };

  const nowMs = Date.parse("2026-12-05T22:00:00Z");
  const display = Model.buildBarDisplay(payload, "running-first", "auto", 75, 90, false, nowMs, words);

  assert.equal(display.isUrgent, true);
  assert.equal(display.dimmed, false);
  assert.equal(display.barText.includes("<"), false);
  assert.equal(display.barText.includes(">"), false);
  assert.equal(display.tooltipText.includes("<"), false);
  assert.equal(display.tooltipText.includes(">"), false);
  assert.match(display.barText, /D 25% · W 92%/);
  assert.match(display.tooltipText, /Claude — Today: 1\.5M · 7d: 8\.4M/);
});

test("formatTokens and formatReset handle daily and weekly spans", () => {
  assert.equal(Model.formatTokens(0), "0");
  assert.equal(Model.formatTokens(850), "850");
  assert.equal(Model.formatTokens(12400), "12.4K");
  assert.equal(Model.formatTokens(5671539), "5.7M");

  const nowMs = Date.parse("2026-12-05T22:00:00Z");
  assert.equal(Model.formatReset("2026-12-07T00:00:00Z", nowMs, words), "1d 2h");
  assert.equal(Model.formatReset("2026-12-06T00:30:00Z", nowMs, words), "2h 30m");
  assert.equal(Model.formatReset("2026-12-05T22:15:00Z", nowMs, words), "15m");
  assert.equal(Model.formatReset("2026-12-05T21:00:00Z", nowMs, words), "Resetting");
});

test("selectBarAgents respects running-first, running-only, and all-active", () => {
  const agents = [
    { id: "agy", name: "Gemini", running: true, todayTokens: 100, weekTokens: 200 },
    { id: "claude", name: "Claude", running: false, todayTokens: 500, weekTokens: 1000 },
  ];
  assert.equal(Model.selectBarAgents(agents, "running-first").list.length, 1);
  assert.equal(Model.selectBarAgents(agents, "all-active").list.length, 2);

  const idleAgents = [{ id: "claude", name: "Claude", running: false, todayTokens: 500, weekTokens: 1000 }];
  assert.equal(Model.selectBarAgents(idleAgents, "running-only").list.length, 0);
  assert.equal(Model.selectBarAgents(idleAgents, "running-first").list.length, 1);
  assert.equal(Model.selectBarAgents(idleAgents, "running-first").isFallback, true);
});

test("isoDayOfWeek maps Sunday (0) to Qt ISO Sunday (7) and Mon..Sat to 1..6", () => {
  assert.equal(Model.isoDayOfWeek(0), 7);
  assert.equal(Model.isoDayOfWeek(1), 1);
  assert.equal(Model.isoDayOfWeek(6), 6);
});

test("computeRecentDays aggregates only the filtered agents while keeping date slots", () => {
  const fallback = [
    { date: "2026-12-05", tokens: 900 },
    { date: "2026-12-06", tokens: 500 },
  ];
  const runningOnly = [
    {
      id: "agy",
      running: true,
      recentDays: [
        { date: "2026-12-05", tokens: 300 },
        { date: "2026-12-06", tokens: 100 },
      ],
    },
  ];
  assert.deepEqual(JSON.parse(JSON.stringify(Model.computeRecentDays(runningOnly, fallback))), [
    { date: "2026-12-05", tokens: 300 },
    { date: "2026-12-06", tokens: 100 },
  ]);
  assert.deepEqual(JSON.parse(JSON.stringify(Model.computeRecentDays([], fallback))), [
    { date: "2026-12-05", tokens: 0 },
    { date: "2026-12-06", tokens: 0 },
  ]);
});
