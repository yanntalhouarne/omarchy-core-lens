import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import "CoreModel.js" as Model

// Renders enabled bar metrics in any of the 5 visual styles:
//   "rings"    — mini radial arc rings w/ centered glyph + crisp tabular value
//   "hairline" — icon + tight value with each metric's own 2px underline load bar
//   "spark"    — icon + live 30s scrolling micro-sparkline + tight value
//   "gauges"   — ultra-compact vertical fill bars (minimal bar footprint)
//   "compact"  — tight Nerd Font icon + crisp tabular figure (zero awkward padding)
// Reused verbatim inside both the live top bar and the Bar customizer preview!
Item {
  id: root

  property string barStyle: "rings"
  property var items: []              // Output of Model.buildBarItems(...)
  property var history: ({})          // Output of Model.appendHistory(...)
  property bool vertical: false
  property bool quietMode: false
  property bool hovered: false
  property color foregroundColor: Commons.Color.foreground
  property color accentColor: Commons.Color.accent
  property color warningColor: Commons.Color.warning
  property color urgentColor: Commons.Color.urgent
  property string fontFamily: Style.font.family

  readonly property string activeStyle: Model.sanitizeBarStyle(barStyle)
  readonly property bool anyElevated: {
    var arr = Array.isArray(items) ? items : []
    for (var i = 0; i < arr.length; i++) {
      if (arr[i] && (arr[i].severity === "warn" || arr[i].severity === "crit")) return true
    }
    return false
  }
  readonly property real calmOpacity: (quietMode && !hovered && !anyElevated) ? 0.68 : 1.0

  // The Repeaters below use the item count as their model, not the items array. A new
  // array arrives with every sample; as a model it made the Repeater destroy and rebuild
  // every slot, and each rebuilt RingGauge/SparkCanvas starts as a blank Canvas until its
  // first paint, so the bar flickered on every refresh. With the count as model the slots
  // stay and only their bindings update (the rings also get their 220 ms value animation).
  readonly property var placeholderItem: ({ id: "", glyph: "", shortText: "", compactText: "", fill: 0, severity: "normal" })
  function itemAt(i) {
    var arr = Array.isArray(items) ? items : []
    return (i >= 0 && i < arr.length && arr[i]) ? arr[i] : placeholderItem
  }

  implicitWidth: vertical ? verticalCol.implicitWidth : horizontalRow.implicitWidth
  implicitHeight: vertical ? verticalCol.implicitHeight : horizontalRow.implicitHeight

  // Distinct, theme-harmonious role tint per metric (overrides to warning/urgent when hot)
  function metricColor(item) {
    if (!item) return root.accentColor
    if (item.severity === "crit") return root.urgentColor
    if (item.severity === "warn") return root.warningColor
    var ac = root.accentColor
    var fg = root.foregroundColor
    if (item.id === "cpu") return ac
    if (item.id === "ram") return Qt.rgba(ac.r * 0.55 + fg.r * 0.45, ac.g * 0.65 + fg.g * 0.35, ac.b * 0.72 + fg.b * 0.28, 1.0)
    if (item.id === "gpu") return Qt.rgba(Math.min(1, ac.r * 0.75 + 0.20), Math.min(1, ac.g * 0.55 + 0.28), Math.min(1, ac.b * 0.90 + 0.10), 1.0)
    if (item.id === "temp") return Qt.rgba(ac.r * 0.60 + root.warningColor.r * 0.40, ac.g * 0.60 + root.warningColor.g * 0.40, ac.b * 0.60 + root.warningColor.b * 0.40, 1.0)
    if (item.id === "power") return Qt.rgba(root.warningColor.r * 0.65 + ac.r * 0.35, root.warningColor.g * 0.65 + ac.g * 0.35, root.warningColor.b * 0.65 + ac.b * 0.35, 1.0)
    return Qt.rgba(ac.r * 0.70 + fg.r * 0.30, ac.g * 0.70 + fg.g * 0.30, ac.b * 0.70 + fg.b * 0.30, 1.0)
  }

  function seriesSlice(metricId) {
    var h = root.history && root.history[metricId]
    if (!Array.isArray(h) || h.length < 2) return [0, 0]
    var n = Model.BAR_SPARK_POINTS
    return h.length > n ? h.slice(h.length - n) : h
  }

  function valueSlotWidth(item) {
    if (!item) return valMetricsPct.width
    var s = String(item.shortText || "")
    if (s.length >= 5) return valMetricsWide.width
    if (item.id === "ram" && s.indexOf("G") !== -1) return valMetricsWide.width
    if (item.id === "power" || item.id === "net" || item.id === "disk") return valMetricsWide.width
    return valMetricsPct.width
  }

  TextMetrics {
    id: valMetricsPct
    font.family: root.fontFamily
    font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
    font.bold: true
    text: "99%"
  }

  TextMetrics {
    id: valMetricsWide
    font.family: root.fontFamily
    font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
    font.bold: true
    text: "16.4G"
  }

  // ==================== HORIZONTAL BAR LAYOUT ====================
  Row {
    id: horizontalRow
    visible: !root.vertical
    anchors.centerIn: parent
    spacing: root.activeStyle === "gauges" ? Style.space(5) : Style.space(6)
    opacity: root.calmOpacity
    Behavior on opacity { NumberAnimation { duration: Style.duration(160); easing.type: Easing.OutCubic } }

    Repeater {
      model: Array.isArray(root.items) ? root.items.length : 0

      delegate: Row {
        id: hSlot
        required property int index
        readonly property var modelData: root.itemAt(index)

        readonly property color tint: root.metricColor(modelData)
        readonly property color trackCol: Qt.rgba(root.foregroundColor.r, root.foregroundColor.g, root.foregroundColor.b, 0.20)
        readonly property color valCol: modelData.severity === "crit"
          ? root.urgentColor
          : (modelData.severity === "warn" ? root.warningColor : root.foregroundColor)

        spacing: root.activeStyle === "gauges" ? Style.space(4) : Style.space(6)
        height: Style.space(22)

        // Subtle vertical divider between multiple metrics (not before first)
        Rectangle {
          visible: hSlot.index > 0 && root.activeStyle !== "gauges"
          width: 1
          height: Style.space(11)
          anchors.verticalCenter: parent.verticalCenter
          color: Qt.rgba(root.foregroundColor.r, root.foregroundColor.g, root.foregroundColor.b, 0.16)
        }

        // ---- STYLE 1: RINGS (Default signature look) ----
        Row {
          visible: root.activeStyle === "rings"
          spacing: Style.space(4)
          anchors.verticalCenter: parent.verticalCenter

          RingGauge {
            width: Style.space(18)
            height: Style.space(18)
            anchors.verticalCenter: parent.verticalCenter
            value: hSlot.modelData.fill
            strokeWidth: 2.1
            fillColor: hSlot.tint
            trackColor: hSlot.trackCol
            centerGlyph: hSlot.modelData.glyph
            glyphColor: hSlot.valCol
            glyphSize: hSlot.modelData.id === "ram" ? Math.max(7, Style.space(7.2)) : Math.max(8, Style.space(8.5))
          }

          PlainText {
            text: hSlot.modelData.shortText
            color: hSlot.valCol
            font.family: root.fontFamily
            font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
            font.bold: hSlot.modelData.severity !== "normal"
            width: root.valueSlotWidth(hSlot.modelData)
            horizontalAlignment: Text.AlignRight
            anchors.verticalCenter: parent.verticalCenter
          }
        }

        // ---- STYLE 2: HAIRLINE (Icon + value + dedicated 2px load bar) ----
        Item {
          visible: root.activeStyle === "hairline"
          width: hlRow.implicitWidth
          height: Style.space(20)
          anchors.verticalCenter: parent.verticalCenter

          Row {
            id: hlRow
            anchors.top: parent.top
            anchors.topMargin: Style.space(1)
            spacing: Style.space(3)

            PlainText {
              text: hSlot.modelData.glyph
              color: hSlot.tint
              font.family: root.fontFamily
              font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
              anchors.verticalCenter: parent.verticalCenter
            }

            PlainText {
              text: hSlot.modelData.shortText
              color: hSlot.valCol
              font.family: root.fontFamily
              font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
              font.bold: hSlot.modelData.severity !== "normal"
              width: root.valueSlotWidth(hSlot.modelData)
              horizontalAlignment: Text.AlignRight
              anchors.verticalCenter: parent.verticalCenter
            }
          }

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: Math.max(2, Style.spaceReal(2))
            radius: height / 2
            color: hSlot.trackCol

            Rectangle {
              anchors.left: parent.left
              anchors.top: parent.top
              anchors.bottom: parent.bottom
              width: Math.max(2, parent.width * Math.min(1, hSlot.modelData.fill))
              radius: height / 2
              color: hSlot.tint
              Behavior on width { NumberAnimation { duration: Style.duration(220); easing.type: Easing.OutCubic } }
            }
          }
        }

        // ---- STYLE 3: SPARK (Icon + 30s micro-sparkline + value) ----
        Row {
          visible: root.activeStyle === "spark"
          spacing: Style.space(4)
          anchors.verticalCenter: parent.verticalCenter

          PlainText {
            text: hSlot.modelData.glyph
            color: hSlot.tint
            font.family: root.fontFamily
            font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
            anchors.verticalCenter: parent.verticalCenter
          }

          SparkCanvas {
            width: Style.space(26)
            height: Style.space(13)
            anchors.verticalCenter: parent.verticalCenter
            showGrid: false
            series: [{
              values: root.seriesSlice(hSlot.modelData.id),
              color: hSlot.tint,
              fill: true,
              lineWidth: 1.35
            }]
          }

          PlainText {
            text: hSlot.modelData.shortText
            color: hSlot.valCol
            font.family: root.fontFamily
            font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
            font.bold: hSlot.modelData.severity !== "normal"
            width: root.valueSlotWidth(hSlot.modelData)
            horizontalAlignment: Text.AlignRight
            anchors.verticalCenter: parent.verticalCenter
          }
        }

        // ---- STYLE 4: GAUGES (Ultra-compact vertical bars) ----
        Row {
          visible: root.activeStyle === "gauges"
          spacing: Style.space(2)
          anchors.verticalCenter: parent.verticalCenter

          PlainText {
            text: hSlot.modelData.glyph
            color: Qt.rgba(hSlot.tint.r, hSlot.tint.g, hSlot.tint.b, 0.85)
            font.family: root.fontFamily
            font.pixelSize: Math.max(9, Math.round(Style.font.caption))
            anchors.verticalCenter: parent.verticalCenter
          }

          Rectangle {
            width: Math.max(4, Style.space(5))
            height: Style.space(15)
            radius: Style.space(2)
            color: hSlot.trackCol
            anchors.verticalCenter: parent.verticalCenter

            Rectangle {
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.bottom: parent.bottom
              height: Math.max(2, parent.height * Math.min(1, hSlot.modelData.fill))
              radius: parent.radius
              color: hSlot.tint
              Behavior on height { NumberAnimation { duration: Style.duration(220); easing.type: Easing.OutCubic } }
            }
          }
        }

        // ---- STYLE 5: COMPACT (Crisp icon + tight figure, zero space-padding) ----
        Row {
          visible: root.activeStyle === "compact"
          spacing: Style.space(3)
          anchors.verticalCenter: parent.verticalCenter

          PlainText {
            text: hSlot.modelData.glyph
            color: hSlot.tint
            font.family: root.fontFamily
            font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
            anchors.verticalCenter: parent.verticalCenter
          }

          PlainText {
            text: hSlot.modelData.shortText
            color: hSlot.valCol
            font.family: root.fontFamily
            font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
            font.bold: hSlot.modelData.severity !== "normal"
            width: root.valueSlotWidth(hSlot.modelData)
            horizontalAlignment: Text.AlignRight
            anchors.verticalCenter: parent.verticalCenter
          }
        }
      }
    }
  }

  // ==================== VERTICAL BAR LAYOUT ====================
  Column {
    id: verticalCol
    visible: root.vertical
    anchors.centerIn: parent
    spacing: Style.space(5)
    opacity: root.calmOpacity

    Repeater {
      model: Array.isArray(root.items) ? root.items.length : 0
      delegate: Column {
        id: vSlot
        required property int index
        readonly property var modelData: root.itemAt(index)
        readonly property color tint: root.metricColor(modelData)
        readonly property color trackCol: Qt.rgba(root.foregroundColor.r, root.foregroundColor.g, root.foregroundColor.b, 0.20)
        readonly property color valCol: modelData.severity === "crit"
          ? root.urgentColor
          : (modelData.severity === "warn" ? root.warningColor : root.foregroundColor)
        spacing: Style.space(1)
        anchors.horizontalCenter: parent.horizontalCenter

        RingGauge {
          visible: root.activeStyle === "rings" || root.activeStyle === "spark"
          width: Style.space(18)
          height: Style.space(18)
          anchors.horizontalCenter: parent.horizontalCenter
          value: vSlot.modelData.fill
          strokeWidth: 2.2
          fillColor: vSlot.tint
          trackColor: vSlot.trackCol
          centerGlyph: vSlot.modelData.glyph
          glyphColor: vSlot.valCol
          glyphSize: Math.max(8, Style.space(8.5))
        }

        PlainText {
          visible: root.activeStyle !== "rings" && root.activeStyle !== "spark"
          text: vSlot.modelData.glyph
          color: vSlot.tint
          font.family: root.fontFamily
          font.pixelSize: Math.max(10, Math.round(Style.font.caption))
          anchors.horizontalCenter: parent.horizontalCenter
        }

        PlainText {
          visible: root.activeStyle !== "gauges"
          text: vSlot.modelData.compactText
          color: vSlot.valCol
          font.family: root.fontFamily
          font.pixelSize: Math.max(8, Math.round(Style.font.caption - 1))
          font.bold: vSlot.modelData.severity !== "normal"
          anchors.horizontalCenter: parent.horizontalCenter
        }

        Rectangle {
          visible: root.activeStyle === "hairline" || root.activeStyle === "gauges"
          width: Style.space(18)
          height: Math.max(2.5, Style.spaceReal(3))
          radius: height / 2
          color: vSlot.trackCol
          anchors.horizontalCenter: parent.horizontalCenter

          Rectangle {
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: Math.max(2, parent.width * Math.min(1, vSlot.modelData.fill))
            radius: height / 2
            color: vSlot.tint
          }
        }
      }
    }
  }
}
