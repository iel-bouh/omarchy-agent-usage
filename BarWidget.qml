import QtQuick
import Quickshell.Io
import qs.Commons as Commons
import qs.Ui as Ui
import "Model.js" as Model

// Bar widget + lazy keyboard-driven panel showing daily and weekly usage
// (tokens, sessions, and quota windows) for running and active coding agents.
Ui.BarWidget {
  id: root
  moduleName: "io.github.iel-bouh.agent-usage"

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  // ---------------------------------------------------------------- settings

  function boundedInt(name, fallback, lo, hi) {
    var n = Math.floor(Number(setting(name, fallback)))
    return isFinite(n) ? Math.max(lo, Math.min(hi, n)) : fallback
  }

  function flag(name, fallback) {
    var v = setting(name, fallback)
    if (typeof v === "string") return !/^(false|0|no|off)$/i.test(v.trim())
    return !!v
  }

  readonly property string barScopeSetting: Model.normalizeScope(setting("barScope", "running-first"))
  readonly property string barMetricSetting: Model.normalizeMetric(setting("barMetric", "auto"))
  readonly property int refreshIntervalSec: boundedInt("refreshIntervalSec", 30, 10, 300)
  readonly property int warnPercent: boundedInt("warnPercent", 75, 50, 95)
  readonly property int urgentPercent: Math.max(warnPercent, boundedInt("urgentPercent", 90, 60, 100))
  readonly property bool includeT3Data: flag("includeT3Data", true)

  // Overrideable preview properties for `omarchy agent look plugin --set ...`.
  property string previewBarText: ""
  property bool previewRunning: false
  property bool previewUrgent: false

  // ---------------------------------------------------------------- state

  readonly property string collectorPath: Qt.resolvedUrl("bin/collect-usage.py").toString().replace(/^file:\/\//, "")
  readonly property int maxCollectorOutputBytes: 512 * 1024

  property var usageData: ({
    schemaVersion: 1,
    collectedAtMs: 0,
    todayDate: "",
    runningCount: 0,
    activeCount: 0,
    totals: { todayTokens: 0, weekTokens: 0, todayPrompts: 0, todaySessions: 0, recentDays: [] },
    agents: []
  })
  property double nowMs: Date.now()
  property bool refreshing: false
  property bool popupOpen: false
  property string panelFilter: "running"
  property int selectedAgentIndex: -1
  property var expandedAgents: ({})

  readonly property bool sessionLocked: !!root.bar && root.bar.sessionLocked === true
  readonly property bool barActive: root.visible && !root.underFullscreen && (!root.bar || (!root.bar.barHidden && !root.sessionLocked))

  readonly property bool opened: popupOpen
  readonly property bool popoutSwitchClosing: panel.popoutSwitchClosing === true

  function open() {
    if (root.sessionLocked) return
    popupOpen = true
  }

  function close() {
    popupOpen = false
  }

  function toggle() {
    if (popupOpen) close()
    else open()
  }

  function closeForPopoutSwitch() {
    panel.closeForPopoutSwitch()
  }

  onSessionLockedChanged: {
    if (sessionLocked && popupOpen) popupOpen = false
  }

  onBarActiveChanged: {
    if (barActive) refreshUsage(false)
  }

  onPopupOpenChanged: {
    nowMs = Date.now()
    if (popupOpen) {
      panelFilter = Number(usageData.runningCount || 0) > 0 ? "running" : "all"
      selectedAgentIndex = -1
      refreshUsage(false)
    }
  }

  function cycleBarMetric() {
    var next = Model.nextMetric(barMetricSetting)
    var entry = { id: root.moduleName }
    for (var key in root.settings) {
      if (key !== "id") entry[key] = root.settings[key]
    }
    entry.barMetric = next
    root.settings = entry
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function") {
      root.bar.shell.updateEntryInline(root.moduleName, entry)
    }
  }

  function refreshUsage(triggerUpstream) {
    nowMs = Date.now()
    if (!collectorProc.running) {
      refreshing = true
      collectorProc.command = root.includeT3Data
        ? ["python3", "-I", "-B", root.collectorPath]
        : ["python3", "-I", "-B", root.collectorPath, "--no-t3"]
      collectorProc.running = true
    }
    if (triggerUpstream && !upstreamRefreshProc.running) {
      upstreamRefreshProc.running = true
    }
  }

  function refresh() {
    refreshUsage(true)
  }

  // ---------------------------------------------------------------- collector

  Process {
    id: collectorProc
    running: false
    command: ["python3", "-I", "-B", root.collectorPath]

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyCollectorOutput(text)
    }

    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (text && text.trim() !== "") console.warn("agent-usage", text.trim())
      }
    }

    onExited: root.refreshing = false
  }

  // Only invoked when the user explicitly requests a fresh upstream quota pull.
  Process {
    id: upstreamRefreshProc
    running: false
    command: ["omarchy-agent-usage-update", "--limits-only"]
    onExited: root.refreshUsage(false)
  }

  function applyCollectorOutput(raw) {
    var trimmed = String(raw || "").trim()
    if (!trimmed || trimmed.length > root.maxCollectorOutputBytes) return
    try {
      var parsed = JSON.parse(trimmed)
      if (parsed && typeof parsed === "object" && parsed.schemaVersion === 1 && Array.isArray(parsed.agents)) {
        if (parsed.agents.length > 32) parsed.agents = parsed.agents.slice(0, 32)
        usageData = parsed
        nowMs = Date.now()
      }
    } catch (e) {
      console.warn("agent-usage", "Failed to parse collector output", e)
    }
  }

  Timer {
    id: pollTimer
    interval: (root.popupOpen ? Math.min(10, root.refreshIntervalSec) : root.refreshIntervalSec) * 1000
    running: root.popupOpen || root.barActive
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refreshUsage(false)
  }

  // ---------------------------------------------------------------- formatting

  readonly property var words: {
    var _lang = strings.language
    return {
      dailyPrefix: strings.t("bar.dailyPrefix"),
      weeklyPrefix: strings.t("bar.weeklyPrefix"),
      idle: strings.t("bar.idle"),
      empty: strings.t("bar.empty"),
      resetsNow: strings.t("summary.resetsNow"),
      daysHours: function(d, h) {
        return strings.t("time.daysHours").arg(Commons.I18n.formatNumber(d)).arg(Commons.I18n.formatNumber(h))
      },
      hoursMinutes: function(h, m) {
        return strings.t("time.hoursMinutes").arg(Commons.I18n.formatNumber(h)).arg(Commons.I18n.formatNumber(m))
      },
      minutes: function(m) {
        return strings.t("time.minutes").arg(Commons.I18n.formatNumber(m))
      },
      headerRunning: function(count, names) {
        return strings.tn("tooltip.headerRunning", count).arg(Commons.I18n.formatNumber(count)).arg(names)
      },
      headerIdle: strings.t("tooltip.headerIdle"),
      headerEmpty: strings.t("tooltip.headerEmpty"),
      agentLine: function(name, tTok, wTok) {
        return strings.t("tooltip.agentLine").arg(name).arg(tTok).arg(wTok)
      },
      agentLineWithQuota: function(name, tTok, wTok, quota) {
        return strings.t("tooltip.agentLineWithQuota").arg(name).arg(tTok).arg(wTok).arg(quota)
      },
      footer: function(mode) {
        return strings.t("tooltip.footer").arg(strings.t("bar.metric." + mode))
      }
    }
  }

  readonly property var barDisplay: Model.buildBarDisplay(
    usageData,
    barScopeSetting,
    barMetricSetting,
    warnPercent,
    urgentPercent,
    vertical,
    nowMs,
    words,
    Commons.I18n.formatNumber
  )

  readonly property color barForeground: bar ? bar.barForeground : Commons.Color.foreground
  readonly property color panelFg: bar ? bar.foreground : Commons.Color.foreground
  // Alpha-based dimming adapts cleanly across both dark and light Omarchy themes.
  readonly property color panelDim: Qt.rgba(panelFg.r, panelFg.g, panelFg.b, 0.68)
  readonly property color accentColor: Commons.Color.accent
  readonly property color warningColor: Commons.Color.warning
  readonly property color urgentColor: bar ? bar.urgent : Commons.Color.urgent
  readonly property string fontFamily: bar ? bar.fontFamily : Commons.Style.font.family

  // ---------------------------------------------------------------- ipc

  IpcHandler {
    target: "io.github.iel-bouh.agent-usage"
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { root.refreshUsage(true); return "ok" }
    function cycleMetric(): string { root.cycleBarMetric(); return root.barMetricSetting }
  }

  // ---------------------------------------------------------------- bar face

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Ui.WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.previewBarText !== "" ? Model.plainText(root.previewBarText, 80) : root.barDisplay.barText
    fontSize: Commons.Style.font.caption
    horizontalMargin: 7
    active: root.previewBarText !== "" ? root.previewUrgent : root.barDisplay.isUrgent
    dimmed: root.previewBarText !== "" ? !root.previewRunning : root.barDisplay.dimmed
    foreground: (!root.barDisplay.isUrgent && root.barDisplay.isWarning) ? root.warningColor : root.barForeground
    tooltipText: root.popupOpen ? "" : root.barDisplay.tooltipText

    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) root.cycleBarMetric()
      else if (mouseButton === Qt.MiddleButton) root.refreshUsage(true)
      else root.toggle()
    }
  }

  // ---------------------------------------------------------------- panel helpers

  function agentListForFilter(filterName) {
    var all = Array.isArray(usageData.agents) ? usageData.agents : []
    if (filterName === "running") {
      return all.filter(function(a) { return a && a.running })
    }
    return all
  }

  function barColorForPercent(frac) {
    var pct = Model.clampFraction(frac) * 100
    if (pct >= urgentPercent) return urgentColor
    if (pct >= warnPercent) return warningColor
    return accentColor
  }

  function updatedAgoText() {
    var ts = Number(usageData.collectedAtMs || 0)
    if (!ts) return strings.t("meta.justNow")
    var mins = Math.floor(Math.max(0, nowMs - ts) / 60000)
    if (mins < 1) return strings.t("meta.justNow")
    return strings.tn("meta.minutesAgo", mins).arg(Commons.I18n.formatNumber(mins))
  }

  function toggleExpanded(agentId) {
    var next = Object.assign({}, expandedAgents)
    next[agentId] = !next[agentId]
    expandedAgents = next
  }

  function hasAgentDetails(ag) {
    if (!ag) return false
    if (Array.isArray(ag.models) && ag.models.length > 0) return true
    if (Array.isArray(ag.otherLimits) && ag.otherLimits.length > 0) return true
    if (Array.isArray(ag.accounts) && ag.accounts.length > 1) return true
    var split = ag.tokenSplit
    return !!split && (Number(split.input || 0) + Number(split.output || 0) + Number(split.cache || 0) > 0)
  }

  // ---------------------------------------------------------------- panel

  Ui.KeyboardPanel {
    id: panel
    anchorItem: button
    bar: root.bar
    owner: root
    open: root.popupOpen
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Commons.Style.space(420))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Commons.Style.space(620))

    content: Ui.PanelKeyCatcher {
      id: keyCatcher
      implicitHeight: panelColumn.implicitHeight
      anchors.fill: parent

      property int hoveredChartIndex: -1

      Ui.PointerMoveGate {
        id: scrollGate
        referenceItem: keyCatcher
      }

      readonly property var shownAgents: root.agentListForFilter(root.panelFilter)
      readonly property var summaryMetrics: Model.computeScopeMetrics(shownAgents)
      readonly property var filteredRecentDays: Model.computeRecentDays(
        shownAgents,
        root.usageData.totals ? root.usageData.totals.recentDays : []
      )
      readonly property var chartDays: {
        var _lang = Commons.I18n.formatLocale
        var days = filteredRecentDays
        var maxTok = 1
        for (var i = 0; i < days.length; i++) {
          var t = Number(days[i].tokens || 0)
          if (t > maxTok) maxTok = t
        }
        var out = []
        var loc = Qt.locale(_lang)
        for (var j = 0; j < days.length; j++) {
          var d = days[j]
          var dt = new Date(String(d.date || "") + "T12:00:00")
          var label = isNaN(dt.getTime())
            ? String(d.date || "").slice(-2)
            : loc.dayName(Model.isoDayOfWeek(dt.getDay()), Locale.ShortFormat)
          var fullDate = isNaN(dt.getTime()) ? String(d.date || "") : dt.toLocaleDateString(loc, "d MMM")
          var tok = Number(d.tokens || 0)
          out.push({
            date: String(d.date || ""),
            label: Model.plainText(label, 8),
            fullDate: Model.plainText(fullDate, 24),
            tokens: tok,
            ratio: tok > 0 ? Math.max(0.08, tok / maxTok) : 0,
            isToday: j === days.length - 1
          })
        }
        return out
      }

      onCloseRequested: root.close()
      onTabRequested: function(dir) {
        if (root.bar && typeof root.bar.switchPanelFrom === "function") {
          root.bar.switchPanelFrom(root, dir)
        }
      }
      onTextKey: function(t) {
        var low = String(t || "").toLowerCase()
        if (low === "r") root.refreshUsage(true)
        else if (low === "f") {
          root.panelFilter = root.panelFilter === "running" ? "all" : "running"
          root.selectedAgentIndex = -1
          scrollGate.reset()
        } else if (low === "m") {
          root.cycleBarMetric()
        }
      }
      onMoveRequested: function(dx, dy) {
        if (dx !== 0 && dy === 0) {
          root.panelFilter = dx > 0 ? "all" : "running"
          root.selectedAgentIndex = -1
          scrollGate.reset()
          return
        }
        if (shownAgents.length === 0) {
          root.selectedAgentIndex = -1
          return
        }
        scrollGate.reset()
        if (root.selectedAgentIndex < 0) {
          root.selectedAgentIndex = dy > 0 ? 0 : shownAgents.length - 1
        } else {
          root.selectedAgentIndex = Math.max(0, Math.min(shownAgents.length - 1, root.selectedAgentIndex + dy))
        }
      }
      onActivateRequested: {
        if (root.selectedAgentIndex >= 0 && root.selectedAgentIndex < shownAgents.length) {
          var ag = shownAgents[root.selectedAgentIndex]
          if (root.hasAgentDetails(ag)) root.toggleExpanded(ag.id)
        } else {
          root.refreshUsage(true)
        }
      }

      Column {
        id: panelColumn
        width: parent.width
        spacing: Commons.Style.space(10)

        // Hero header
        Ui.PanelHero {
          id: hero
          width: parent.width
          foreground: root.panelFg
          fontFamily: root.fontFamily
          title: strings.t("title")
          meta: {
            var rCount = Number(root.usageData.runningCount || 0)
            var ago = root.updatedAgoText()
            return rCount > 0
              ? strings.tn("meta.runningAndUpdated", rCount).arg(Commons.I18n.formatNumber(rCount)).arg(ago)
              : strings.t("meta.idleAndUpdated").arg(ago)
          }
          iconComponent: Component {
            Text {
              textFormat: Text.PlainText
              text: Number(root.usageData.runningCount || 0) > 0 ? "\u{f16a3}" : "\u{f06a9}"
              color: Number(root.usageData.runningCount || 0) > 0 ? root.accentColor : root.panelFg
              font.family: root.fontFamily
              font.pixelSize: Commons.Style.font.display
            }
          }
          trailingControl: Component {
            Row {
              spacing: Commons.Style.space(5)

              // Metric mode chip (click or press M to cycle Auto / Tokens / Quota)
              Ui.BorderSurface {
                implicitWidth: metricChipRow.implicitWidth + Commons.Style.space(12)
                implicitHeight: Math.max(Commons.Style.space(22), metricChipRow.implicitHeight + Commons.Style.space(6))
                anchors.verticalCenter: parent.verticalCenter
                radius: Commons.Style.cornerRadius
                color: metricChipMouse.containsMouse
                  ? Commons.Style.hoverFillFor(root.panelFg, root.accentColor)
                  : Commons.Style.normalFillFor(root.panelFg, root.accentColor)
                borderSpec: metricChipMouse.containsMouse
                  ? Commons.Border.controlSpec("hover-cursor", root.panelFg, root.accentColor)
                  : Commons.Border.controlSpec("normal", root.panelFg, root.accentColor)

                Row {
                  id: metricChipRow
                  anchors.centerIn: parent
                  spacing: Commons.Style.space(4)

                  Text {
                    textFormat: Text.PlainText
                    text: "\u{f0128}"
                    color: root.panelDim
                    font.family: root.fontFamily
                    font.pixelSize: Commons.Style.font.caption
                    anchors.verticalCenter: parent.verticalCenter
                  }

                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("bar.metric." + root.barMetricSetting)
                    color: root.panelFg
                    font.family: root.fontFamily
                    font.pixelSize: Commons.Style.font.caption
                    font.bold: true
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }

                MouseArea {
                  id: metricChipMouse
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.cycleBarMetric()
                }

                Ui.PanelToolTip {
                  visible: metricChipMouse.containsMouse
                  text: Model.plainText(strings.t("action.cycleMetric").arg(strings.t("bar.metric." + root.barMetricSetting)), 96)
                  fontFamily: root.fontFamily
                }
              }

              Ui.PanelActionButton {
                anchors.verticalCenter: parent.verticalCenter
                iconText: "\u{f0450}"
                foreground: root.panelFg
                fontFamily: root.fontFamily
                tooltipText: strings.t("action.refresh")
                bordered: true
                enabled: !root.refreshing
                onClicked: root.refreshUsage(true)
              }
            }
          }
        }

        // Daily & Weekly summary cards
        Row {
          width: parent.width
          spacing: Commons.Style.space(8)

          // Daily summary card
          Ui.BorderSurface {
            width: Math.floor((parent.width - Commons.Style.space(8)) / 2)
            implicitHeight: dailyCardCol.implicitHeight + Commons.Style.space(16)
            radius: Commons.Style.cornerRadius
            color: Commons.Style.normalFillFor(root.panelFg, root.accentColor)
            borderSpec: Commons.Border.controlSpec("normal", root.panelFg, root.accentColor)

            Column {
              id: dailyCardCol
              anchors.top: parent.top
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.margins: Commons.Style.space(8)
              spacing: Commons.Style.space(4)

              Row {
                width: parent.width

                Text {
                  textFormat: Text.PlainText
                  text: strings.t("summary.daily")
                  color: root.panelDim
                  font.family: root.fontFamily
                  font.pixelSize: Commons.Style.font.caption
                  font.bold: true
                  elide: Text.ElideRight
                  width: parent.width - dailyPctBadge.implicitWidth
                }

                Text {
                  id: dailyPctBadge
                  visible: keyCatcher.summaryMetrics.maxDailyPercent !== null
                  textFormat: Text.PlainText
                  text: keyCatcher.summaryMetrics.maxDailyPercent !== null
                    ? strings.t("summary.quotaShort").arg(Model.formatPercentValue(keyCatcher.summaryMetrics.maxDailyPercent, undefined, Commons.I18n.formatNumber))
                    : ""
                  color: keyCatcher.summaryMetrics.maxDailyPercent !== null
                    ? root.barColorForPercent(keyCatcher.summaryMetrics.maxDailyPercent)
                    : root.panelDim
                  font.family: root.fontFamily
                  font.pixelSize: Commons.Style.font.caption
                  font.bold: true
                }
              }

              Text {
                textFormat: Text.PlainText
                text: strings.t("summary.tokens").arg(Model.formatTokens(keyCatcher.summaryMetrics.todayTokens, Commons.I18n.formatNumber))
                color: root.panelFg
                font.family: root.fontFamily
                font.pixelSize: Commons.Style.font.subtitle
                font.bold: true
                elide: Text.ElideRight
                width: parent.width
              }

              Rectangle {
                visible: keyCatcher.summaryMetrics.maxDailyPercent !== null
                width: parent.width
                height: Commons.Style.space(3)
                radius: height / 2
                color: Qt.rgba(root.panelFg.r, root.panelFg.g, root.panelFg.b, 0.12)

                Rectangle {
                  readonly property real frac: keyCatcher.summaryMetrics.maxDailyPercent !== null
                    ? Model.clampFraction(keyCatcher.summaryMetrics.maxDailyPercent)
                    : 0
                  width: frac > 0 ? Math.max(parent.height, Math.round(parent.width * frac)) : 0
                  height: parent.height
                  radius: parent.radius
                  color: root.barColorForPercent(frac)

                  Behavior on width {
                    NumberAnimation {
                      duration: Commons.Style.duration(180)
                      easing.type: Easing.Bezier
                      easing.bezierCurve: Commons.Style.easeOut
                    }
                  }
                }
              }

              Text {
                textFormat: Text.PlainText
                text: {
                  var m = keyCatcher.summaryMetrics
                  var parts = []
                  if (m.todaySessions > 0) {
                    parts.push(strings.tn("summary.sessionsCount", m.todaySessions).arg(Commons.I18n.formatNumber(m.todaySessions)))
                  }
                  if (m.todayPrompts > 0) {
                    parts.push(strings.tn("summary.promptsCount", m.todayPrompts).arg(Commons.I18n.formatNumber(m.todayPrompts)))
                  }
                  var rst = m.dailyResetAt ? Model.formatReset(m.dailyResetAt, root.nowMs, root.words) : ""
                  if (rst) parts.push(strings.t("summary.resetsIn").arg(rst))
                  return parts.length > 0 ? parts.join(" · ") : strings.t("summary.noQuota")
                }
                color: root.panelDim
                font.family: root.fontFamily
                font.pixelSize: Commons.Style.font.caption
                elide: Text.ElideRight
                width: parent.width
              }
            }
          }

          // Weekly summary card
          Ui.BorderSurface {
            width: parent.width - Math.floor((parent.width - Commons.Style.space(8)) / 2) - Commons.Style.space(8)
            implicitHeight: weeklyCardCol.implicitHeight + Commons.Style.space(16)
            radius: Commons.Style.cornerRadius
            color: Commons.Style.normalFillFor(root.panelFg, root.accentColor)
            borderSpec: Commons.Border.controlSpec("normal", root.panelFg, root.accentColor)

            Column {
              id: weeklyCardCol
              anchors.top: parent.top
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.margins: Commons.Style.space(8)
              spacing: Commons.Style.space(4)

              Row {
                width: parent.width

                Text {
                  textFormat: Text.PlainText
                  text: strings.t("summary.weekly")
                  color: root.panelDim
                  font.family: root.fontFamily
                  font.pixelSize: Commons.Style.font.caption
                  font.bold: true
                  elide: Text.ElideRight
                  width: parent.width - weeklyPctBadge.implicitWidth
                }

                Text {
                  id: weeklyPctBadge
                  visible: keyCatcher.summaryMetrics.maxWeeklyPercent !== null
                  textFormat: Text.PlainText
                  text: keyCatcher.summaryMetrics.maxWeeklyPercent !== null
                    ? strings.t("summary.quotaShort").arg(Model.formatPercentValue(keyCatcher.summaryMetrics.maxWeeklyPercent, undefined, Commons.I18n.formatNumber))
                    : ""
                  color: keyCatcher.summaryMetrics.maxWeeklyPercent !== null
                    ? root.barColorForPercent(keyCatcher.summaryMetrics.maxWeeklyPercent)
                    : root.panelDim
                  font.family: root.fontFamily
                  font.pixelSize: Commons.Style.font.caption
                  font.bold: true
                }
              }

              Text {
                textFormat: Text.PlainText
                text: strings.t("summary.tokens").arg(Model.formatTokens(keyCatcher.summaryMetrics.weekTokens, Commons.I18n.formatNumber))
                color: root.panelFg
                font.family: root.fontFamily
                font.pixelSize: Commons.Style.font.subtitle
                font.bold: true
                elide: Text.ElideRight
                width: parent.width
              }

              Rectangle {
                visible: keyCatcher.summaryMetrics.maxWeeklyPercent !== null
                width: parent.width
                height: Commons.Style.space(3)
                radius: height / 2
                color: Qt.rgba(root.panelFg.r, root.panelFg.g, root.panelFg.b, 0.12)

                Rectangle {
                  readonly property real frac: keyCatcher.summaryMetrics.maxWeeklyPercent !== null
                    ? Model.clampFraction(keyCatcher.summaryMetrics.maxWeeklyPercent)
                    : 0
                  width: frac > 0 ? Math.max(parent.height, Math.round(parent.width * frac)) : 0
                  height: parent.height
                  radius: parent.radius
                  color: root.barColorForPercent(frac)

                  Behavior on width {
                    NumberAnimation {
                      duration: Commons.Style.duration(180)
                      easing.type: Easing.Bezier
                      easing.bezierCurve: Commons.Style.easeOut
                    }
                  }
                }
              }

              Text {
                textFormat: Text.PlainText
                text: {
                  var m = keyCatcher.summaryMetrics
                  var rst = m.weeklyResetAt ? Model.formatReset(m.weeklyResetAt, root.nowMs, root.words) : ""
                  return rst ? strings.t("summary.resetsIn").arg(rst) : strings.t("summary.noQuota")
                }
                color: root.panelDim
                font.family: root.fontFamily
                font.pixelSize: Commons.Style.font.caption
                elide: Text.ElideRight
                width: parent.width
              }
            }
          }
        }

        // 7-day token activity bar chart (follows the active filter)
        Ui.BorderSurface {
          visible: keyCatcher.chartDays.length > 0
          width: parent.width
          implicitHeight: chartCol.implicitHeight + Commons.Style.space(14)
          radius: Commons.Style.cornerRadius
          color: Commons.Style.normalFillFor(root.panelFg, root.accentColor)
          borderSpec: Commons.Border.controlSpec("normal", root.panelFg, root.accentColor)

          Column {
            id: chartCol
            anchors.top: parent.top
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.margins: Commons.Style.space(7)
            spacing: Commons.Style.space(6)

            Row {
              width: parent.width

              Text {
                textFormat: Text.PlainText
                text: strings.t("chart.title")
                color: root.panelDim
                font.family: root.fontFamily
                font.pixelSize: Commons.Style.font.caption
                font.bold: true
                width: parent.width - weekSumText.implicitWidth
                elide: Text.ElideRight
              }

              Text {
                id: weekSumText
                textFormat: Text.PlainText
                readonly property var hoveredDay: keyCatcher.hoveredChartIndex >= 0 && keyCatcher.hoveredChartIndex < keyCatcher.chartDays.length
                  ? keyCatcher.chartDays[keyCatcher.hoveredChartIndex]
                  : null
                text: hoveredDay
                  ? strings.t("chart.dayTooltip")
                      .arg(hoveredDay.fullDate)
                      .arg(Model.formatTokens(hoveredDay.tokens, Commons.I18n.formatNumber))
                  : strings.t("summary.tokens").arg(Model.formatTokens(keyCatcher.summaryMetrics.weekTokens, Commons.I18n.formatNumber))
                color: hoveredDay ? root.accentColor : root.panelFg
                font.family: root.fontFamily
                font.pixelSize: Commons.Style.font.caption
                font.bold: true
              }
            }

            Row {
              id: barsRow
              width: parent.width
              height: Commons.Style.space(48)
              spacing: Commons.Style.space(4)

              Repeater {
                model: keyCatcher.chartDays

                Item {
                  required property var modelData
                  required property int index
                  readonly property bool isHot: keyCatcher.hoveredChartIndex === index
                  readonly property real colWidth: (barsRow.width - Commons.Style.space(4) * Math.max(0, keyCatcher.chartDays.length - 1)) / Math.max(1, keyCatcher.chartDays.length)
                  width: colWidth
                  height: barsRow.height

                  Rectangle {
                    id: barTrack
                    width: parent.width
                    height: Commons.Style.space(32)
                    anchors.top: parent.top
                    radius: Math.max(2, Math.round(Commons.Style.space(2)))
                    color: isHot
                      ? Qt.rgba(root.panelFg.r, root.panelFg.g, root.panelFg.b, 0.12)
                      : Qt.rgba(root.panelFg.r, root.panelFg.g, root.panelFg.b, 0.06)

                    Rectangle {
                      width: parent.width
                      height: modelData.ratio > 0 ? Math.max(Commons.Style.space(3), Math.round(parent.height * modelData.ratio)) : 0
                      anchors.bottom: parent.bottom
                      radius: barTrack.radius
                      color: (modelData.isToday || isHot)
                        ? root.accentColor
                        : Qt.rgba(root.panelFg.r, root.panelFg.g, root.panelFg.b, 0.45)

                      Behavior on height {
                        NumberAnimation {
                          duration: Commons.Style.duration(180)
                          easing.type: Easing.Bezier
                          easing.bezierCurve: Commons.Style.easeOut
                        }
                      }
                    }
                  }

                  Text {
                    textFormat: Text.PlainText
                    anchors.bottom: parent.bottom
                    anchors.horizontalCenter: parent.horizontalCenter
                    text: modelData.label
                    color: (modelData.isToday || isHot) ? root.panelFg : root.panelDim
                    font.family: root.fontFamily
                    font.pixelSize: Math.max(9, Commons.Style.font.caption - 1)
                    font.bold: modelData.isToday || isHot
                  }

                  MouseArea {
                    id: dayMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    onEntered: keyCatcher.hoveredChartIndex = index
                    onExited: if (keyCatcher.hoveredChartIndex === index) keyCatcher.hoveredChartIndex = -1
                  }

                  Ui.PanelToolTip {
                    visible: dayMouse.containsMouse
                    text: Model.plainText(
                      strings.t("chart.dayTooltip")
                        .arg(modelData.fullDate)
                        .arg(Model.formatTokens(modelData.tokens, Commons.I18n.formatNumber)),
                      80
                    )
                    fontFamily: root.fontFamily
                  }
                }
              }
            }
          }
        }

        Ui.PanelSeparator {
          foreground: root.panelFg
        }

        // Section header + Running / All filter tabs
        Row {
          width: parent.width
          spacing: Commons.Style.space(6)

          Ui.PanelSectionHeader {
            text: strings.t("section.agents")
            foreground: root.panelFg
            fontFamily: root.fontFamily
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(0, parent.width - filterRow.implicitWidth - Commons.Style.space(6))
          }

          Row {
            id: filterRow
            spacing: Commons.Style.space(4)

            Repeater {
              model: [
                { id: "running", label: strings.t("filter.running").arg(Commons.I18n.formatNumber(Number(root.usageData.runningCount || 0))) },
                { id: "all", label: strings.t("filter.all").arg(Commons.I18n.formatNumber(Number(root.usageData.activeCount || 0))) }
              ]

              Ui.BorderSurface {
                required property var modelData
                readonly property bool selected: root.panelFilter === modelData.id
                implicitWidth: tabText.implicitWidth + Commons.Style.space(12)
                implicitHeight: tabText.implicitHeight + Commons.Style.space(6)
                radius: Commons.Style.cornerRadius
                color: selected
                  ? Commons.Style.selectedFillFor(root.panelFg, root.accentColor)
                  : (tabMouse.containsMouse ? Commons.Style.hoverFillFor(root.panelFg, root.accentColor) : "transparent")
                borderSpec: selected
                  ? Commons.Border.controlSpec("selected", root.panelFg, root.accentColor)
                  : Commons.Border.controlSpec("normal", root.panelFg, root.accentColor)

                Text {
                  id: tabText
                  textFormat: Text.PlainText
                  anchors.centerIn: parent
                  text: modelData.label
                  color: selected ? root.panelFg : root.panelDim
                  font.family: root.fontFamily
                  font.pixelSize: Commons.Style.font.caption
                  font.bold: selected
                }

                MouseArea {
                  id: tabMouse
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: {
                    root.panelFilter = modelData.id
                    root.selectedAgentIndex = -1
                    scrollGate.reset()
                  }
                }
              }
            }
          }
        }

        // Empty state
        Ui.BorderSurface {
          visible: keyCatcher.shownAgents.length === 0
          width: parent.width
          implicitHeight: emptyCol.implicitHeight + Commons.Style.space(20)
          radius: Commons.Style.cornerRadius
          color: Commons.Style.normalFillFor(root.panelFg, root.accentColor)
          borderSpec: Commons.Border.controlSpec("normal", root.panelFg, root.accentColor)

          Column {
            id: emptyCol
            anchors.top: parent.top
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.margins: Commons.Style.space(10)
            spacing: Commons.Style.space(4)

            Text {
              textFormat: Text.PlainText
              text: root.panelFilter === "running" ? strings.t("empty.runningTitle") : strings.t("empty.allTitle")
              color: root.panelFg
              font.family: root.fontFamily
              font.pixelSize: Commons.Style.font.body
              font.bold: true
              width: parent.width
              wrapMode: Text.WordWrap
            }

            Text {
              textFormat: Text.PlainText
              text: root.panelFilter === "running" ? strings.t("empty.runningHint") : strings.t("empty.allHint")
              color: root.panelDim
              font.family: root.fontFamily
              font.pixelSize: Commons.Style.font.caption
              width: parent.width
              wrapMode: Text.WordWrap
            }

            Ui.BorderSurface {
              visible: root.panelFilter === "running" && Number(root.usageData.activeCount || 0) > 0
              implicitWidth: showAllLabel.implicitWidth + Commons.Style.space(14)
              implicitHeight: showAllLabel.implicitHeight + Commons.Style.space(8)
              radius: Commons.Style.cornerRadius
              color: showAllMouse.containsMouse
                ? Commons.Style.hoverFillFor(root.panelFg, root.accentColor)
                : Commons.Style.normalFillFor(root.panelFg, root.accentColor)
              borderSpec: Commons.Border.controlSpec("normal", root.panelFg, root.accentColor)

              Text {
                id: showAllLabel
                textFormat: Text.PlainText
                anchors.centerIn: parent
                text: strings.t("empty.showAll")
                color: root.panelFg
                font.family: root.fontFamily
                font.pixelSize: Commons.Style.font.caption
                font.bold: true
              }

              MouseArea {
                id: showAllMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.panelFilter = "all"
              }
            }
          }
        }

        // Scrollable agent list
        Flickable {
          id: agentsFlick
          visible: keyCatcher.shownAgents.length > 0
          width: parent.width
          height: Math.min(Commons.Style.space(260), agentsCol.implicitHeight)
          contentWidth: width
          contentHeight: agentsCol.implicitHeight
          clip: true
          boundsBehavior: Flickable.StopAtBounds

          Ui.WheelScroll {
            flickable: agentsFlick
            gate: scrollGate
          }

          Column {
            id: agentsCol
            width: agentsFlick.width
            spacing: Commons.Style.space(8)

            Repeater {
              model: keyCatcher.shownAgents

              Ui.BorderSurface {
                id: agentCard
                required property var modelData
                required property int index

                readonly property bool isSelected: root.selectedAgentIndex === index
                readonly property bool isExpanded: !!root.expandedAgents[modelData.id]
                readonly property bool hasDetails: root.hasAgentDetails(modelData)
                readonly property bool hasModels: Array.isArray(modelData.models) && modelData.models.length > 0
                readonly property bool hasSplit: !!modelData.tokenSplit && (
                  Number(modelData.tokenSplit.input || 0)
                  + Number(modelData.tokenSplit.output || 0)
                  + Number(modelData.tokenSplit.cache || 0) > 0
                )

                width: agentsCol.width
                implicitHeight: cardCol.implicitHeight + Commons.Style.space(16)
                radius: Commons.Style.cornerRadius
                color: isSelected || cardMouse.containsMouse
                  ? Commons.Style.hoverFillFor(root.panelFg, root.accentColor)
                  : Commons.Style.normalFillFor(root.panelFg, root.accentColor)
                borderSpec: isSelected
                  ? Commons.Border.controlSpec("hover-cursor", root.panelFg, root.accentColor)
                  : Commons.Border.controlSpec("normal", root.panelFg, root.accentColor)

                MouseArea {
                  id: cardMouse
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: agentCard.hasDetails ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onPositionChanged: function(mouse) {
                    if (scrollGate.moved(cardMouse, mouse)) {
                      root.selectedAgentIndex = agentCard.index
                    }
                  }
                  onClicked: if (agentCard.hasDetails) root.toggleExpanded(agentCard.modelData.id)
                }

                Column {
                  id: cardCol
                  anchors.top: parent.top
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.margins: Commons.Style.space(8)
                  spacing: Commons.Style.space(6)

                  // Header: live indicator + name + plan + status pill + chevron
                  Row {
                    width: parent.width
                    spacing: Commons.Style.space(6)

                    Rectangle {
                      id: liveDot
                      width: Commons.Style.space(7)
                      height: width
                      radius: width / 2
                      anchors.verticalCenter: parent.verticalCenter
                      color: agentCard.modelData.running ? root.accentColor : Qt.rgba(root.panelFg.r, root.panelFg.g, root.panelFg.b, 0.3)
                    }

                    Text {
                      id: agentNameText
                      textFormat: Text.PlainText
                      text: Model.plainText(agentCard.modelData.name || agentCard.modelData.id, 32)
                      color: root.panelFg
                      font.family: root.fontFamily
                      font.pixelSize: Commons.Style.font.body
                      font.bold: true
                      anchors.verticalCenter: parent.verticalCenter
                    }

                    Text {
                      id: tierText
                      visible: String(agentCard.modelData.tierLabel || "") !== ""
                      textFormat: Text.PlainText
                      text: Model.plainText(agentCard.modelData.tierLabel, 24)
                      color: root.panelDim
                      font.family: root.fontFamily
                      font.pixelSize: Commons.Style.font.caption
                      anchors.verticalCenter: parent.verticalCenter
                    }

                    Item {
                      width: Math.max(0, parent.width - liveDot.width - agentNameText.width
                        - (tierText.visible ? tierText.width + Commons.Style.space(6) : 0)
                        - statusPill.width
                        - (chevronText.visible ? chevronText.width + Commons.Style.space(6) : 0)
                        - Commons.Style.space(12))
                      height: 1
                    }

                    Text {
                      id: statusPill
                      textFormat: Text.PlainText
                      anchors.verticalCenter: parent.verticalCenter
                      text: {
                        var ag = agentCard.modelData
                        if (ag.running) {
                          var runs = Number(ag.activeRuns || 0)
                          if (runs > 0) return strings.tn("agent.activeTurn", runs).arg(Commons.I18n.formatNumber(runs))
                          var procs = Math.max(1, Number(ag.processCount || 0))
                          return strings.tn("agent.running", procs).arg(Commons.I18n.formatNumber(procs))
                        }
                        return ag.usageStatusText ? Model.plainText(ag.usageStatusText, 28) : strings.t("agent.idle")
                      }
                      color: agentCard.modelData.running ? root.accentColor : root.panelDim
                      font.family: root.fontFamily
                      font.pixelSize: Commons.Style.font.caption
                      font.bold: agentCard.modelData.running
                    }

                    Text {
                      id: chevronText
                      visible: agentCard.hasDetails
                      textFormat: Text.PlainText
                      anchors.verticalCenter: parent.verticalCenter
                      text: agentCard.isExpanded ? "▾" : (Commons.I18n.rightToLeft ? "◂" : "▸")
                      color: root.panelDim
                      font.family: root.fontFamily
                      font.pixelSize: Commons.Style.font.caption
                    }
                  }

                  // Daily & Weekly quota bars
                  Column {
                    visible: !!agentCard.modelData.dailyLimit || !!agentCard.modelData.weeklyLimit
                    width: parent.width
                    spacing: Commons.Style.space(5)

                    Repeater {
                      model: {
                        var items = []
                        if (agentCard.modelData.dailyLimit) {
                          items.push({ kind: strings.t("agent.dailyLabel"), limit: agentCard.modelData.dailyLimit })
                        }
                        if (agentCard.modelData.weeklyLimit) {
                          items.push({ kind: strings.t("agent.weeklyLabel"), limit: agentCard.modelData.weeklyLimit })
                        }
                        return items
                      }

                      Column {
                        required property var modelData
                        readonly property real frac: Model.clampFraction(modelData.limit.percent)
                        width: parent.width
                        spacing: Commons.Style.space(2)

                        Row {
                          width: parent.width

                          Text {
                            textFormat: Text.PlainText
                            text: modelData.kind + (modelData.limit.title && modelData.limit.title !== modelData.kind ? " (" + Model.plainText(modelData.limit.title, 20) + ")" : "")
                            color: root.panelDim
                            font.family: root.fontFamily
                            font.pixelSize: Commons.Style.font.caption
                            width: parent.width - limitRightText.implicitWidth
                            elide: Text.ElideRight
                          }

                          Text {
                            id: limitRightText
                            textFormat: Text.PlainText
                            text: {
                              var pctStr = strings.t("summary.quotaShort").arg(Model.formatPercentValue(modelData.limit.percent, undefined, Commons.I18n.formatNumber))
                              var rst = Model.formatReset(modelData.limit.resetsAt, root.nowMs, root.words)
                              var staleTag = modelData.limit.stale ? " (" + strings.t("summary.stale") + ")" : ""
                              return rst ? (pctStr + " · " + rst + staleTag) : (pctStr + staleTag)
                            }
                            color: root.barColorForPercent(frac)
                            font.family: root.fontFamily
                            font.pixelSize: Commons.Style.font.caption
                            font.bold: true
                          }
                        }

                        Rectangle {
                          width: parent.width
                          height: Commons.Style.space(4)
                          radius: height / 2
                          color: Qt.rgba(root.panelFg.r, root.panelFg.g, root.panelFg.b, 0.12)

                          Rectangle {
                            width: Math.max(parent.height, Math.round(parent.width * frac))
                            visible: frac > 0
                            height: parent.height
                            radius: parent.radius
                            color: root.barColorForPercent(frac)

                            Behavior on width {
                              NumberAnimation {
                                duration: Commons.Style.duration(180)
                                easing.type: Easing.Bezier
                                easing.bezierCurve: Commons.Style.easeOut
                              }
                            }
                          }
                        }
                      }
                    }
                  }

                  // Daily & Weekly tokens + sessions line
                  Row {
                    width: parent.width
                    spacing: Commons.Style.space(8)

                    Text {
                      textFormat: Text.PlainText
                      readonly property int sess: Number(agentCard.modelData.todaySessions || 0)
                      text: strings.t("agent.todayLine")
                        .arg(Model.formatTokens(agentCard.modelData.todayTokens || 0, Commons.I18n.formatNumber))
                        .arg(strings.tn("summary.sessionsCount", sess).arg(Commons.I18n.formatNumber(sess)))
                      color: root.panelFg
                      font.family: root.fontFamily
                      font.pixelSize: Commons.Style.font.caption
                      elide: Text.ElideRight
                      width: Math.max(0, parent.width - weekTokLabel.implicitWidth - Commons.Style.space(8))
                    }

                    Text {
                      id: weekTokLabel
                      textFormat: Text.PlainText
                      text: strings.t("agent.weekLine").arg(Model.formatTokens(agentCard.modelData.weekTokens || 0, Commons.I18n.formatNumber))
                      color: root.panelDim
                      font.family: root.fontFamily
                      font.pixelSize: Commons.Style.font.caption
                    }
                  }

                  // Balance / spend / top model summary
                  Text {
                    visible: !!agentCard.modelData.balance || !!agentCard.modelData.spend || agentCard.hasModels
                    textFormat: Text.PlainText
                    width: parent.width
                    elide: Text.ElideRight
                    color: root.panelDim
                    font.family: root.fontFamily
                    font.pixelSize: Commons.Style.font.caption
                    text: {
                      var ag = agentCard.modelData
                      var parts = []
                      if (ag.balance) {
                        parts.push(strings.t("agent.balance").arg(Model.formatMoney(ag.balance.remaining, ag.balance.currency, Commons.I18n.formatNumber)))
                      }
                      if (ag.spend) {
                        parts.push(strings.t("agent.spend").arg(Model.formatMoney(ag.spend.amount, ag.spend.currency, Commons.I18n.formatNumber)))
                      }
                      if (ag.models && ag.models.length > 0) {
                        var top = ag.models[0]
                        var topTok = top.todayTokens > 0 ? top.todayTokens : (top.weekTokens > 0 ? top.weekTokens : top.totalTokens)
                        parts.push(strings.t("agent.topModel")
                          .arg(Model.friendlyModelName(top.id))
                          .arg(Model.formatTokens(topTok, Commons.I18n.formatNumber)))
                      }
                      return parts.join(" · ")
                    }
                  }

                  // Expanded breakdown: token split, extra limits, models, and multi-account limits
                  Column {
                    visible: agentCard.isExpanded && agentCard.hasDetails
                    width: parent.width
                    spacing: Commons.Style.space(4)
                    topPadding: Commons.Style.space(2)

                    Ui.PanelSeparator {
                      foreground: root.panelFg
                      strength: 0.08
                    }

                    // Input / Output / Cache token split
                    Text {
                      visible: agentCard.hasSplit
                      textFormat: Text.PlainText
                      width: parent.width
                      elide: Text.ElideRight
                      color: root.panelDim
                      font.family: root.fontFamily
                      font.pixelSize: Math.max(9, Commons.Style.font.caption - 1)
                      text: {
                        var s = agentCard.modelData.tokenSplit || ({})
                        return strings.t("agent.tokenSplit")
                          .arg(Model.formatTokens(s.input || 0, Commons.I18n.formatNumber))
                          .arg(Model.formatTokens(s.output || 0, Commons.I18n.formatNumber))
                          .arg(Model.formatTokens(s.cache || 0, Commons.I18n.formatNumber))
                      }
                    }

                    // Secondary / model-scoped limits
                    Repeater {
                      model: agentCard.isExpanded && Array.isArray(agentCard.modelData.otherLimits) ? agentCard.modelData.otherLimits : []

                      Row {
                        required property var modelData
                        width: parent.width

                        Text {
                          textFormat: Text.PlainText
                          text: Model.plainText(modelData.label || modelData.title, 32)
                          color: root.panelDim
                          font.family: root.fontFamily
                          font.pixelSize: Math.max(9, Commons.Style.font.caption - 1)
                          width: parent.width - otherPctText.implicitWidth
                          elide: Text.ElideRight
                        }

                        Text {
                          id: otherPctText
                          textFormat: Text.PlainText
                          text: strings.t("summary.quotaShort").arg(Model.formatPercentValue(modelData.percent, undefined, Commons.I18n.formatNumber))
                          color: root.barColorForPercent(Model.clampFraction(modelData.percent))
                          font.family: root.fontFamily
                          font.pixelSize: Math.max(9, Commons.Style.font.caption - 1)
                          font.bold: true
                        }
                      }
                    }

                    // Per-model usage (distinguishes today vs 7d vs total)
                    Repeater {
                      model: agentCard.isExpanded && Array.isArray(agentCard.modelData.models) ? agentCard.modelData.models : []

                      Row {
                        required property var modelData
                        width: parent.width

                        Text {
                          textFormat: Text.PlainText
                          text: Model.friendlyModelName(modelData.id)
                          color: root.panelDim
                          font.family: root.fontFamily
                          font.pixelSize: Math.max(9, Commons.Style.font.caption - 1)
                          width: parent.width - modelTokText.implicitWidth
                          elide: Text.ElideRight
                        }

                        Text {
                          id: modelTokText
                          textFormat: Text.PlainText
                          text: {
                            var todayT = Number(modelData.todayTokens || 0)
                            var weekT = Number(modelData.weekTokens || 0)
                            var totalT = Number(modelData.totalTokens || 0)
                            if (todayT > 0) return strings.t("agent.modelToday").arg(Model.formatTokens(todayT, Commons.I18n.formatNumber))
                            if (weekT > 0) return strings.t("agent.modelWeek").arg(Model.formatTokens(weekT, Commons.I18n.formatNumber))
                            return strings.t("agent.modelTotal").arg(Model.formatTokens(totalT, Commons.I18n.formatNumber))
                          }
                          color: root.panelFg
                          font.family: root.fontFamily
                          font.pixelSize: Math.max(9, Commons.Style.font.caption - 1)
                        }
                      }
                    }

                    // Multi-account breakdown when an agent has >1 subscription account
                    Column {
                      visible: agentCard.isExpanded && Array.isArray(agentCard.modelData.accounts) && agentCard.modelData.accounts.length > 1
                      width: parent.width
                      spacing: Commons.Style.space(2)
                      topPadding: Commons.Style.space(2)

                      Text {
                        textFormat: Text.PlainText
                        text: strings.t("agent.accountsHeader")
                        color: root.panelDim
                        font.family: root.fontFamily
                        font.pixelSize: Math.max(9, Commons.Style.font.caption - 1)
                        font.bold: true
                      }

                      Repeater {
                        model: agentCard.isExpanded && Array.isArray(agentCard.modelData.accounts) ? agentCard.modelData.accounts : []

                        Row {
                          required property var modelData
                          width: parent.width

                          Text {
                            textFormat: Text.PlainText
                            text: (modelData.active ? "● " : "○ ") + Model.plainText(modelData.label, 28)
                            color: modelData.active ? root.panelFg : root.panelDim
                            font.family: root.fontFamily
                            font.pixelSize: Math.max(9, Commons.Style.font.caption - 1)
                            width: parent.width - acctLimitText.implicitWidth
                            elide: Text.ElideRight
                          }

                          Text {
                            id: acctLimitText
                            textFormat: Text.PlainText
                            text: {
                              var parts = []
                              if (modelData.dailyLimit) {
                                parts.push(strings.t("bar.dailyPrefix") + " " + Model.formatPercentValue(modelData.dailyLimit.percent, 0, Commons.I18n.formatNumber) + "%")
                              }
                              if (modelData.weeklyLimit) {
                                parts.push(strings.t("bar.weeklyPrefix") + " " + Model.formatPercentValue(modelData.weeklyLimit.percent, 0, Commons.I18n.formatNumber) + "%")
                              }
                              return parts.length > 0 ? parts.join(" · ") : strings.t("bar.empty")
                            }
                            color: root.panelDim
                            font.family: root.fontFamily
                            font.pixelSize: Math.max(9, Commons.Style.font.caption - 1)
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
