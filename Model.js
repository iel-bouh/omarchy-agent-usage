.pragma library

// Strip control characters, markup tags, and HTML entities so untrusted text
// stays harmless even in Omarchy sinks whose Text.format cannot be set.
function plainText(value, maxLen) {
  var text = String(value === undefined || value === null ? "" : value)
  text = text.replace(/[\u0000-\u001f\u007f]+/g, " ")
  text = text.replace(/&(lt|gt|#\d+|#x[0-9a-f]+);/gi, "")
  var prev = ""
  while (text !== prev) {
    prev = text
    text = text.replace(/<[^<>]*>/g, "")
  }
  text = text.replace(/[<>]/g, "").replace(/\s+/g, " ").trim()
  var limit = maxLen > 0 ? maxLen : 240
  if (text.length > limit) {
    return text.slice(0, limit - 1).replace(/\s+$/, "") + "…"
  }
  return text
}

// Convert JS Date.getDay() (0=Sun..6=Sat) to Qt Locale.dayName() (1=Mon..7=Sun).
function isoDayOfWeek(jsDay) {
  var idx = Number(jsDay)
  if (!isFinite(idx) || idx < 0 || idx > 6) return 1
  return [7, 1, 2, 3, 4, 5, 6][Math.floor(idx)]
}

function formatNum(value, decimals, fmtFn) {
  var num = Number(value)
  if (!isFinite(num)) num = 0
  if (typeof fmtFn === "function") {
    return decimals !== undefined ? fmtFn(num, decimals) : fmtFn(num)
  }
  return decimals !== undefined ? num.toFixed(decimals) : String(Math.round(num))
}

function formatTokens(n, fmtFn) {
  var num = Number(n)
  if (!isFinite(num) || num <= 0) return formatNum(0, undefined, fmtFn)
  if (num >= 1e9) return formatNum(num / 1e9, 1, fmtFn) + "B"
  if (num >= 1e6) return formatNum(num / 1e6, 1, fmtFn) + "M"
  if (num >= 1e3) return formatNum(num / 1e3, num >= 100e3 ? 0 : 1, fmtFn) + "K"
  return formatNum(Math.round(num), undefined, fmtFn)
}

function clampFraction(value) {
  var num = Number(value)
  if (!isFinite(num)) return 0
  return Math.max(0, Math.min(1, num))
}

function formatPercentValue(fraction, decimals, fmtFn) {
  var pct = clampFraction(fraction) * 100
  var dec = decimals !== undefined ? decimals : (pct > 0 && pct < 10 ? 1 : 0)
  return formatNum(pct, dec, fmtFn)
}

function formatMoney(amount, currency, fmtFn) {
  var cur = plainText(currency || "USD", 8).toUpperCase()
  var sym = cur === "USD" ? "$" : (cur === "EUR" ? "€" : (cur === "GBP" ? "£" : (cur === "CNY" ? "¥" : cur + " ")))
  return sym + formatNum(Number(amount) || 0, 2, fmtFn)
}

function formatReset(isoStr, nowMs, words) {
  var raw = String(isoStr || "").trim()
  if (!raw) return ""
  var target = Date.parse(raw)
  if (!isFinite(target)) return ""
  var diffMs = target - Number(nowMs || Date.now())
  if (diffMs <= 0) return words && words.resetsNow ? words.resetsNow : "Resetting"
  var totalMin = Math.max(1, Math.ceil(diffMs / 60000))
  if (totalMin >= 1440) {
    var days = Math.floor(totalMin / 1440)
    var hours = Math.floor((totalMin % 1440) / 60)
    return words && words.daysHours ? words.daysHours(days, hours) : (days + "d " + hours + "h")
  }
  if (totalMin >= 60) {
    var h = Math.floor(totalMin / 60)
    var m = totalMin % 60
    return words && words.hoursMinutes ? words.hoursMinutes(h, m) : (h + "h " + m + "m")
  }
  return words && words.minutes ? words.minutes(totalMin) : (totalMin + "m")
}

function friendlyModelName(id) {
  var clean = plainText(id, 64)
  if (!clean) return "Unknown"
  var name = clean.replace(/^claude-/, "").replace(/-\d{8}$/, "")
  var parts = name.split("-")
  var words = []
  var version = []
  for (var i = 0; i < parts.length; i++) {
    var part = parts[i]
    if (!part) continue
    if (/^\d/.test(part)) {
      version.push(part)
      continue
    }
    if (version.length > 0) {
      words.push(version.join("."))
      version = []
    }
    var lower = part.toLowerCase()
    if (lower === "gpt") words.push("GPT")
    else if (lower === "deepseek") words.push("DeepSeek")
    else if (lower === "xhigh") words.push("XHigh")
    else words.push(part.charAt(0).toUpperCase() + part.slice(1))
  }
  if (version.length > 0) words.push(version.join("."))
  return words.length > 0 ? words.join(" ") : clean
}

function normalizeScope(value) {
  var v = String(value || "").trim().toLowerCase()
  if (v === "running-only" || v === "all-active") return v
  return "running-first"
}

function normalizeMetric(value) {
  var v = String(value || "").trim().toLowerCase()
  if (v === "tokens" || v === "quota") return v
  return "auto"
}

function nextMetric(current) {
  var cur = normalizeMetric(current)
  if (cur === "auto") return "tokens"
  if (cur === "tokens") return "quota"
  return "auto"
}

function selectBarAgents(agents, scope) {
  var list = Array.isArray(agents) ? agents : []
  var running = []
  for (var i = 0; i < list.length; i++) {
    if (list[i] && list[i].running) running.push(list[i])
  }
  var normalized = normalizeScope(scope)
  if (normalized === "running-only") {
    return { list: running, showingRunning: running.length > 0, isFallback: false }
  }
  if (normalized === "all-active") {
    return { list: list, showingRunning: running.length > 0, isFallback: false }
  }
  if (running.length > 0) {
    return { list: running, showingRunning: true, isFallback: false }
  }
  return { list: list, showingRunning: false, isFallback: list.length > 0 }
}

function computeScopeMetrics(list) {
  var todayTokens = 0
  var weekTokens = 0
  var todayPrompts = 0
  var todaySessions = 0
  var maxDailyPercent = null
  var maxWeeklyPercent = null
  var dailyResetAt = ""
  var weeklyResetAt = ""
  var dailyTitle = ""
  var weeklyTitle = ""

  for (var i = 0; i < list.length; i++) {
    var a = list[i]
    if (!a) continue
    todayTokens += Number(a.todayTokens || 0)
    weekTokens += Number(a.weekTokens || 0)
    todayPrompts += Number(a.todayPrompts || 0)
    todaySessions += Number(a.todaySessions || 0)
    if (a.dailyLimit && typeof a.dailyLimit.percent === "number") {
      var dp = clampFraction(a.dailyLimit.percent)
      if (maxDailyPercent === null || dp > maxDailyPercent) {
        maxDailyPercent = dp
        dailyResetAt = String(a.dailyLimit.resetsAt || "")
        dailyTitle = plainText(a.dailyLimit.title || a.dailyLimit.label || "", 24)
      }
    }
    if (a.weeklyLimit && typeof a.weeklyLimit.percent === "number") {
      var wp = clampFraction(a.weeklyLimit.percent)
      if (maxWeeklyPercent === null || wp > maxWeeklyPercent) {
        maxWeeklyPercent = wp
        weeklyResetAt = String(a.weeklyLimit.resetsAt || "")
        weeklyTitle = plainText(a.weeklyLimit.title || a.weeklyLimit.label || "", 24)
      }
    }
  }

  return {
    todayTokens: todayTokens,
    weekTokens: weekTokens,
    todayPrompts: todayPrompts,
    todaySessions: todaySessions,
    maxDailyPercent: maxDailyPercent,
    maxWeeklyPercent: maxWeeklyPercent,
    dailyResetAt: dailyResetAt,
    weeklyResetAt: weeklyResetAt,
    dailyTitle: dailyTitle,
    weeklyTitle: weeklyTitle
  }
}

// Aggregate 7-day token totals for the active filter slice while preserving
// the canonical date axis even when the filtered agent list is empty.
function computeRecentDays(agents, fallbackDays) {
  var dates = []
  var sums = {}
  var seed = Array.isArray(fallbackDays) ? fallbackDays : []
  for (var s = 0; s < seed.length; s++) {
    var sd = seed[s] && seed[s].date ? String(seed[s].date) : ""
    if (sd && sums[sd] === undefined) {
      dates.push(sd)
      sums[sd] = 0
    }
  }
  var list = Array.isArray(agents) ? agents : []
  for (var i = 0; i < list.length; i++) {
    var ag = list[i]
    var days = ag && Array.isArray(ag.recentDays) ? ag.recentDays : []
    for (var j = 0; j < days.length; j++) {
      var d = days[j] && days[j].date ? String(days[j].date) : ""
      if (!d) continue
      if (sums[d] === undefined) {
        dates.push(d)
        sums[d] = 0
      }
      sums[d] += Number(days[j].tokens || 0)
    }
  }
  dates.sort()
  if (dates.length > 7) dates = dates.slice(dates.length - 7)
  var out = []
  for (var k = 0; k < dates.length; k++) {
    out.push({ date: dates[k], tokens: sums[dates[k]] || 0 })
  }
  return out
}

function buildBarDisplay(payload, scope, metric, warnPct, urgentPct, vertical, nowMs, words, fmtFn) {
  var data = payload && typeof payload === "object" ? payload : ({})
  var allAgents = Array.isArray(data.agents) ? data.agents : []
  var selection = selectBarAgents(allAgents, scope)
  var list = selection.list
  var metrics = computeScopeMetrics(list)
  var mode = normalizeMetric(metric)
  var glyph = selection.showingRunning ? "\u{f16a3}" : "\u{f06a9}"
  var emptyStr = words && words.empty ? words.empty : "—"
  var dailyPrefix = words && words.dailyPrefix ? words.dailyPrefix : "D"
  var weeklyPrefix = words && words.weeklyPrefix ? words.weeklyPrefix : "W"

  var dailyStr = emptyStr
  var weeklyStr = emptyStr
  var hasData = list.length > 0

  if (hasData) {
    if (mode === "quota") {
      dailyStr = metrics.maxDailyPercent !== null ? formatPercentValue(metrics.maxDailyPercent, 0, fmtFn) + "%" : emptyStr
      weeklyStr = metrics.maxWeeklyPercent !== null ? formatPercentValue(metrics.maxWeeklyPercent, 0, fmtFn) + "%" : emptyStr
    } else if (mode === "tokens") {
      dailyStr = formatTokens(metrics.todayTokens, fmtFn)
      weeklyStr = formatTokens(metrics.weekTokens, fmtFn)
    } else {
      dailyStr = metrics.maxDailyPercent !== null
        ? formatPercentValue(metrics.maxDailyPercent, 0, fmtFn) + "%"
        : formatTokens(metrics.todayTokens, fmtFn)
      weeklyStr = metrics.maxWeeklyPercent !== null
        ? formatPercentValue(metrics.maxWeeklyPercent, 0, fmtFn) + "%"
        : formatTokens(metrics.weekTokens, fmtFn)
    }
  }

  var runningCount = Number(data.runningCount || 0)
  var barText
  if (!hasData && normalizeScope(scope) === "running-only") {
    var idleWord = words && words.idle ? words.idle : "Idle"
    barText = vertical ? (glyph + "\n" + idleWord) : (glyph + " " + idleWord)
  } else if (!hasData) {
    barText = vertical ? (glyph + "\n" + emptyStr) : (glyph + " " + emptyStr)
  } else if (vertical) {
    barText = glyph + "\n" + dailyPrefix + " " + dailyStr + "\n" + weeklyPrefix + " " + weeklyStr
  } else {
    var prefix = selection.showingRunning && runningCount > 1
      ? formatNum(runningCount, undefined, fmtFn) + " · "
      : ""
    barText = glyph + " " + prefix + dailyPrefix + " " + dailyStr + " · " + weeklyPrefix + " " + weeklyStr
  }

  var peakPct = Math.max(
    metrics.maxDailyPercent !== null ? metrics.maxDailyPercent * 100 : 0,
    metrics.maxWeeklyPercent !== null ? metrics.maxWeeklyPercent * 100 : 0
  )
  var isUrgent = peakPct >= Number(urgentPct || 90)
  var isWarning = !isUrgent && peakPct >= Number(warnPct || 75)

  var lines = []
  if (selection.showingRunning) {
    var names = []
    for (var j = 0; j < Math.min(3, list.length); j++) {
      names.push(plainText(list[j].name || list[j].id, 32))
    }
    if (list.length > 3) names.push("+" + (list.length - 3))
    lines.push(words && words.headerRunning
      ? words.headerRunning(runningCount, names.join(", "))
      : ("Running: " + runningCount + " (" + names.join(", ") + ")"))
  } else if (hasData) {
    lines.push(words && words.headerIdle ? words.headerIdle : "No agents running · Showing active usage")
  } else {
    lines.push(words && words.headerEmpty ? words.headerEmpty : "No active agent usage")
  }

  var previewCount = Math.min(4, list.length)
  for (var k = 0; k < previewCount; k++) {
    var ag = list[k]
    var aName = plainText(ag.name || ag.id, 32)
    var tTok = formatTokens(ag.todayTokens || 0, fmtFn)
    var wTok = formatTokens(ag.weekTokens || 0, fmtFn)
    var quotaParts = []
    if (ag.dailyLimit && typeof ag.dailyLimit.percent === "number") {
      quotaParts.push(dailyPrefix + " " + formatPercentValue(ag.dailyLimit.percent, undefined, fmtFn) + "%")
    }
    if (ag.weeklyLimit && typeof ag.weeklyLimit.percent === "number") {
      var wStr = weeklyPrefix + " " + formatPercentValue(ag.weeklyLimit.percent, undefined, fmtFn) + "%"
      var rst = formatReset(ag.weeklyLimit.resetsAt, nowMs, words)
      if (rst) wStr += " (" + rst + ")"
      quotaParts.push(wStr)
    }
    if (quotaParts.length > 0) {
      lines.push(words && words.agentLineWithQuota
        ? words.agentLineWithQuota(aName, tTok, wTok, quotaParts.join(" · "))
        : ("• " + aName + " — Today: " + tTok + " · 7d: " + wTok + " · " + quotaParts.join(" · ")))
    } else {
      lines.push(words && words.agentLine
        ? words.agentLine(aName, tTok, wTok)
        : ("• " + aName + " — Today: " + tTok + " · 7d: " + wTok))
    }
  }

  if (words && words.footer) {
    lines.push(words.footer(mode))
  }

  return {
    hasData: hasData,
    showingRunning: selection.showingRunning,
    dimmed: !selection.showingRunning,
    isUrgent: isUrgent,
    isWarning: isWarning,
    barText: plainText(barText, 80),
    metrics: metrics,
    tooltipText: buildTooltipSafe(lines)
  }
}

function buildTooltipSafe(lines) {
  var safe = []
  for (var i = 0; i < lines.length; i++) {
    var item = plainText(lines[i], 160)
    if (item) safe.push(item)
  }
  return safe.join("\n")
}
