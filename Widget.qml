import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons as Commons

// Atlas bar widget.
//
// Shows a custom geometric treemap glyph plus live frozen-app badge when any
// processes are paused with SIGSTOP. Supports horizontal and vertical bars.
//
//   Left-click    open / close the live Atlas treemap overlay
//   Right-click   thaw all frozen apps (or open CPU view if none are frozen)
//   Middle-click  open GPU memory view
Item {
  id: root

  property var bar: null
  property string moduleName: "newtorob.atlas"
  property var settings: ({})

  readonly property bool isVertical: !!(bar && bar.vertical)
  readonly property bool showLabel: (settings && settings.showLabel !== undefined)
    ? settings.showLabel === true
    : true
  readonly property bool wantText: showLabel && !isVertical

  readonly property color fg: bar ? bar.foreground : Commons.Color.foreground
  readonly property color accentColor: Commons.Color.accent
  readonly property color bgColor: Commons.Color.menu.background
  readonly property bool isLightTheme: (bgColor.r * 0.299 + bgColor.g * 0.587 + bgColor.b * 0.114) > 0.5
  readonly property color frozenColor: isLightTheme ? "#0284c7" : "#7dcfff"

  readonly property string statePath: Quickshell.env("HOME") + "/.local/state/omarchy-atlas/state.json"
  readonly property int maxStateBytes: 4096

  property int frozenCount: 0
  property real ramUsedGb: 0
  property real ramTotalGb: 0
  property int cpuPct: 0

  implicitWidth: isVertical ? (bar ? bar.barSize : 28) : Math.max(26, hRow.implicitWidth + 12)
  implicitHeight: isVertical ? Math.max(28, vCol.implicitHeight + 8) : (bar ? bar.barSize : 26)

  function clampInt(v, lo, hi) {
    var n = Math.floor(Number(v))
    if (!isFinite(n)) return lo
    return Math.max(lo, Math.min(hi, n))
  }

  function clampReal(v, lo, hi) {
    var n = Number(v)
    if (!isFinite(n)) return lo
    return Math.max(lo, Math.min(hi, n))
  }

  function parseState(raw) {
    var text = String(raw || "")
    if (text.length === 0 || text.length >= root.maxStateBytes) {
      root.frozenCount = 0
      return
    }
    try {
      var obj = JSON.parse(text)
      if (!obj || typeof obj !== "object") return
      root.frozenCount = root.clampInt(obj.frozenCount, 0, 64)
      root.ramUsedGb = root.clampReal(obj.ramUsedGb, 0, 4096)
      root.ramTotalGb = root.clampReal(obj.ramTotalGb, 0, 4096)
      root.cpuPct = root.clampInt(obj.cpuPct, 0, 100)
    } catch (e) {}
  }

  FileView {
    id: stateFile
    path: root.statePath
    watchChanges: true
    printErrors: false
    onLoaded: root.parseState(text())
    onFileChanged: reload()
  }

  Timer {
    interval: 4000
    running: true
    repeat: true
    onTriggered: stateFile.reload()
  }

  function summonPayload(action, metric) {
    var id = root.moduleName !== "" ? root.moduleName : "newtorob.atlas"
    if (!root.bar) return
    if (action === "toggle") {
      root.bar.run("omarchy-shell shell toggle " + id)
      return
    }
    var payload = metric ? ('{"action":"' + action + '","metric":"' + metric + '"}') : ('{"action":"' + action + '"}')
    root.bar.run("omarchy-shell shell summon " + id + " '" + payload + "'")
  }

  function tooltipText() {
    var lines = ["Atlas — Live System Treemap"]
    if (root.ramTotalGb > 0) {
      lines.push("Last sample: " + root.ramUsedGb.toFixed(1) + " / " + root.ramTotalGb.toFixed(0) + " GB RAM  ·  " + root.cpuPct + "% CPU")
    }
    if (root.frozenCount > 0) {
      lines.push("❄ " + root.frozenCount + (root.frozenCount === 1 ? " app frozen (SIGSTOP)" : " apps frozen (SIGSTOP)"))
      lines.push("Left-click: open treemap  ·  Right-click: thaw all  ·  Middle: GPU view")
    } else {
      lines.push("Left-click: open treemap  ·  Right-click: CPU view  ·  Middle: GPU view")
    }
    return lines.join("\n")
  }

  // Custom asymmetric 3-block treemap glyph (zero external icon font required)
  component TreemapGlyph: Item {
    width: 14
    height: 12

    // Left large primary block
    Rectangle {
      x: 0; y: 0; width: 7; height: 12; radius: 2
      color: root.frozenCount > 0 ? root.frozenColor : Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.85)
    }
    // Top-right accent block
    Rectangle {
      x: 8.5; y: 0; width: 5.5; height: 6.5; radius: 1.5
      color: root.frozenCount > 0 ? root.frozenColor : root.accentColor
      opacity: root.frozenCount > 0 ? 0.95 : 0.9
    }
    // Bottom-right secondary block
    Rectangle {
      x: 8.5; y: 8; width: 5.5; height: 4; radius: 1.2
      color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.48)
    }
  }

  Row {
    id: hRow
    visible: !root.isVertical
    anchors.centerIn: parent
    spacing: root.wantText ? 6 : 0

    TreemapGlyph {
      anchors.verticalCenter: parent.verticalCenter
    }

    Text {
      visible: root.wantText
      anchors.verticalCenter: parent.verticalCenter
      text: root.frozenCount > 0 ? ("Atlas · ❄" + root.frozenCount) : "Atlas"
      textFormat: Text.PlainText
      color: root.frozenCount > 0 ? root.frozenColor : root.fg
      opacity: root.frozenCount > 0 ? 1.0 : 0.88
      font.family: bar ? bar.fontFamily : Commons.Style.font.menuFamily
      font.pixelSize: 12
      font.weight: root.frozenCount > 0 ? Font.Medium : Font.Normal
    }
  }

  Column {
    id: vCol
    visible: root.isVertical
    anchors.centerIn: parent
    spacing: 2

    TreemapGlyph {
      anchors.horizontalCenter: parent.horizontalCenter
    }

    Text {
      visible: root.frozenCount > 0
      anchors.horizontalCenter: parent.horizontalCenter
      text: "❄" + root.frozenCount
      textFormat: Text.PlainText
      color: root.frozenColor
      font.family: bar ? bar.fontFamily : Commons.Style.font.menuFamily
      font.pixelSize: 9
      font.weight: Font.DemiBold
    }
  }

  MouseArea {
    anchors.fill: parent
    hoverEnabled: true
    acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton

    onEntered: if (root.bar) root.bar.showTooltip(root, root.tooltipText())
    onExited: if (root.bar) root.bar.hideTooltip(root)

    onClicked: function (mouse) {
      if (mouse.button === Qt.MiddleButton) {
        root.summonPayload("open", "gpu")
        return
      }
      if (mouse.button === Qt.RightButton) {
        if (root.frozenCount > 0) root.summonPayload("thawAll", "")
        else root.summonPayload("open", "cpu")
        return
      }
      root.summonPayload("toggle", "")
    }
  }
}
