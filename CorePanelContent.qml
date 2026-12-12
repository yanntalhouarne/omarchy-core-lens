import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "CoreModel.js" as Model

// 3-tab CoreLens dashboard content (hosted inside PopupCard in BarWidget.qml):
//   1. Overview  — hero radial gauges, 2-min interactive chart, per-core grid, I/O & sensors
//   2. Processes — top CPU/Memory processes with app grouping, PID copy, and Open btop
//   3. Bar       — live bar preview, 5 visual style cards, multi-source picker & reorder, thresholds
Item {
  id: popup

  required property var strings
  property bool open: false
  property string activeTab: "overview"
  property var snapshot: null
  property var history: Model.emptyHistory()
  property string barStyle: "rings"
  property var barMetrics: Model.DEFAULT_METRICS
  property string ramDisplay: "percent"
  property bool quietMode: false
  property int warnPercent: 75
  property int critPercent: 90
  property string toastText: ""
  property bool toastIsError: false

  // Process tab local view state
  property string procSort: "cpu"     // "cpu" | "mem"
  property bool groupProcesses: true
  property var pendingKill: null

  signal tabSelected(string tab)
  signal closeRequested()
  signal refreshRequested()
  signal openBtopRequested()
  signal copyPidRequested(int pid)
  signal terminateProcessRequested(string name, var targets, bool force)
  signal barStyleSelected(string style)
  signal metricToggled(string metricId)
  signal metricMoved(string metricId, int delta)
  signal ramDisplaySelected(string mode)
  signal quietModeToggled(bool enabled)
  signal warnPercentChangedReq(int value)
  signal critPercentChangedReq(int value)

  implicitWidth: Style.space(524)
  implicitHeight: mainColumn.implicitHeight

  readonly property color fg: Commons.Color.popups.text
  readonly property color muted: Commons.Color.muted
  readonly property color accent: Commons.Color.accent
  readonly property color warnCol: Commons.Color.warning
  readonly property color critCol: Commons.Color.urgent
  readonly property color cardBg: Qt.rgba(fg.r, fg.g, fg.b, 0.04)
  readonly property color cardBorder: Qt.rgba(fg.r, fg.g, fg.b, 0.11)
  readonly property color trackCol: Qt.rgba(fg.r, fg.g, fg.b, 0.14)
  readonly property color ramColor: Qt.rgba(accent.r * 0.55 + fg.r * 0.45, accent.g * 0.65 + fg.g * 0.35, accent.b * 0.72 + fg.b * 0.28, 1.0)
  readonly property color gpuColor: Qt.rgba(Math.min(1, accent.r * 0.75 + 0.20), Math.min(1, accent.g * 0.55 + 0.28), Math.min(1, accent.b * 0.90 + 0.10), 1.0)

  readonly property var previewBarItems: Model.buildBarItems(barMetrics, snapshot, {
    warnPercent: warnPercent,
    critPercent: critPercent,
    ramDisplay: ramDisplay
  })

  readonly property var visibleProcesses: {
    if (!snapshot || !snapshot.processes) return []
    if (groupProcesses) {
      return procSort === "mem" ? snapshot.processes.groupedByMem : snapshot.processes.groupedByCpu
    }
    return procSort === "mem" ? snapshot.processes.byMem : snapshot.processes.byCpu
  }

  readonly property var inactiveMetrics: {
    var active = Model.parseBarMetrics(barMetrics)
    var out = []
    for (var i = 0; i < Model.ALL_METRICS.length; i++) {
      var id = Model.ALL_METRICS[i]
      if (active.indexOf(id) === -1) out.push(id)
    }
    return out
  }

  function _cardRadius() {
    var cr = Style.cornerRadius
    if (cr <= 0) return Style.space(4)
    return Math.min(cr, Style.space(8))
  }

  function _levelColor(pct, fallback) {
    var sev = Model.severityForPercent(pct, warnPercent, critPercent)
    if (sev === "crit") return critCol
    if (sev === "warn") return warnCol
    return fallback !== undefined ? fallback : accent
  }

  function _tempColor(tempC) {
    var sev = Model.severityForTemp(tempC)
    if (sev === "crit") return critCol
    if (sev === "warn") return warnCol
    return accent
  }

  function _metricName(id) {
    return strings.t("metric." + id)
  }

  function _metricAvailable(id) {
    if (!snapshot) return true
    if (id === "cpu" || id === "ram") return true
    if (id === "gpu") return Boolean(snapshot.gpu && snapshot.gpu.available)
    if (id === "temp") return Boolean(snapshot.temp && snapshot.temp.available)
    if (id === "net") return Boolean(snapshot.net && snapshot.net.available)
    if (id === "disk") return Boolean(snapshot.disk && snapshot.disk.available)
    if (id === "power") return Boolean(snapshot.power && snapshot.power.available)
    return false
  }

  function _scrubSeriesValue(arr, hoverIdx, maxLen) {
    if (!Array.isArray(arr) || arr.length === 0) return null
    if (hoverIdx < 0) return arr[arr.length - 1]
    var offset = maxLen - arr.length
    var local = hoverIdx - offset
    if (local < 0 || local >= arr.length) return null
    return arr[local]
  }

  function armTerminate(proc) {
    if (!proc || !proc.killable) return
    var targets = Model.sanitizeKillTargets(proc.targets)
    if (targets.length === 0) return
    pendingKill = {
      name: String(proc.name || "process"),
      pid: Math.max(0, Math.floor(Number(proc.pid) || 0)),
      cmdline: String(proc.cmdline || ""),
      count: targets.length,
      memBytes: Math.max(0, Number(proc.memBytes) || 0),
      isGroup: Boolean(groupProcesses && targets.length > 1),
      targets: targets
    }
    killConfirmTimer.restart()
  }

  function cancelTerminate() {
    killConfirmTimer.stop()
    pendingKill = null
  }

  function confirmTerminate(force) {
    var req = pendingKill
    cancelTerminate()
    if (!req || !req.targets || req.targets.length === 0) return
    terminateProcessRequested(req.name, req.targets, Boolean(force))
  }

  Timer {
    id: killConfirmTimer
    interval: 12000
    onTriggered: popup.pendingKill = null
  }

  onOpenChanged: {
    if (open) keySink.forceActiveFocus()
    else cancelTerminate()
  }

  onActiveTabChanged: {
    if (activeTab !== "processes") cancelTerminate()
  }

  Item {
    id: keySink
    width: parent.width
    height: mainColumn.implicitHeight
    focus: popup.open

    Keys.onPressed: function(event) {
      if (event.key === Qt.Key_Escape) {
        if (popup.pendingKill !== null) {
          popup.cancelTerminate()
        } else {
          popup.closeRequested()
        }
        event.accepted = true
      } else if (event.key === Qt.Key_1) {
        popup.tabSelected("overview")
        event.accepted = true
      } else if (event.key === Qt.Key_2) {
        popup.tabSelected("processes")
        event.accepted = true
      } else if (event.key === Qt.Key_3) {
        popup.tabSelected("bar")
        event.accepted = true
      } else if (event.key === Qt.Key_R) {
        popup.refreshRequested()
        event.accepted = true
      } else if (event.key === Qt.Key_B) {
        popup.openBtopRequested()
        event.accepted = true
      }
    }

    Column {
      id: mainColumn
      width: parent.width
      spacing: Style.space(8)

      // ===================== HEADER =====================
      RowLayout {
        width: parent.width
        spacing: Style.space(6)

        Column {
          Layout.fillWidth: true
          spacing: Style.space(1)

          Row {
            spacing: Style.space(6)
            PlainText {
              text: "󰻠"
              color: popup.accent
              font.family: Style.font.family
              font.pixelSize: Style.font.subtitle
              anchors.verticalCenter: parent.verticalCenter
            }
            PlainText {
              text: strings.t("plugin.name")
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Style.font.subtitle
              font.bold: true
              anchors.verticalCenter: parent.verticalCenter
            }
          }

          PlainText {
            width: parent.width
            elide: Text.ElideRight
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            text: {
              if (!popup.snapshot) return strings.t("tooltip.loading")
              var parts = [popup.snapshot.cpu.model]
              if (popup.snapshot.cpu.uptimeSec > 0) {
                parts.push(strings.t("header.up").arg(Model.formatUptime(popup.snapshot.cpu.uptimeSec)))
              }
              parts.push(strings.t("header.load").arg(popup.snapshot.cpu.load1.toFixed(2)))
              return parts.join(" · ")
            }
          }
        }

        // Segmented 3-tab switcher
        Rectangle {
          radius: popup._cardRadius()
          color: popup.cardBg
          border.width: Style.spacing.hairline
          border.color: popup.cardBorder
          implicitWidth: tabRow.implicitWidth + Style.space(4)
          implicitHeight: Style.space(26)
          Layout.alignment: Qt.AlignVCenter

          Row {
            id: tabRow
            anchors.centerIn: parent
            spacing: Style.space(2)

            Repeater {
              model: [
                { id: "overview",  glyph: "󰨝", label: strings.t("tab.overview") },
                { id: "processes", glyph: "󰉹", label: strings.t("tab.processes") },
                { id: "bar",       glyph: "󰘮", label: strings.t("tab.bar") }
              ]
              delegate: Rectangle {
                id: tabBtn
                required property var modelData
                readonly property bool isCurrent: popup.activeTab === modelData.id
                radius: Math.max(1, popup._cardRadius() - 2)
                implicitWidth: tabBtnRow.implicitWidth + Style.space(12)
                implicitHeight: Style.space(22)
                color: isCurrent
                  ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.22)
                  : (tabHover.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.08) : "transparent")
                border.width: isCurrent ? Style.spacing.hairline : 0
                border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.55)

                Behavior on color { ColorAnimation { duration: Style.duration(110) } }

                Row {
                  id: tabBtnRow
                  anchors.centerIn: parent
                  spacing: Style.space(4)
                  PlainText {
                    text: tabBtn.modelData.glyph
                    color: tabBtn.isCurrent ? popup.accent : popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  PlainText {
                    text: tabBtn.modelData.label
                    color: tabBtn.isCurrent ? popup.fg : popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: tabBtn.isCurrent
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }

                HoverHandler {
                  id: tabHover
                  acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad | PointerDevice.Stylus
                }
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: popup.tabSelected(tabBtn.modelData.id)
                }
              }
            }
          }
        }

        Button {
          iconText: "󰑐"
          iconSize: Style.font.bodySmall
          tooltipText: Model.neutralizeMarkup(strings.t("action.refresh"), 48)
          horizontalPadding: Style.space(5)
          verticalPadding: Style.space(4)
          foreground: popup.muted
          Layout.alignment: Qt.AlignVCenter
          onClicked: popup.refreshRequested()
        }

        Button {
          iconText: "󰆍"
          iconSize: Style.font.bodySmall
          tooltipText: Model.neutralizeMarkup(strings.t("action.openBtop"), 48)
          horizontalPadding: Style.space(5)
          verticalPadding: Style.space(4)
          foreground: popup.muted
          Layout.alignment: Qt.AlignVCenter
          onClicked: popup.openBtopRequested()
        }
      }

      // ===================== TAB 1: OVERVIEW =====================
      Column {
        visible: popup.activeTab === "overview"
        width: parent.width
        spacing: Style.space(8)

        // Hero radial gauge strip (CPU, Memory, GPU, Thermal)
        RowLayout {
          width: parent.width
          spacing: Style.space(7)

          // --- CPU Hero Card ---
          Rectangle {
            Layout.fillWidth: true
            implicitHeight: Style.space(116)
            radius: popup._cardRadius()
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            Column {
              anchors.centerIn: parent
              spacing: Style.space(3)

              Item {
                width: Style.space(62)
                height: Style.space(62)
                anchors.horizontalCenter: parent.horizontalCenter

                RingGauge {
                  anchors.fill: parent
                  value: popup.snapshot ? (popup.snapshot.cpu.percent / 100) : 0
                  strokeWidth: 5.5
                  fillColor: popup._levelColor(popup.snapshot ? popup.snapshot.cpu.percent : 0, popup.accent)
                  trackColor: popup.trackCol
                }
                Column {
                  anchors.centerIn: parent
                  spacing: 0
                  PlainText {
                    text: popup.snapshot ? (Math.round(popup.snapshot.cpu.percent) + "%") : "—"
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.body
                    font.bold: true
                    anchors.horizontalCenter: parent.horizontalCenter
                  }
                  PlainText {
                    text: strings.t("metric.cpu")
                    color: popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Math.max(8, Style.font.caption - 2)
                    anchors.horizontalCenter: parent.horizontalCenter
                  }
                }
              }

              PlainText {
                anchors.horizontalCenter: parent.horizontalCenter
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                text: {
                  if (!popup.snapshot) return "—"
                  var clk = Model.formatClock(popup.snapshot.cpu.freqMhz)
                  return clk ? (clk + " · " + popup.snapshot.cpu.coreCount + "c") : (popup.snapshot.cpu.coreCount + " cores")
                }
              }
            }
          }

          // --- RAM Hero Card ---
          Rectangle {
            Layout.fillWidth: true
            implicitHeight: Style.space(116)
            radius: popup._cardRadius()
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            Column {
              anchors.centerIn: parent
              spacing: Style.space(3)

              Item {
                width: Style.space(62)
                height: Style.space(62)
                anchors.horizontalCenter: parent.horizontalCenter

                RingGauge {
                  anchors.fill: parent
                  value: popup.snapshot ? (popup.snapshot.ram.percent / 100) : 0
                  strokeWidth: 5.5
                  fillColor: popup._levelColor(popup.snapshot ? popup.snapshot.ram.percent : 0, popup.ramColor)
                  trackColor: popup.trackCol
                }
                Column {
                  anchors.centerIn: parent
                  spacing: 0
                  PlainText {
                    text: popup.snapshot ? (Math.round(popup.snapshot.ram.percent) + "%") : "—"
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.body
                    font.bold: true
                    anchors.horizontalCenter: parent.horizontalCenter
                  }
                  PlainText {
                    text: strings.t("metric.ram")
                    color: popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Math.max(8, Style.font.caption - 2)
                    anchors.horizontalCenter: parent.horizontalCenter
                  }
                }
              }

              PlainText {
                anchors.horizontalCenter: parent.horizontalCenter
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                text: popup.snapshot && popup.snapshot.ram.totalBytes > 0
                  ? (Model.formatBytes(popup.snapshot.ram.usedBytes, 1) + " / " + Model.formatBytes(popup.snapshot.ram.totalBytes, 1))
                  : "—"
              }
            }
          }

          // --- GPU Hero Card (auto-shown when GPU telemetry exists) ---
          Rectangle {
            visible: popup.snapshot !== null && Boolean(popup.snapshot.gpu.available)
            Layout.fillWidth: true
            implicitHeight: Style.space(116)
            radius: popup._cardRadius()
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            Column {
              anchors.centerIn: parent
              spacing: Style.space(3)

              Item {
                width: Style.space(62)
                height: Style.space(62)
                anchors.horizontalCenter: parent.horizontalCenter

                RingGauge {
                  anchors.fill: parent
                  value: {
                    if (!popup.snapshot || !popup.snapshot.gpu.available) return 0
                    var g = popup.snapshot.gpu
                    if (g.hasUsage && g.percent >= 0) return g.percent / 100
                    if (g.clockMhz > 0 && g.maxClockMhz > 0) return Math.min(1, g.clockMhz / g.maxClockMhz)
                    if (g.tempC >= 0) return Model.tempBandFill(g.tempC)
                    return 0
                  }
                  strokeWidth: 5.5
                  fillColor: popup.snapshot && popup.snapshot.gpu.hasUsage
                    ? popup._levelColor(popup.snapshot.gpu.percent, popup.gpuColor)
                    : popup._tempColor(popup.snapshot ? popup.snapshot.gpu.tempC : -1)
                  trackColor: popup.trackCol
                }
                Column {
                  anchors.centerIn: parent
                  spacing: 0
                  PlainText {
                    text: {
                      if (!popup.snapshot || !popup.snapshot.gpu.available) return "—"
                      var g = popup.snapshot.gpu
                      if (g.hasUsage && g.percent >= 0) return Math.round(g.percent) + "%"
                      if (g.clockMhz > 0) return g.clockMhz >= 1000 ? (g.clockMhz / 1000).toFixed(1) + "G" : (g.clockMhz + "M")
                      if (g.tempC >= 0) return Math.round(g.tempC) + "°"
                      return "—"
                    }
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.body
                    font.bold: true
                    anchors.horizontalCenter: parent.horizontalCenter
                  }
                  PlainText {
                    text: strings.t("metric.gpu")
                    color: popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Math.max(8, Style.font.caption - 2)
                    anchors.horizontalCenter: parent.horizontalCenter
                  }
                }
              }

              PlainText {
                anchors.horizontalCenter: parent.horizontalCenter
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                text: {
                  if (!popup.snapshot || !popup.snapshot.gpu.available) return "—"
                  var g = popup.snapshot.gpu
                  if (g.vramTotalBytes > 0 && g.vramUsedBytes >= 0) {
                    return Model.formatBytes(g.vramUsedBytes, 1) + "/" + Model.formatBytes(g.vramTotalBytes, 0)
                  }
                  if (g.tempC >= 0) return Math.round(g.tempC) + "°C"
                  return g.driver || "GPU"
                }
              }
            }
          }

          // --- Thermal Hero Card ---
          Rectangle {
            visible: popup.snapshot !== null && Boolean(popup.snapshot.temp.available)
            Layout.fillWidth: true
            implicitHeight: Style.space(116)
            radius: popup._cardRadius()
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            Column {
              anchors.centerIn: parent
              spacing: Style.space(3)

              Item {
                width: Style.space(62)
                height: Style.space(62)
                anchors.horizontalCenter: parent.horizontalCenter

                RingGauge {
                  anchors.fill: parent
                  value: popup.snapshot && popup.snapshot.temp.available ? Model.tempBandFill(popup.snapshot.temp.primaryC) : 0
                  strokeWidth: 5.5
                  fillColor: popup._tempColor(popup.snapshot && popup.snapshot.temp.available ? popup.snapshot.temp.primaryC : -1)
                  trackColor: popup.trackCol
                }
                Column {
                  anchors.centerIn: parent
                  spacing: 0
                  PlainText {
                    text: popup.snapshot && popup.snapshot.temp.primaryC >= 0 ? (Math.round(popup.snapshot.temp.primaryC) + "°") : "—"
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.body
                    font.bold: true
                    anchors.horizontalCenter: parent.horizontalCenter
                  }
                  PlainText {
                    text: strings.t("metric.temp")
                    color: popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Math.max(8, Style.font.caption - 2)
                    anchors.horizontalCenter: parent.horizontalCenter
                  }
                }
              }

              PlainText {
                anchors.horizontalCenter: parent.horizontalCenter
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                text: popup.snapshot && popup.snapshot.temp.peakC >= 0
                  ? strings.t("overview.peak").arg(Math.round(popup.snapshot.temp.peakC) + "°C")
                  : "—"
              }
            }
          }
        }

        // 2-Minute Live Interactive Chart
        Rectangle {
          width: parent.width
          implicitHeight: Style.space(124)
          radius: popup._cardRadius()
          color: popup.cardBg
          border.width: Style.spacing.hairline
          border.color: popup.cardBorder

          ColumnLayout {
            anchors.fill: parent
            anchors.margins: Style.space(8)
            spacing: Style.space(4)

            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(8)

              PlainText {
                text: strings.t("overview.historyTitle")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
              }

              // Scrubbed or live legend readouts
              Row {
                spacing: Style.space(10)
                Layout.fillWidth: true

                Row {
                  spacing: Style.space(4)
                  Rectangle { width: 8; height: 2.5; radius: 1; color: popup.accent; anchors.verticalCenter: parent.verticalCenter }
                  PlainText {
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    text: {
                      var hLen = popup.history && popup.history.cpu ? popup.history.cpu.length : 0
                      var v = popup._scrubSeriesValue(popup.history ? popup.history.cpu : [], mainChart.hoverIndex, hLen)
                      return strings.t("metric.cpu") + " " + (v !== null ? (Math.round(v) + "%") : "—")
                    }
                  }
                }

                Row {
                  spacing: Style.space(4)
                  Rectangle { width: 8; height: 2.5; radius: 1; color: popup.ramColor; anchors.verticalCenter: parent.verticalCenter }
                  PlainText {
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    text: {
                      var hLen = popup.history && popup.history.cpu ? popup.history.cpu.length : 0
                      var v = popup._scrubSeriesValue(popup.history ? popup.history.ram : [], mainChart.hoverIndex, hLen)
                      return strings.t("metric.ram") + " " + (v !== null ? (Math.round(v) + "%") : "—")
                    }
                  }
                }

                Row {
                  visible: popup.snapshot !== null && Boolean(popup.snapshot.gpu.hasUsage)
                  spacing: Style.space(4)
                  Rectangle { width: 8; height: 2.5; radius: 1; color: popup.gpuColor; anchors.verticalCenter: parent.verticalCenter }
                  PlainText {
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    text: {
                      var hLen = popup.history && popup.history.cpu ? popup.history.cpu.length : 0
                      var v = popup._scrubSeriesValue(popup.history ? popup.history.gpu : [], mainChart.hoverIndex, hLen)
                      return strings.t("metric.gpu") + " " + (v !== null ? (Math.round(v) + "%") : "—")
                    }
                  }
                }
              }

              PlainText {
                text: mainChart.hoverIndex >= 0 ? strings.t("overview.scrubbing") : strings.t("overview.window")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }

            SparkCanvas {
              id: mainChart
              Layout.fillWidth: true
              Layout.fillHeight: true
              showGrid: true
              interactive: true
              gridColor: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10)
              series: {
                var arr = [
                  { values: popup.history ? popup.history.cpu : [], color: popup.accent, fill: true, dashed: false, lineWidth: 1.9 },
                  { values: popup.history ? popup.history.ram : [], color: popup.ramColor, fill: false, dashed: true, lineWidth: 1.5 }
                ]
                if (popup.snapshot && popup.snapshot.gpu.hasUsage) {
                  arr.push({ values: popup.history ? popup.history.gpu : [], color: popup.gpuColor, fill: false, dashed: false, lineWidth: 1.4 })
                }
                return arr
              }
            }
          }
        }

        // Per-Core Activity Strip
        Rectangle {
          visible: popup.snapshot !== null && popup.snapshot.cpu.cores.length > 0
          width: parent.width
          implicitHeight: coresCol.implicitHeight + Style.space(14)
          radius: popup._cardRadius()
          color: popup.cardBg
          border.width: Style.spacing.hairline
          border.color: popup.cardBorder

          Column {
            id: coresCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Style.space(8)
            spacing: Style.space(5)

            RowLayout {
              width: parent.width
              PlainText {
                text: strings.t("overview.cores").arg(popup.snapshot ? popup.snapshot.cpu.cores.length : 0)
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
              }
              Item { Layout.fillWidth: true }
              PlainText {
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                text: {
                  var arr = popup.snapshot ? popup.snapshot.cpu.cores : []
                  var pk = 0
                  for (var i = 0; i < arr.length; i++) if (arr[i] > pk) pk = arr[i]
                  return strings.t("overview.peak").arg(Math.round(pk) + "%")
                }
              }
            }

            GridLayout {
              width: parent.width
              columns: Math.min(16, Math.max(4, popup.snapshot ? popup.snapshot.cpu.cores.length : 8))
              columnSpacing: Style.space(4)
              rowSpacing: Style.space(4)

              Repeater {
                model: popup.snapshot ? popup.snapshot.cpu.cores : []
                delegate: Rectangle {
                  id: coreCell
                  required property var modelData
                  required property int index
                  readonly property real pct: Number(modelData) || 0
                  readonly property color col: popup._levelColor(pct, popup.accent)
                  Layout.fillWidth: true
                  implicitHeight: Style.space(22)
                  radius: Style.space(3)
                  color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.06)
                  clip: true

                  Rectangle {
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.bottom: parent.bottom
                    height: Math.max(2, parent.height * Math.min(1, coreCell.pct / 100))
                    color: Qt.rgba(coreCell.col.r, coreCell.col.g, coreCell.col.b, 0.42)
                    Behavior on height { NumberAnimation { duration: Style.duration(220); easing.type: Easing.OutCubic } }
                  }

                  PlainText {
                    anchors.centerIn: parent
                    text: Math.round(coreCell.pct) + "%"
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Math.max(8, Style.font.caption - 1)
                  }
                }
              }
            }
          }
        }

        // Bottom 2-column strip: I/O + Power on left, Thermal Sensors on right
        RowLayout {
          width: parent.width
          spacing: Style.space(7)

          // I/O + Power Card
          Rectangle {
            Layout.fillWidth: true
            Layout.fillHeight: true
            implicitHeight: ioCol.implicitHeight + Style.space(16)
            radius: popup._cardRadius()
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            Column {
              id: ioCol
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(8)
              spacing: Style.space(6)

              PlainText {
                text: strings.t("overview.ioPower")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
              }

              // Network
              RowLayout {
                width: parent.width
                spacing: Style.space(5)
                PlainText { text: "󰓢"; color: popup.accent; font.family: Style.font.family; font.pixelSize: Style.font.bodySmall }
                PlainText {
                  text: (popup.snapshot && popup.snapshot.net.iface) ? popup.snapshot.net.iface : strings.t("metric.net")
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                  Layout.fillWidth: true
                }
                PlainText {
                  text: popup.snapshot && popup.snapshot.net.available
                    ? ("󰁅 " + Model.formatRateCompact(popup.snapshot.net.rxBytesPerSec) + "  󰁝 " + Model.formatRateCompact(popup.snapshot.net.txBytesPerSec))
                    : "—"
                  color: popup.fg
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }

              // Disk I/O
              RowLayout {
                width: parent.width
                spacing: Style.space(5)
                PlainText { text: "󰋊"; color: popup.ramColor; font.family: Style.font.family; font.pixelSize: Style.font.bodySmall }
                PlainText {
                  text: (popup.snapshot && popup.snapshot.disk.device) ? popup.snapshot.disk.device : strings.t("metric.disk")
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                  Layout.fillWidth: true
                }
                PlainText {
                  text: popup.snapshot && popup.snapshot.disk.available
                    ? ("R " + Model.formatRateCompact(popup.snapshot.disk.readBytesPerSec) + "  W " + Model.formatRateCompact(popup.snapshot.disk.writeBytesPerSec))
                    : "—"
                  color: popup.fg
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }

              // Swap
              RowLayout {
                width: parent.width
                spacing: Style.space(5)
                PlainText { text: ""; color: popup.muted; font.family: Style.font.family; font.pixelSize: Style.font.bodySmall }
                PlainText {
                  text: strings.t("overview.swap")
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  Layout.fillWidth: true
                }
                PlainText {
                  text: popup.snapshot && popup.snapshot.ram.swapTotalBytes > 0
                    ? (Model.formatBytes(popup.snapshot.ram.swapUsedBytes, 1) + " / " + Model.formatBytes(popup.snapshot.ram.swapTotalBytes, 0))
                    : strings.t("overview.off")
                  color: popup.fg
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }

              // Power / Battery
              RowLayout {
                visible: popup.snapshot !== null && Boolean(popup.snapshot.power.available)
                width: parent.width
                spacing: Style.space(5)
                PlainText { text: "󱐋"; color: popup.warnCol; font.family: Style.font.family; font.pixelSize: Style.font.bodySmall }
                PlainText {
                  text: popup.snapshot ? (popup.snapshot.power.status || strings.t("metric.power")) : strings.t("metric.power")
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                  Layout.fillWidth: true
                }
                PlainText {
                  text: {
                    if (!popup.snapshot || !popup.snapshot.power.available) return "—"
                    var p = popup.snapshot.power
                    var parts = []
                    if (p.watts >= 0) parts.push(p.watts.toFixed(1) + " W")
                    if (p.batteryPercent >= 0) parts.push(Math.round(p.batteryPercent) + "%")
                    return parts.join(" · ")
                  }
                  color: popup.fg
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }
            }
          }

          // Sensors Card
          Rectangle {
            Layout.fillWidth: true
            Layout.fillHeight: true
            implicitHeight: sensCol.implicitHeight + Style.space(16)
            radius: popup._cardRadius()
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            Column {
              id: sensCol
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(8)
              spacing: Style.space(6)

              PlainText {
                text: strings.t("overview.sensors")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
              }

              PlainText {
                visible: !popup.snapshot || popup.snapshot.temp.sensors.length === 0
                text: strings.t("overview.noSensors")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }

              Repeater {
                model: popup.snapshot ? popup.snapshot.temp.sensors.slice(0, 4) : []
                delegate: RowLayout {
                  id: sensRow
                  required property var modelData
                  width: sensCol.width
                  spacing: Style.space(6)

                  PlainText {
                    text: sensRow.modelData.label
                    color: popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                    Layout.fillWidth: true
                  }

                  Rectangle {
                    Layout.preferredWidth: Style.space(44)
                    Layout.preferredHeight: Style.space(4)
                    radius: 2
                    color: popup.trackCol
                    Layout.alignment: Qt.AlignVCenter
                    Rectangle {
                      anchors.left: parent.left
                      anchors.top: parent.top
                      anchors.bottom: parent.bottom
                      width: Math.max(2, parent.width * Model.tempBandFill(sensRow.modelData.valueC))
                      radius: 2
                      color: popup._tempColor(sensRow.modelData.valueC)
                    }
                  }

                  PlainText {
                    text: Math.round(sensRow.modelData.valueC) + "°C"
                    color: popup._tempColor(sensRow.modelData.valueC) === popup.accent ? popup.fg : popup._tempColor(sensRow.modelData.valueC)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    Layout.preferredWidth: Style.space(30)
                    horizontalAlignment: Text.AlignRight
                  }
                }
              }
            }
          }
        }
      }

      // ===================== TAB 2: PROCESSES =====================
      Column {
        visible: popup.activeTab === "processes"
        width: parent.width
        spacing: Style.space(8)

        // Controls row
        RowLayout {
          width: parent.width
          spacing: Style.space(6)

          Rectangle {
            radius: popup._cardRadius()
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder
            implicitWidth: sortRow.implicitWidth + Style.space(4)
            implicitHeight: Style.space(26)

            Row {
              id: sortRow
              anchors.centerIn: parent
              spacing: Style.space(2)
              Repeater {
                model: [
                  { id: "cpu", label: strings.t("proc.sortCpu") },
                  { id: "mem", label: strings.t("proc.sortMem") }
                ]
                delegate: Rectangle {
                  id: sortBtn
                  required property var modelData
                  readonly property bool active: popup.procSort === modelData.id
                  radius: Math.max(1, popup._cardRadius() - 2)
                  implicitWidth: sortTxt.implicitWidth + Style.space(14)
                  implicitHeight: Style.space(22)
                  color: active ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.22) : "transparent"
                  PlainText {
                    id: sortTxt
                    anchors.centerIn: parent
                    text: sortBtn.modelData.label
                    color: sortBtn.active ? popup.fg : popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: sortBtn.active
                  }
                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: popup.procSort = sortBtn.modelData.id
                  }
                }
              }
            }
          }

          Button {
            text: strings.t("proc.groupApps")
            iconText: popup.groupProcesses ? "󰄬" : "󰧾"
            selected: popup.groupProcesses
            fontSize: Style.font.caption
            iconSize: Style.font.caption
            horizontalPadding: Style.space(8)
            verticalPadding: Style.space(3)
            foreground: popup.fg
            accent: popup.accent
            onClicked: popup.groupProcesses = !popup.groupProcesses
          }

          Item { Layout.fillWidth: true }

          PlainText {
            text: popup.snapshot && popup.snapshot.processes.totalCount > 0
              ? strings.t("proc.total").arg(popup.snapshot.processes.totalCount)
              : ""
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
        }

        // Pinned inline confirmation banner (stays fixed even while the live table re-sorts)
        Rectangle {
          id: killConfirmBanner
          visible: popup.pendingKill !== null
          width: parent.width
          implicitHeight: visible ? killConfirmLayout.implicitHeight + Style.space(12) : 0
          radius: popup._cardRadius()
          color: Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.13)
          border.width: Style.spacing.hairline
          border.color: Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.55)

          RowLayout {
            id: killConfirmLayout
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Style.space(10)
            anchors.rightMargin: Style.space(8)
            spacing: Style.space(8)

            PlainText {
              text: "󰀦"
              color: popup.critCol
              font.family: Style.font.family
              font.pixelSize: Style.font.icon
              Layout.alignment: Qt.AlignVCenter
            }

            Column {
              Layout.fillWidth: true
              spacing: Style.space(1)

              PlainText {
                width: parent.width
                elide: Text.ElideRight
                text: {
                  var pk = popup.pendingKill
                  if (!pk) return ""
                  return pk.isGroup
                    ? (strings.t("proc.confirmTitleGroup").arg(pk.name).arg(pk.count) + " · #" + pk.pid)
                    : strings.t("proc.confirmTitleSingle").arg(pk.name).arg(pk.pid)
                }
                color: popup.fg
                font.family: Style.font.family
                font.pixelSize: Style.font.bodySmall
                font.bold: true
              }

              PlainText {
                visible: Boolean(popup.pendingKill && popup.pendingKill.cmdline)
                width: parent.width
                elide: Text.ElideRight
                text: popup.pendingKill ? popup.pendingKill.cmdline : ""
                color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.82)
                font.family: Style.font.family
                font.pixelSize: Math.max(9, Style.font.caption - 1)
              }

              PlainText {
                width: parent.width
                elide: Text.ElideRight
                text: popup.pendingKill
                  ? strings.t("proc.confirmBody").arg(Model.formatBytes(popup.pendingKill.memBytes, 1))
                  : ""
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }

            Button {
              text: strings.t("proc.cancel")
              fontSize: Style.font.caption
              horizontalPadding: Style.space(8)
              verticalPadding: Style.space(3)
              foreground: popup.muted
              onClicked: popup.cancelTerminate()
            }

            Button {
              text: strings.t("proc.confirmForce")
              fontSize: Style.font.caption
              horizontalPadding: Style.space(8)
              verticalPadding: Style.space(3)
              bordered: true
              foreground: popup.critCol
              accent: popup.critCol
              tooltipText: Model.neutralizeMarkup(strings.t("proc.confirmForceTooltip"), 80)
              onClicked: popup.confirmTerminate(true)
            }

            Rectangle {
              id: confirmEndBtn
              radius: Math.max(2, popup._cardRadius() - 2)
              color: confirmEndHover.hovered
                ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.92)
                : Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.78)
              implicitWidth: confirmEndRow.implicitWidth + Style.space(14)
              implicitHeight: Style.space(24)

              HoverHandler { id: confirmEndHover }

              Row {
                id: confirmEndRow
                anchors.centerIn: parent
                spacing: Style.space(4)
                PlainText {
                  text: "󰓛"
                  color: Commons.Color.background
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  anchors.verticalCenter: parent.verticalCenter
                }
                PlainText {
                  text: strings.t("proc.confirmEnd")
                  color: Commons.Color.background
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  anchors.verticalCenter: parent.verticalCenter
                }
              }

              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: popup.confirmTerminate(false)
              }
            }
          }
        }

        // Process table card
        Rectangle {
          width: parent.width
          implicitHeight: Math.max(Style.space(140), procCol.implicitHeight + Style.space(12))
          radius: popup._cardRadius()
          color: popup.cardBg
          border.width: Style.spacing.hairline
          border.color: popup.cardBorder

          Column {
            id: procCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Style.space(6)
            spacing: Style.space(2)

            // Column headers
            RowLayout {
              width: parent.width
              height: Style.space(20)
              spacing: Style.space(6)
              PlainText {
                text: strings.t("proc.colName")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
                Layout.fillWidth: true
                Layout.leftMargin: Style.space(4)
              }
              PlainText {
                text: strings.t("metric.cpu")
                color: popup.procSort === "cpu" ? popup.accent : popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
                Layout.preferredWidth: Style.space(52)
                horizontalAlignment: Text.AlignRight
              }
              PlainText {
                text: strings.t("metric.ram")
                color: popup.procSort === "mem" ? popup.accent : popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
                Layout.preferredWidth: Style.space(64)
                horizontalAlignment: Text.AlignRight
                Layout.rightMargin: Style.space(52)
              }
            }

            PlainText {
              visible: popup.visibleProcesses.length === 0
              width: parent.width
              height: Style.space(120)
              horizontalAlignment: Text.AlignHCenter
              verticalAlignment: Text.AlignVCenter
              text: strings.t("proc.empty")
              color: popup.muted
              font.family: Style.font.family
              font.pixelSize: Style.font.bodySmall
            }

            Repeater {
              model: popup.visibleProcesses.slice(0, 9)
              delegate: Rectangle {
                id: pRow
                required property var modelData
                readonly property real share: popup.procSort === "mem"
                  ? (popup.snapshot && popup.snapshot.ram.totalBytes > 0 ? Math.min(1, modelData.memBytes / popup.snapshot.ram.totalBytes) : 0)
                  : Math.min(1, modelData.cpuPercent / 100)
                readonly property bool isArmed: popup.pendingKill !== null
                  && popup.pendingKill.pid === modelData.pid
                readonly property bool isHot: pHover.hovered || pidCopyBtn.hot || endProcBtn.hot || protectedBadge.hot || isArmed

                width: procCol.width
                height: Style.space(28)
                radius: Math.max(1, popup._cardRadius() - 2)
                color: isArmed
                  ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.14)
                  : (isHot ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.07) : "transparent")

                HoverHandler {
                  id: pHover
                  acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad | PointerDevice.Stylus
                }

                // Subtle proportional bar along bottom of row
                Rectangle {
                  anchors.left: parent.left
                  anchors.leftMargin: Style.space(4)
                  anchors.bottom: parent.bottom
                  anchors.bottomMargin: Style.space(1)
                  width: Math.max(0, (parent.width - Style.space(8)) * pRow.share)
                  height: 2
                  radius: 1
                  color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.45)
                }

                RowLayout {
                  anchors.fill: parent
                  anchors.leftMargin: Style.space(6)
                  anchors.rightMargin: Style.space(4)
                  spacing: Style.space(6)

                  PlainText {
                    text: pRow.modelData.name
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    font.bold: pRow.isHot
                    elide: Text.ElideRight
                    Layout.fillWidth: true
                  }

                  Rectangle {
                    visible: popup.groupProcesses && pRow.modelData.count > 1
                    radius: Style.space(3)
                    color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.08)
                    implicitWidth: cntTxt.implicitWidth + Style.space(8)
                    implicitHeight: Style.space(16)
                    PlainText {
                      id: cntTxt
                      anchors.centerIn: parent
                      text: "×" + pRow.modelData.count
                      color: popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Math.max(8, Style.font.caption - 1)
                    }
                  }

                  PlainText {
                    visible: !popup.groupProcesses || pRow.modelData.count <= 1
                    text: "#" + pRow.modelData.pid
                    color: popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  PlainText {
                    text: pRow.modelData.cpuPercent.toFixed(1) + "%"
                    color: popup.procSort === "cpu" ? popup.fg : popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    Layout.preferredWidth: Style.space(52)
                    horizontalAlignment: Text.AlignRight
                  }

                  PlainText {
                    text: Model.formatBytes(pRow.modelData.memBytes, 1)
                    color: popup.procSort === "mem" ? popup.fg : popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    Layout.preferredWidth: Style.space(58)
                    horizontalAlignment: Text.AlignRight
                  }

                  Item {
                    Layout.preferredWidth: Style.space(22)
                    Layout.preferredHeight: Style.space(22)
                    Button {
                      id: pidCopyBtn
                      visible: pRow.isHot
                      anchors.centerIn: parent
                      iconText: "󰆏"
                      iconSize: Style.font.caption
                      tooltipText: Model.neutralizeMarkup(strings.t("proc.copyPid").arg(pRow.modelData.pid), 48)
                      horizontalPadding: Style.space(4)
                      verticalPadding: Style.space(2)
                      foreground: popup.muted
                      onClicked: popup.copyPidRequested(pRow.modelData.pid)
                    }
                  }

                  Item {
                    Layout.preferredWidth: Style.space(22)
                    Layout.preferredHeight: Style.space(22)

                    Button {
                      id: endProcBtn
                      visible: pRow.isHot && Boolean(pRow.modelData.killable)
                      anchors.centerIn: parent
                      iconText: "󰅖"
                      iconSize: Style.font.caption
                      tooltipText: Model.neutralizeMarkup(popup.groupProcesses && pRow.modelData.count > 1 ? strings.t("proc.endGroupTooltip").arg(pRow.modelData.name).arg(pRow.modelData.targets ? pRow.modelData.targets.length : pRow.modelData.count) : strings.t("proc.endSingleTooltip").arg(pRow.modelData.name).arg(pRow.modelData.pid), 80)
                      horizontalPadding: Style.space(4)
                      verticalPadding: Style.space(2)
                      foreground: pRow.isArmed ? popup.critCol : (endProcBtn.hot ? popup.critCol : popup.muted)
                      accent: popup.critCol
                      onClicked: popup.armTerminate(pRow.modelData)
                    }

                    // Calm shield indicator for protected OS / session / compositor processes
                    Button {
                      id: protectedBadge
                      visible: pRow.isHot && !Boolean(pRow.modelData.killable)
                      anchors.centerIn: parent
                      opacity: 0.55
                      iconText: "󰒃"
                      iconSize: Style.font.caption
                      tooltipText: Model.neutralizeMarkup(strings.t("proc.protectedTooltip"), 64)
                      horizontalPadding: Style.space(4)
                      verticalPadding: Style.space(2)
                      foreground: popup.muted
                    }
                  }
                }
              }
            }
          }
        }

        // Bottom helper bar
        RowLayout {
          width: parent.width
          PlainText {
            text: strings.t("proc.footerNote")
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            Layout.fillWidth: true
          }
          Button {
            text: strings.t("action.openBtop")
            iconText: "󰆍"
            fontSize: Style.font.caption
            iconSize: Style.font.caption
            horizontalPadding: Style.space(9)
            verticalPadding: Style.space(4)
            bordered: true
            foreground: popup.fg
            accent: popup.accent
            onClicked: popup.openBtopRequested()
          }
        }
      }

      // ===================== TAB 3: BAR STUDIO (LIVE CUSTOMIZER) =====================
      Column {
        visible: popup.activeTab === "bar"
        width: parent.width
        spacing: Style.space(8)

        // Live miniature top-bar preview
        Rectangle {
          width: parent.width
          implicitHeight: Style.space(44)
          radius: popup._cardRadius()
          color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.06)
          border.width: Style.spacing.hairline
          border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.35)

          RowLayout {
            anchors.fill: parent
            anchors.leftMargin: Style.space(10)
            anchors.rightMargin: Style.space(10)
            spacing: Style.space(8)

            PlainText {
              text: strings.t("bar.livePreview")
              color: popup.muted
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
            }

            Item { Layout.fillWidth: true }

            Rectangle {
              radius: Math.max(2, popup._cardRadius() - 2)
              color: Qt.rgba(0, 0, 0, 0.28)
              border.width: Style.spacing.hairline
              border.color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.14)
              implicitWidth: liveBarPreview.implicitWidth + Style.space(16)
              implicitHeight: Style.space(28)

              BarMetricsView {
                id: liveBarPreview
                anchors.centerIn: parent
                barStyle: popup.barStyle
                items: popup.previewBarItems
                history: popup.history
                vertical: false
                quietMode: popup.quietMode
                hovered: false
                foregroundColor: popup.fg
                accentColor: popup.accent
                warningColor: popup.warnCol
                urgentColor: popup.critCol
              }
            }
          }
        }

        // Visual Style Picker (5 visual style cards)
        Column {
          width: parent.width
          spacing: Style.space(4)

          PlainText {
            text: strings.t("bar.styleTitle")
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            font.bold: true
          }

          RowLayout {
            width: parent.width
            spacing: Style.space(6)

            Repeater {
              model: [
                { id: "rings",    glyph: "󰊚", label: strings.t("style.rings") },
                { id: "hairline", glyph: "󰓅", label: strings.t("style.hairline") },
                { id: "spark",    glyph: "󰄪", label: strings.t("style.spark") },
                { id: "gauges",   glyph: "󰐰", label: strings.t("style.gauges") },
                { id: "compact",  glyph: "󰛐", label: strings.t("style.compact") }
              ]
              delegate: Rectangle {
                id: stCard
                required property var modelData
                readonly property bool selected: popup.barStyle === modelData.id
                Layout.fillWidth: true
                implicitHeight: Style.space(52)
                radius: popup._cardRadius()
                color: selected
                  ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.18)
                  : (stHover.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.08) : popup.cardBg)
                border.width: Style.spacing.hairline
                border.color: selected ? popup.accent : popup.cardBorder

                Behavior on color { ColorAnimation { duration: Style.duration(110) } }

                Column {
                  anchors.centerIn: parent
                  spacing: Style.space(3)
                  PlainText {
                    text: stCard.modelData.glyph
                    color: stCard.selected ? popup.accent : popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Style.font.subtitle
                    anchors.horizontalCenter: parent.horizontalCenter
                  }
                  PlainText {
                    text: stCard.modelData.label
                    color: stCard.selected ? popup.fg : popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: stCard.selected
                    anchors.horizontalCenter: parent.horizontalCenter
                  }
                }

                HoverHandler {
                  id: stHover
                  acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad | PointerDevice.Stylus
                }
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: popup.barStyleSelected(stCard.modelData.id)
                }
              }
            }
          }
        }

        // Active Sources (ordered, with reorder arrows and remove)
        Rectangle {
          width: parent.width
          implicitHeight: srcCol.implicitHeight + Style.space(16)
          radius: popup._cardRadius()
          color: popup.cardBg
          border.width: Style.spacing.hairline
          border.color: popup.cardBorder

          Column {
            id: srcCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Style.space(8)
            spacing: Style.space(6)

            RowLayout {
              width: parent.width
              PlainText {
                text: strings.t("bar.activeSources")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
                Layout.fillWidth: true
              }
              PlainText {
                text: strings.t("bar.reorderHint")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(9, Style.font.caption - 1)
              }
            }

            Flow {
              width: parent.width
              spacing: Style.space(6)

              Repeater {
                model: popup.barMetrics
                delegate: Rectangle {
                  id: activeChip
                  required property string modelData
                  required property int index
                  readonly property bool canRemove: popup.barMetrics.length > 1
                  readonly property bool canLeft: index > 0
                  readonly property bool canRight: index < popup.barMetrics.length - 1

                  radius: Math.max(2, popup._cardRadius() - 1)
                  color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.16)
                  border.width: Style.spacing.hairline
                  border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.50)
                  implicitWidth: chipRow.implicitWidth + Style.space(10)
                  implicitHeight: Style.space(26)

                  Row {
                    id: chipRow
                    anchors.centerIn: parent
                    spacing: Style.space(4)

                    Button {
                      visible: activeChip.canLeft
                      iconText: "󰅁"
                      iconSize: Style.font.caption
                      horizontalPadding: Style.space(2)
                      verticalPadding: Style.space(1)
                      foreground: popup.muted
                      anchors.verticalCenter: parent.verticalCenter
                      onClicked: popup.metricMoved(activeChip.modelData, -1)
                    }

                    PlainText {
                      text: Model.METRIC_GLYPHS[activeChip.modelData] || ""
                      color: popup.accent
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                      anchors.verticalCenter: parent.verticalCenter
                    }

                    PlainText {
                      text: popup._metricName(activeChip.modelData)
                      color: popup.fg
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                      font.bold: true
                      anchors.verticalCenter: parent.verticalCenter
                    }

                    Button {
                      visible: activeChip.canRight
                      iconText: "󰅂"
                      iconSize: Style.font.caption
                      horizontalPadding: Style.space(2)
                      verticalPadding: Style.space(1)
                      foreground: popup.muted
                      anchors.verticalCenter: parent.verticalCenter
                      onClicked: popup.metricMoved(activeChip.modelData, 1)
                    }

                    Button {
                      visible: activeChip.canRemove
                      iconText: "󰅖"
                      iconSize: Math.max(9, Style.font.caption - 1)
                      horizontalPadding: Style.space(2)
                      verticalPadding: Style.space(1)
                      foreground: popup.muted
                      anchors.verticalCenter: parent.verticalCenter
                      onClicked: popup.metricToggled(activeChip.modelData)
                    }
                  }
                }
              }
            }

            // Inactive sources to add
            Row {
              visible: popup.inactiveMetrics.length > 0
              spacing: Style.space(6)
              PlainText {
                text: strings.t("bar.addSource")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(9, Style.font.caption - 1)
              }
            }

            Flow {
              visible: popup.inactiveMetrics.length > 0
              width: parent.width
              spacing: Style.space(6)

              Repeater {
                model: popup.inactiveMetrics
                delegate: Rectangle {
                  id: addChip
                  required property string modelData
                  readonly property bool avail: popup._metricAvailable(modelData)
                  radius: Math.max(2, popup._cardRadius() - 1)
                  color: addHover.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.04)
                  border.width: Style.spacing.hairline
                  border.color: popup.cardBorder
                  opacity: avail ? 1.0 : 0.45
                  implicitWidth: addRow.implicitWidth + Style.space(12)
                  implicitHeight: Style.space(24)

                  Row {
                    id: addRow
                    anchors.centerIn: parent
                    spacing: Style.space(4)
                    PlainText {
                      text: "+"
                      color: popup.accent
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                      font.bold: true
                    }
                    PlainText {
                      text: Model.METRIC_GLYPHS[addChip.modelData] || ""
                      color: popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                    }
                    PlainText {
                      text: popup._metricName(addChip.modelData)
                      color: popup.fg
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                    }
                  }

                  HoverHandler {
                    id: addHover
                    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad | PointerDevice.Stylus
                  }
                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: popup.metricToggled(addChip.modelData)
                  }
                }
              }
            }
          }
        }

        // Display & Threshold Controls
        Rectangle {
          width: parent.width
          implicitHeight: optCol.implicitHeight + Style.space(14)
          radius: popup._cardRadius()
          color: popup.cardBg
          border.width: Style.spacing.hairline
          border.color: popup.cardBorder

          Column {
            id: optCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Style.space(8)
            spacing: Style.space(6)

            RowLayout {
              width: parent.width
              spacing: Style.space(8)

              PlainText {
                text: strings.t("bar.ramUnit")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
              Button {
                text: "%"
                selected: popup.ramDisplay === "percent"
                fontSize: Style.font.caption
                horizontalPadding: Style.space(8)
                verticalPadding: Style.space(2)
                foreground: popup.fg
                accent: popup.accent
                onClicked: popup.ramDisplaySelected("percent")
              }
              Button {
                text: "GiB"
                selected: popup.ramDisplay === "gib"
                fontSize: Style.font.caption
                horizontalPadding: Style.space(8)
                verticalPadding: Style.space(2)
                foreground: popup.fg
                accent: popup.accent
                onClicked: popup.ramDisplaySelected("gib")
              }

              Item { Layout.fillWidth: true }

              Button {
                text: strings.t("bar.quietMode")
                iconText: popup.quietMode ? "󰄬" : "󰛐"
                selected: popup.quietMode
                fontSize: Style.font.caption
                iconSize: Style.font.caption
                horizontalPadding: Style.space(8)
                verticalPadding: Style.space(2)
                foreground: popup.fg
                accent: popup.accent
                onClicked: popup.quietModeToggled(!popup.quietMode)
              }
            }

            RowLayout {
              width: parent.width
              spacing: Style.space(8)

              PlainText {
                text: strings.t("bar.warnThreshold").arg(popup.warnPercent)
                color: popup.warnCol
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
              Button {
                text: "−"
                fontSize: Style.font.caption
                horizontalPadding: Style.space(6)
                verticalPadding: Style.space(1)
                foreground: popup.fg
                onClicked: popup.warnPercentChangedReq(popup.warnPercent - 5)
              }
              Button {
                text: "+"
                fontSize: Style.font.caption
                horizontalPadding: Style.space(6)
                verticalPadding: Style.space(1)
                foreground: popup.fg
                onClicked: popup.warnPercentChangedReq(popup.warnPercent + 5)
              }

              Item { Layout.fillWidth: true }

              PlainText {
                text: strings.t("bar.critThreshold").arg(popup.critPercent)
                color: popup.critCol
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
              Button {
                text: "−"
                fontSize: Style.font.caption
                horizontalPadding: Style.space(6)
                verticalPadding: Style.space(1)
                foreground: popup.fg
                onClicked: popup.critPercentChangedReq(popup.critPercent - 5)
              }
              Button {
                text: "+"
                fontSize: Style.font.caption
                horizontalPadding: Style.space(6)
                verticalPadding: Style.space(1)
                foreground: popup.fg
                onClicked: popup.critPercentChangedReq(popup.critPercent + 5)
              }
            }
          }
        }
      }

      // ===================== TRANSIENT TOAST =====================
      Rectangle {
        visible: popup.toastText !== ""
        width: parent.width
        implicitHeight: visible ? Style.space(26) : 0
        radius: Math.max(1, popup._cardRadius() - 1)
        color: popup.toastIsError
          ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.16)
          : Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.16)
        border.width: Style.spacing.hairline
        border.color: popup.toastIsError
          ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.50)
          : Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.45)

        PlainText {
          anchors.centerIn: parent
          text: (popup.toastIsError ? "󰀦  " : "󰄬  ") + popup.toastText
          color: popup.fg
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }
    }
  }
}
